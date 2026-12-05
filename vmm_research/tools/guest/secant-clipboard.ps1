# secant-clipboard.ps1: the guest end of the shared clipboard and drag-and-drop
# file transfer of the Secant VMM (vmm --clipboard). It opens the virtio-serial
# port org.secant.clipboard, which vioser exposes as \\.\Global\org.secant.clipboard,
# and keeps the Windows clipboard (text and PNG images) in step with the host
# pasteboard while saving files dropped onto the VM window to the Desktop.
#
# Wire format (one line per message, matching SecantCore's ClipboardFrame):
#   T <base64 of UTF-8 text>
#   I <base64 of PNG bytes>
#   FB <id> <byteSize> <base64 of UTF-8 relative path>
#   FD <id> <base64 of chunk bytes>
#   FE <id>
# Lines that are not understood are ignored.
#
# Run with powershell.exe (Windows PowerShell 5.1, STA by default), hidden, at
# logon. It has no window. The log is %LOCALAPPDATA%\Secant\clipboard.log and is
# cut back to nothing once it passes 1 MB.

param(
    [string]$LogPath = (Join-Path $env:LOCALAPPDATA 'Secant\clipboard.log')
)

$ErrorActionPreference = 'Stop'

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'run this with powershell.exe, which uses an STA thread for scripts'
}

