# Renames the Intersect USB NCM adapter so Task Manager and Device Manager show
# "Intersect Ethernet" (without "#2" or "UsbNcm Host Device").
# Uses SetupAPI (SPDRP_FRIENDLYNAME) for the PnP instance and updates DriverDesc
# under the Net class key, then restarts the adapter.
# Run elevated. Exit code 0: updated at least one adapter. Exit code 1: not found.

$ErrorActionPreference = 'Continue'

$targetName = 'Intersect Ethernet'
$netClassGuid = [Guid]'{4d36e972-e325-11ce-bfc1-08002be10318}'
$netClassPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class IntersectPnpRename {
    private const uint DIGCF_PRESENT = 0x00000002;
    private const uint SPDRP_DEVICEDESC = 0x00000000;
    private const uint SPDRP_FRIENDLYNAME = 0x0000000C;

    [StructLayout(LayoutKind.Sequential)]
    private struct SP_DEVINFO_DATA {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr SetupDiGetClassDevs(
        ref Guid classGuid, string enumerator, IntPtr hwndParent, uint flags);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiEnumDeviceInfo(
        IntPtr deviceInfoSet, uint memberIndex, ref SP_DEVINFO_DATA deviceInfoData);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiGetDeviceInstanceId(
        IntPtr deviceInfoSet, ref SP_DEVINFO_DATA deviceInfoData,
        StringBuilder deviceInstanceId, uint deviceInstanceIdSize, out uint requiredSize);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiSetDeviceRegistryProperty(
        IntPtr deviceInfoSet, ref SP_DEVINFO_DATA deviceInfoData,
        uint property, byte[] propertyBuffer, uint propertyBufferSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr deviceInfoSet);

    public static int SetFriendlyName(Guid classGuid, string instancePrefix, string friendlyName) {
        IntPtr hDevInfo = SetupDiGetClassDevs(ref classGuid, null, IntPtr.Zero, DIGCF_PRESENT);
        if (hDevInfo == IntPtr.Zero || hDevInfo == new IntPtr(-1)) return 0;
        int updated = 0;
        try {
            byte[] nameBytes = Encoding.Unicode.GetBytes(friendlyName + "\0");
            for (uint i = 0; ; i++) {
                var data = new SP_DEVINFO_DATA();
                data.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
                if (!SetupDiEnumDeviceInfo(hDevInfo, i, ref data)) break;

                var sb = new StringBuilder(512);
                uint req;
                if (!SetupDiGetDeviceInstanceId(hDevInfo, ref data, sb, (uint)sb.Capacity, out req)) continue;
                string id = sb.ToString();
                if (!id.StartsWith(instancePrefix, StringComparison.OrdinalIgnoreCase)) continue;

                if (SetupDiSetDeviceRegistryProperty(hDevInfo, ref data, SPDRP_FRIENDLYNAME, nameBytes, (uint)nameBytes.Length)) {
                    updated++;
                }
                SetupDiSetDeviceRegistryProperty(hDevInfo, ref data, SPDRP_DEVICEDESC, nameBytes, (uint)nameBytes.Length);
            }
        } finally {
            SetupDiDestroyDeviceInfoList(hDevInfo);
        }
        return updated;
    }
}
"@

$pnpUpdated = [IntersectPnpRename]::SetFriendlyName($netClassGuid, 'USB\VID_1209&PID_0001', $targetName)
Write-Output "SetupAPI FriendlyName set on $pnpUpdated device(s)"

$classUpdated = 0
Get-ChildItem -Path $netClassPath -ErrorAction SilentlyContinue | ForEach-Object {
    $props = Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue
    if ($null -eq $props) { return }
    $matching = [string]$props.MatchingDeviceId
    $desc = [string]$props.DriverDesc
    if ($matching -like 'usb\class_02&subclass_0d*' -or $matching -like 'usb\vid_1209&pid_0001*' -or $desc -like 'UsbNcm Host Device*' -or $desc -like 'Intersect Ethernet*') {
        Set-ItemProperty -Path $_.PSPath -Name 'DriverDesc' -Value $targetName -ErrorAction SilentlyContinue
        Write-Output "DriverDesc = $targetName set on $($_.PSChildName)"
        $classUpdated++
    }
}

if ($pnpUpdated -eq 0 -and $classUpdated -eq 0) {
    Write-Output 'Intersect USB NCM adapter not found.'
    exit 1
}

$restarted = 0
Get-PnpDevice -Class Net -PresentOnly -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceId -like 'USB\VID_1209&PID_0001*' } |
    ForEach-Object {
        Write-Output "restarting $($_.InstanceId)"
        & pnputil.exe /restart-device $_.InstanceId
        $restarted++
    }
Write-Output "restarted $restarted device(s)"
exit 0
