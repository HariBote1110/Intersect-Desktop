# Turns on the hardware cursor of viogpudo (the virtio-gpu display driver).
#
# viogpudo reads HWCursor when it starts, from the driver key of its device. The INF sets it to 0,
# so the key is changed here and the display device is restarted so that the driver reads it again.
# Run elevated. Exit code 0: at least one key was set. Exit code 1: viogpudo was not found.

$ErrorActionPreference = 'Continue'

$displayClass = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$virtioGpuId = 'PCI\VEN_1AF4&DEV_1050*'

$set = 0
Get-ChildItem -Path $displayClass -ErrorAction SilentlyContinue | ForEach-Object {
    $props = Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue
    if ($null -eq $props) { return }
    $matching = [string]$props.MatchingDeviceId
    if ($props.InfSection -eq 'VioGpuDod_Inst' -or $matching -like $virtioGpuId) {
        New-ItemProperty -Path $_.PSPath -Name 'HWCursor' -Value 1 -PropertyType DWord -Force | Out-Null
        Write-Output "HWCursor = 1 set on $($_.PSChildName)"
        $set++
    }
}

Write-Output "HWCursor set on $set key(s)"
if ($set -eq 0) {
    Write-Output 'viogpudo driver key not found: the display driver is not installed.'
    exit 1
}

# The driver reads HWCursor at start, so restart every virtio-gpu display device.
$restarted = 0
Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceId -like $virtioGpuId } |
    ForEach-Object {
        Write-Output "restarting $($_.InstanceId)"
        & pnputil.exe /restart-device $_.InstanceId
        $restarted++
    }
Write-Output "restarted $restarted device(s)"
exit 0