$source = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public static class SecantNative
{
    public const uint GENERIC_READ = 0x80000000;
    public const uint GENERIC_WRITE = 0x40000000;
    public const uint SHARE_READ_WRITE = 0x3;
    public const uint OPEN_EXISTING = 3;
    public const uint FILE_FLAG_OVERLAPPED = 0x40000000;
    public const uint WAIT_OBJECT_0 = 0;
    public const uint WAIT_TIMEOUT = 0x102;
    public const uint INFINITE = 0xFFFFFFFF;
    public const int ERROR_IO_PENDING = 997;

    [StructLayout(LayoutKind.Sequential)]
    public struct OVERLAPPED
    {
        public IntPtr Internal;
        public IntPtr InternalHigh;
        public uint Offset;
        public uint OffsetHigh;
        public IntPtr hEvent;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadFile(IntPtr file, IntPtr buffer, uint count, out uint read, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool WriteFile(IntPtr file, IntPtr buffer, uint count, out uint written, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetOverlappedResult(IntPtr file, IntPtr overlapped, out uint transferred, bool wait);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateEventW(IntPtr security, bool manualReset, bool initialState, IntPtr name);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
}

public sealed class SecantInboundMessage
{
    public readonly string Kind; // "T" or "I"
    public readonly string Text;
    public readonly byte[] Bytes;

    public SecantInboundMessage(string kind, string text, byte[] bytes)
    {
        Kind = kind;
        Text = text;
        Bytes = bytes;
    }
}

internal sealed class ActiveFileTransfer
{
    public readonly string RelativePath;
    public readonly string TempPath;
    public readonly string FinalPath;
    public readonly FileStream Stream;
    public long WrittenBytes;

    public ActiveFileTransfer(string relativePath, string tempPath, string finalPath, FileStream stream)
    {
        RelativePath = relativePath;
        TempPath = tempPath;
        FinalPath = finalPath;
        Stream = stream;
    }
}

public sealed class SecantPort
{
    public const string PortPath = @"\\.\Global\org.secant.clipboard";
    public const int MaximumLine = 16 << 20;
    public const int ReadBufferSize = 64 * 1024;
    public const int WriteTimeoutMilliseconds = 5000;
    private const long MaximumLogBytes = 1024 * 1024;

    /// Where Log writes. Set by the script before anything else runs.
    public static string LogPath = "";

    private readonly ConcurrentQueue<SecantInboundMessage> inbound = new ConcurrentQueue<SecantInboundMessage>();
    private readonly ConcurrentQueue<string> outbound = new ConcurrentQueue<string>();
    private readonly Dictionary<string, ActiveFileTransfer> transfers = new Dictionary<string, ActiveFileTransfer>();
    private readonly List<byte> line = new List<byte>();
    private bool discarding;
    private volatile bool connected;
    private string lastOpenFailure = "";

    public static void Log(string message)
    {
        if (LogPath.Length == 0) return;
        try
        {
            string directory = Path.GetDirectoryName(LogPath);
            if (!Directory.Exists(directory)) Directory.CreateDirectory(directory);
            if (File.Exists(LogPath) && new FileInfo(LogPath).Length > MaximumLogBytes) File.Delete(LogPath);
            File.AppendAllText(LogPath,
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + message + Environment.NewLine,
                Encoding.UTF8);
        }
        catch (Exception)
        {
            // A log that cannot be written must not stop the clipboard.
        }
    }

    public static string Sha256Hex(byte[] bytes)
    {
        using (SHA256 sha = SHA256.Create())
        {
            byte[] hash = sha.ComputeHash(bytes);
            StringBuilder sb = new StringBuilder(hash.Length * 2);
            foreach (byte b in hash) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    public bool Connected { get { return connected; } }

    /// The next clipboard message (text or PNG image) received from the host, or null.
    public SecantInboundMessage TakeInboundMessage()
    {
        SecantInboundMessage msg;
        return inbound.TryDequeue(out msg) ? msg : null;
    }

    /// Queues a text for the host. Texts too long for one line are not sent.
    public bool SendText(string text)
    {
        string encoded = Convert.ToBase64String(Encoding.UTF8.GetBytes(text));
        if (encoded.Length + 2 > MaximumLine)
        {
            Log("clipboard text too large to send: " + text.Length + " characters");
            return false;
        }
        outbound.Enqueue("T " + encoded + "\n");
        return true;
    }

    /// Queues a PNG image for the host. Images too long for one line are not sent.
    public bool SendImage(byte[] pngBytes)
    {
        if (pngBytes == null || pngBytes.Length == 0) return false;
        string encoded = Convert.ToBase64String(pngBytes);
        if (encoded.Length + 2 > MaximumLine)
        {
            Log("clipboard image too large to send: " + pngBytes.Length + " bytes");
            return false;
        }
        outbound.Enqueue("I " + encoded + "\n");
        return true;
    }

    private long fileTransferSeq;

    /// Queues local Windows files or folders to be transferred to the macOS host
    /// using the same FB/FD/FE framing on a background thread.
    public void SendFiles(string[] paths)
    {
        if (paths == null || paths.Length == 0) return;
        string[] copy = (string[])paths.Clone();
        Thread worker = new Thread(() => SendFilesWorker(copy));
        worker.IsBackground = true;
        worker.Name = "secant-clipboard file-send";
        worker.Start();
    }

    private void SendFilesWorker(string[] paths)
    {
        const long maxFileBytes = 256L * 1024 * 1024;
        const int chunkSize = 64 * 1024;
        byte[] buffer = new byte[chunkSize];

        foreach (string rawPath in paths)
        {
            if (string.IsNullOrEmpty(rawPath)) continue;
            try
            {
                if (File.Exists(rawPath))
                {
                    FileInfo fi = new FileInfo(rawPath);
                    if (fi.Length <= maxFileBytes)
                    {
                        EnqueueFileTransfer(rawPath, fi.Name, fi.Length, buffer);
                    }
                }
                else if (Directory.Exists(rawPath))
                {
                    DirectoryInfo di = new DirectoryInfo(rawPath);
                    string rootName = di.Name;
                    string baseFull = di.FullName.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
                    foreach (string file in Directory.EnumerateFiles(di.FullName, "*", SearchOption.AllDirectories))
                    {
                        FileInfo fi = new FileInfo(file);
                        if (fi.Length > maxFileBytes) continue;
                        if (!fi.FullName.StartsWith(baseFull, StringComparison.OrdinalIgnoreCase)) continue;
                        string rel = rootName + "/" + fi.FullName.Substring(baseFull.Length).Replace('\\', '/');
                        EnqueueFileTransfer(fi.FullName, rel, fi.Length, buffer);
                    }
                }
            }
            catch (Exception ex)
            {
                Log("guest to host file send error (" + rawPath + "): " + ex.Message);
            }
        }
    }

    private void EnqueueFileTransfer(string fullPath, string relativePath, long size, byte[] buffer)
    {
        string safe = SanitizeRelativePath(relativePath);
        if (safe == null) return;
        long seq = Interlocked.Increment(ref fileTransferSeq);
        string id = "g" + seq;
        string encodedName = Convert.ToBase64String(Encoding.UTF8.GetBytes(safe));
        outbound.Enqueue("FB " + id + " " + size + " " + encodedName + "\n");

        using (FileStream fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        {
            int read;
            while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
            {
                string chunkB64 = Convert.ToBase64String(buffer, 0, read);
                outbound.Enqueue("FD " + id + " " + chunkB64 + "\n");
                while (outbound.Count > 16)
                {
                    Thread.Sleep(5);
                }
            }
        }
        outbound.Enqueue("FE " + id + "\n");
        Log("guest to host file queued [" + id + "]: " + safe + " (" + size + " bytes)");
    }

    /// Starts the port thread. It runs until the process ends.
    public void Start()
    {
        Thread thread = new Thread(Run);
        thread.IsBackground = true;
        thread.Name = "secant-clipboard port";
        thread.Start();
    }

    private void Run()
    {
        while (true)
        {
            IntPtr file = SecantNative.CreateFileW(PortPath,
                SecantNative.GENERIC_READ | SecantNative.GENERIC_WRITE,
                SecantNative.SHARE_READ_WRITE, IntPtr.Zero, SecantNative.OPEN_EXISTING,
                SecantNative.FILE_FLAG_OVERLAPPED, IntPtr.Zero);
            if (file == new IntPtr(-1))
            {
                string failure = LastError();
                if (failure != lastOpenFailure)
                {
                    lastOpenFailure = failure;
                    Log("cannot open " + PortPath + ": " + failure);
                }
                Thread.Sleep(2000);
                continue;
            }

            lastOpenFailure = "";
            try
            {
                Log("port opened");
                Pump(file);
            }
            catch (Exception ex)
            {
                Log("port stopped: " + ex.Message);
            }
            finally
            {
                connected = false;
                AbortAllTransfers();
                SecantNative.CloseHandle(file);
            }
            Thread.Sleep(2000);
        }
    }

    /// Reads and writes the open port until an operation fails.
    private void Pump(IntPtr file)
    {
        IntPtr readEvent = SecantNative.CreateEventW(IntPtr.Zero, true, false, IntPtr.Zero);
        IntPtr writeEvent = SecantNative.CreateEventW(IntPtr.Zero, true, false, IntPtr.Zero);
        IntPtr readOverlapped = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(SecantNative.OVERLAPPED)));
        IntPtr writeOverlapped = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(SecantNative.OVERLAPPED)));
        IntPtr readBuffer = Marshal.AllocHGlobal(ReadBufferSize);
        try
        {
            connected = true;
            Log("connected to the host port");
            discarding = false;
            line.Clear();

            bool readPending = false;
            while (true)
            {
                if (!readPending)
                {
                    ResetOverlapped(readOverlapped, readEvent);
                    uint read;
                    if (SecantNative.ReadFile(file, readBuffer, ReadBufferSize, out read, readOverlapped))
                    {
                        Feed(readBuffer, read);
                    }
                    else
                    {
                        int error = Marshal.GetLastWin32Error();
                        if (error != SecantNative.ERROR_IO_PENDING)
                        {
                            throw new IOException("ReadFile failed with " + error);
                        }
                        readPending = true;
                    }
                }

                string message = TakeOutbound();
                while (message != null)
                {
                    WriteAll(file, message, writeOverlapped, writeEvent);
                    message = TakeOutbound();
                }

                if (readPending)
                {
                    uint status = SecantNative.WaitForSingleObject(readEvent, 100);
                    if (status == SecantNative.WAIT_OBJECT_0)
                    {
                        uint read;
                        if (!SecantNative.GetOverlappedResult(file, readOverlapped, out read, false))
                        {
                            throw new IOException("GetOverlappedResult failed with " + Marshal.GetLastWin32Error());
                        }
                        readPending = false;
                        Feed(readBuffer, read);
                    }
                    else if (status != SecantNative.WAIT_TIMEOUT)
                    {
                        throw new IOException("WaitForSingleObject returned " + status);
                    }
                }
            }
        }
        finally
        {
            connected = false;
            Marshal.FreeHGlobal(readBuffer);
            Marshal.FreeHGlobal(readOverlapped);
            Marshal.FreeHGlobal(writeOverlapped);
            SecantNative.CloseHandle(readEvent);
            SecantNative.CloseHandle(writeEvent);
        }
    }

    private string TakeOutbound()
    {
        string message;
        return outbound.TryDequeue(out message) ? message : null;
    }

    private static void ResetOverlapped(IntPtr overlapped, IntPtr eventHandle)
    {
        SecantNative.OVERLAPPED value = new SecantNative.OVERLAPPED();
        value.hEvent = eventHandle;
        Marshal.StructureToPtr(value, overlapped, false);
    }

    private static void WriteAll(IntPtr file, string message, IntPtr overlapped, IntPtr eventHandle)
    {
        byte[] bytes = Encoding.ASCII.GetBytes(message);
        IntPtr buffer = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, buffer, bytes.Length);
            ResetOverlapped(overlapped, eventHandle);
            uint written;
            if (!SecantNative.WriteFile(file, buffer, (uint)bytes.Length, out written, overlapped))
            {
                int error = Marshal.GetLastWin32Error();
                if (error != SecantNative.ERROR_IO_PENDING)
                {
                    throw new IOException("WriteFile failed with " + error);
                }
                uint status = SecantNative.WaitForSingleObject(eventHandle, WriteTimeoutMilliseconds);
                if (status != SecantNative.WAIT_OBJECT_0)
                {
                    throw new IOException("write did not finish, status " + status);
                }
                if (!SecantNative.GetOverlappedResult(file, overlapped, out written, false))
                {
                    throw new IOException("GetOverlappedResult (write) failed with " + Marshal.GetLastWin32Error());
                }
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    /// Splits the bytes into lines, as ClipboardFrame does on the host.
    private void Feed(IntPtr buffer, uint count)
    {
        if (count == 0) return;
        byte[] chunk = new byte[count];
        Marshal.Copy(buffer, chunk, 0, (int)count);
        foreach (byte value in chunk)
        {
            if (value == 0x0A)
            {
                if (!discarding) Complete();
                line.Clear();
                discarding = false;
            }
            else if (!discarding)
            {
                if (line.Count >= MaximumLine)
                {
                    discarding = true;
                    line.Clear();
                }
                else
                {
                    line.Add(value);
                }
            }
        }
    }

    private void Complete()
    {
        if (line.Count < 3) return;
        byte[] raw = line.ToArray();
        int space = Array.IndexOf(raw, (byte)0x20);
        if (space <= 0 || space >= raw.Length - 1) return;

        string tag = Encoding.ASCII.GetString(raw, 0, space);
        string rest = Encoding.ASCII.GetString(raw, space + 1, raw.Length - space - 1);

        try
        {
            if (tag == "T")
            {
                string text = Encoding.UTF8.GetString(Convert.FromBase64String(rest));
                inbound.Enqueue(new SecantInboundMessage("T", text, null));
            }
            else if (tag == "I")
            {
                byte[] png = Convert.FromBase64String(rest);
                if (png.Length > 0)
                {
                    inbound.Enqueue(new SecantInboundMessage("I", null, png));
                }
            }
            else if (tag == "FB")
            {
                HandleFileBegin(rest);
            }
            else if (tag == "FD")
            {
                HandleFileChunk(rest);
            }
            else if (tag == "FE")
            {
                HandleFileEnd(rest);
            }
        }
        catch (FormatException)
        {
            Log("ignored a line with invalid base64 for tag " + tag);
        }
        catch (Exception ex)
        {
            Log("error handling tag " + tag + ": " + ex.Message);
        }
    }

    private void HandleFileBegin(string rest)
    {
        string[] parts = rest.Split(new char[] { ' ' }, 3);
        if (parts.Length != 3) return;
        string id = parts[0];
        string relativePath = Encoding.UTF8.GetString(Convert.FromBase64String(parts[2]));
        string safeRelative = SanitizeRelativePath(relativePath);
        if (safeRelative == null)
        {
            Log("rejected unsafe file path: " + relativePath);
            return;
        }

        AbortTransfer(id);

        string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        if (string.IsNullOrEmpty(desktop))
        {
            desktop = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Desktop");
        }
        string targetPath = Path.Combine(desktop, safeRelative.Replace('/', Path.DirectorySeparatorChar));
        string parentDir = Path.GetDirectoryName(targetPath);
        if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir))
        {
            Directory.CreateDirectory(parentDir);
        }

        string finalPath = UniquePath(targetPath);
        string tempPath = finalPath + ".secant-part";
        FileStream stream = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None);
        transfers[id] = new ActiveFileTransfer(safeRelative, tempPath, finalPath, stream);
        Log("file transfer begin [" + id + "]: " + safeRelative);
    }

    private void HandleFileChunk(string rest)
    {
        string[] parts = rest.Split(new char[] { ' ' }, 2);
        if (parts.Length != 2) return;
        ActiveFileTransfer transfer;
        if (!transfers.TryGetValue(parts[0], out transfer)) return;
        byte[] bytes = Convert.FromBase64String(parts[1]);
        if (bytes.Length > 0)
        {
            transfer.Stream.Write(bytes, 0, bytes.Length);
            transfer.WrittenBytes += bytes.Length;
        }
    }

    private void HandleFileEnd(string id)
    {
        ActiveFileTransfer transfer;
        if (!transfers.TryGetValue(id, out transfer)) return;
        transfers.Remove(id);
        try
        {
            transfer.Stream.Flush();
            transfer.Stream.Dispose();
            if (File.Exists(transfer.FinalPath))
            {
                string unique = UniquePath(transfer.FinalPath);
                File.Move(transfer.TempPath, unique);
                Log("file transfer complete [" + id + "]: " + unique + " (" + transfer.WrittenBytes + " bytes)");
            }
            else
            {
                File.Move(transfer.TempPath, transfer.FinalPath);
                Log("file transfer complete [" + id + "]: " + transfer.FinalPath + " (" + transfer.WrittenBytes + " bytes)");
            }
        }
        catch (Exception ex)
        {
            Log("file transfer finish failed [" + id + "]: " + ex.Message);
            try { if (File.Exists(transfer.TempPath)) File.Delete(transfer.TempPath); } catch { }
        }
    }

    private void AbortTransfer(string id)
    {
        ActiveFileTransfer transfer;
        if (!transfers.TryGetValue(id, out transfer)) return;
        transfers.Remove(id);
        try { transfer.Stream.Dispose(); } catch { }
        try { if (File.Exists(transfer.TempPath)) File.Delete(transfer.TempPath); } catch { }
    }

    private void AbortAllTransfers()
    {
        foreach (string id in new List<string>(transfers.Keys))
        {
            AbortTransfer(id);
        }
    }

    private static string SanitizeRelativePath(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        if (raw.StartsWith("/") || raw.StartsWith("\\")) return null;
        if (raw.IndexOf('\0') >= 0 || raw.IndexOf('\\') >= 0) return null;
        string[] parts = raw.Split('/');
        if (parts.Length == 0) return null;
        char[] invalid = Path.GetInvalidFileNameChars();
        foreach (string part in parts)
        {
            if (string.IsNullOrEmpty(part) || part == "." || part == "..") return null;
            if (part.IndexOf(':') >= 0) return null;
            if (part.IndexOfAny(invalid) >= 0) return null;
        }
        return string.Join("/", parts);
    }

    private static string UniquePath(string path)
    {
        if (!File.Exists(path)) return path;
        string dir = Path.GetDirectoryName(path);
        string stem = Path.GetFileNameWithoutExtension(path);
        string ext = Path.GetExtension(path);
        for (int i = 1; i < 10000; i++)
        {
            string candidate = Path.Combine(dir, stem + " (" + i + ")" + ext);
            if (!File.Exists(candidate)) return candidate;
        }
        return Path.Combine(dir, stem + " (" + Guid.NewGuid().ToString("N").Substring(0, 8) + ")" + ext);
    }

    private static string LastError()
    {
        int code = Marshal.GetLastWin32Error();
        return code + " " + new Win32Exception(code).Message;
    }
}
'@

