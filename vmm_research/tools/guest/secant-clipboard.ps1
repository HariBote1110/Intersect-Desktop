# secant-clipboard.ps1: the guest end of the shared clipboard of the Secant VMM
# (vmm --clipboard). It opens the virtio-serial port org.secant.clipboard, which
# vioser exposes as \\.\Global\org.secant.clipboard, and keeps the Windows
# clipboard and the host pasteboard in step, one text at a time.
#
# Wire format: one line per message, "T <base64 of the UTF-8 text>", the same as
# VMMCore's ClipboardFrame. Lines that are not understood are ignored.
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

public sealed class SecantPort
{
    public const string PortPath = @"\\.\Global\org.secant.clipboard";
    public const int MaximumLine = 16 << 20;
    public const int ReadBufferSize = 64 * 1024;
    public const int WriteTimeoutMilliseconds = 5000;
    private const long MaximumLogBytes = 1024 * 1024;

    /// Where Log writes. Set by the script before anything else runs.
    public static string LogPath = "";

    private readonly ConcurrentQueue<string> inbound = new ConcurrentQueue<string>();
    private readonly ConcurrentQueue<string> outbound = new ConcurrentQueue<string>();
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

    public bool Connected { get { return connected; } }

    /// The next text received from the host, or null.
    public string TakeInbound()
    {
        string text;
        return inbound.TryDequeue(out text) ? text : null;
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
        if (line.Count < 2 || line[0] != 0x54 || line[1] != 0x20) return;
        try
        {
            string encoded = Encoding.ASCII.GetString(line.ToArray(), 2, line.Count - 2);
            inbound.Enqueue(Encoding.UTF8.GetString(Convert.FromBase64String(encoded)));
        }
        catch (FormatException)
        {
            Log("ignored a line that is not valid base64");
        }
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

[SecantPort]::LogPath = $LogPath
[SecantPort]::Log("agent started, pid $PID")

$port = New-Object SecantPort
$port.Start()

# The clipboard text the two sides last agreed on. A change of the Windows clipboard
# away from it goes to the host; text written from the host is remembered here, so
# it is not sent back. Whatever is on the clipboard at start stays with the guest.
$script:lastText = $null
try {
    if ([System.Windows.Forms.Clipboard]::ContainsText()) {
        $script:lastText = [System.Windows.Forms.Clipboard]::GetText()
    }
} catch {
    [SecantPort]::Log("clipboard not readable at start: $($_.Exception.Message)")
}

$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = 500
$script:timer.add_Tick({
    try {
        $incoming = $port.TakeInbound()
        while ($null -ne $incoming) {
            [System.Windows.Forms.Clipboard]::SetText($incoming)
            $script:lastText = [System.Windows.Forms.Clipboard]::GetText()
            [SecantPort]::Log("host to guest: $($incoming.Length) characters")
            $incoming = $port.TakeInbound()
        }

        if ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $text = [System.Windows.Forms.Clipboard]::GetText()
            if ($text -cne $script:lastText) {
                $script:lastText = $text
                if ($port.SendText($text)) {
                    [SecantPort]::Log("guest to host: $($text.Length) characters")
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