Add-Type -TypeDefinition $source -Language CSharp
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[SecantPort]::LogPath = $LogPath
[SecantPort]::Log("agent started, pid $PID")

$port = New-Object SecantPort
$port.Start()

function Convert-ImageToPngBytes([System.Drawing.Image]$image) {
    $ms = New-Object System.IO.MemoryStream
    try {
        $image.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        return ,$ms.ToArray()
    } finally {
        $ms.Dispose()
    }
}

# The clipboard content the two sides last agreed on. Changes away from it go
# to the host; values written from the host are remembered here so they are not
# echoed back. Whatever is on the clipboard at start stays with the guest.
$script:lastText = $null
$script:lastImageHash = $null
$script:lastFileDropSig = $null
try {
    if ([System.Windows.Forms.Clipboard]::ContainsText()) {
        $script:lastText = [System.Windows.Forms.Clipboard]::GetText()
    } elseif ([System.Windows.Forms.Clipboard]::ContainsImage()) {
        $img = [System.Windows.Forms.Clipboard]::GetImage()
        if ($null -ne $img) {
            try {
                $png = Convert-ImageToPngBytes $img
                $script:lastImageHash = [SecantPort]::Sha256Hex($png)
            } finally {
                $img.Dispose()
            }
        }
    } elseif ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
        $list = [System.Windows.Forms.Clipboard]::GetFileDropList()
        $script:lastFileDropSig = ($list -join '|')
    }
} catch {
    [SecantPort]::Log("clipboard not readable at start: $($_.Exception.Message)")
}

$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = 500
$script:timer.add_Tick({
    try {
        $incoming = $port.TakeInboundMessage()
        while ($null -ne $incoming) {
            if ($incoming.Kind -eq 'T') {
                [System.Windows.Forms.Clipboard]::SetText($incoming.Text)
                $script:lastText = [System.Windows.Forms.Clipboard]::GetText()
                $script:lastImageHash = $null
                [SecantPort]::Log("host to guest text: $($incoming.Text.Length) characters")
            } elseif ($incoming.Kind -eq 'I') {
                $ms = New-Object System.IO.MemoryStream(, $incoming.Bytes)
                try {
                    $decoded = [System.Drawing.Image]::FromStream($ms)
                    try {
                        $bitmap = New-Object System.Drawing.Bitmap($decoded)
                        try {
                            [System.Windows.Forms.Clipboard]::SetImage($bitmap)
                            $pngCheck = Convert-ImageToPngBytes $bitmap
                            $script:lastImageHash = [SecantPort]::Sha256Hex($pngCheck)
                            $script:lastText = $null
                            [SecantPort]::Log("host to guest image: $($incoming.Bytes.Length) bytes")
                        } finally {
                            $bitmap.Dispose()
                        }
                    } finally {
                        $decoded.Dispose()
                    }
                } finally {
                    $ms.Dispose()
                }
            }
            $incoming = $port.TakeInboundMessage()
        }

        if ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $text = [System.Windows.Forms.Clipboard]::GetText()
            if ($text -cne $script:lastText) {
                $script:lastText = $text
                $script:lastImageHash = $null
                if ($port.SendText($text)) {
                    [SecantPort]::Log("guest to host text: $($text.Length) characters")
                }
            }
        } elseif ([System.Windows.Forms.Clipboard]::ContainsImage()) {
            $img = [System.Windows.Forms.Clipboard]::GetImage()
            if ($null -ne $img) {
                try {
                    $png = Convert-ImageToPngBytes $img
                    $hash = [SecantPort]::Sha256Hex($png)
                    if ($hash -ne $script:lastImageHash) {
                        $script:lastImageHash = $hash
                        $script:lastText = $null
                        $script:lastFileDropSig = $null
                        if ($port.SendImage($png)) {
                            [SecantPort]::Log("guest to host image: $($png.Length) bytes")
                        }
                    }
                } finally {
                    $img.Dispose()
                }
            }
        } elseif ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
            $dropList = [System.Windows.Forms.Clipboard]::GetFileDropList()
            if ($null -ne $dropList -and $dropList.Count -gt 0) {
                $paths = New-Object string[] $dropList.Count
                $dropList.CopyTo($paths, 0)
                $sig = ($paths -join '|')
                if ($sig -cne $script:lastFileDropSig) {
                    $script:lastFileDropSig = $sig
                    $script:lastText = $null
                    $script:lastImageHash = $null
                    $port.SendFiles($paths)
                    [SecantPort]::Log("guest to host file drop list: $($paths.Length) item(s)")
                }
            }
        }
    } catch {
        # The clipboard is locked by another program now and then; the next tick retries.
        [SecantPort]::Log("clipboard step skipped: $($_.Exception.Message)")
    }
})
$script:timer.Start()

[System.Windows.Forms.Application]::Run()
