# Sets the Text Select (IBeam) pointer to the colour I-beam in cursors\intersect-ibeam.cur.
#
# Windows' default I-beam is monochrome. viogpudo's hardware cursor refuses monochrome shapes, so
# text fields fall back to a slow software cursor. The colour I-beam is a 32-bit .cur, which the
# hardware cursor accepts.
#
# The file is copied to %ProgramFiles%\Intersect\cursors. IBeam is set for the current user and for
# new users (through the Default profile), but only where no pointer is set yet: a pointer that
# the user chose is left alone. The current user's pointers are reloaded at once with
# SystemParametersInfo(SPI_SETCURSORS).
# Run elevated. Exit code 0: the registry steps succeeded (or were already done). The SPI_SETCURSORS
# reload is only a warning. Exit code 1: a registry step or the file copy failed.

param(
    [string]$Source = (Join-Path $PSScriptRoot '..\cursors\intersect-ibeam.cur')
)

$ErrorActionPreference = 'Continue'
$script:failed = 0

$destDir = Join-Path $env:ProgramFiles 'Intersect\cursors'
$dest = Join-Path $destDir 'intersect-ibeam.cur'

try {
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    Copy-Item -LiteralPath $Source -Destination $dest -Force -ErrorAction Stop
    Write-Output "copied $Source to $dest"
} catch {
    Write-Output "copy failed: $_"
    exit 1
}

# Sets IBeam at $KeyPath to the colour I-beam, unless a value is already there.
function Set-IBeamIfEmpty {
    param([string]$KeyPath, [string]$Label)
    try {
        if (-not (Test-Path -LiteralPath $KeyPath)) {
            New-Item -Path $KeyPath -Force | Out-Null
        }
        $current = (Get-ItemProperty -LiteralPath $KeyPath -Name IBeam -ErrorAction SilentlyContinue).IBeam
        if (-not [string]::IsNullOrEmpty($current)) {
            if ($current -eq $dest) {
                Write-Output "$Label : IBeam is already $dest"
            } else {
                Write-Output "$Label : IBeam is set to $current, so it is not changed"
            }
            return
        }
        New-ItemProperty -LiteralPath $KeyPath -Name IBeam -Value $dest -PropertyType ExpandString -Force | Out-Null
        Write-Output "$Label : IBeam set to $dest"
    } catch {
        Write-Output "$Label : failed: $_"
        $script:failed++
    }
}

# The current user. HKCU is the logged-on user, because the guest tools run as that user.
Set-IBeamIfEmpty -KeyPath 'HKCU:\Control Panel\Cursors' -Label 'current user'

# New users: the Default profile's hive is loaded, changed and unloaded again.
$defaultHive = 'HKU\IntersectDefault'
$defaultNtuser = "$env:SystemDrive\Users\Default\NTUSER.DAT"
& reg.exe load $defaultHive $defaultNtuser | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Output "could not load $defaultNtuser (reg exit $LASTEXITCODE)"
    $script:failed++
} else {
    try {
        Set-IBeamIfEmpty -KeyPath 'Registry::HKEY_USERS\IntersectDefault\Control Panel\Cursors' -Label 'default profile'
    } finally {
        # Release the provider handles and retry the unload, which fails while the hive is in use.
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        $unloaded = $false
        for ($attempt = 0; $attempt -lt 5 -and -not $unloaded; $attempt++) {
            & reg.exe unload $defaultHive | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $unloaded = $true
            } else {
                Start-Sleep -Seconds 1
                [GC]::Collect()
            }
        }
        if ($unloaded) {
            Write-Output "unloaded $defaultHive"
        } else {
            Write-Output "could not unload $($defaultHive): it stays loaded until restart"
            $script:failed++
        }
    }
}

# Reload the current user's pointers now (SPI_SETCURSORS, with SPIF_UPDATEINIFILE | SPIF_SENDCHANGE).
Add-Type -Namespace Intersect -Name CursorNative -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, System.IntPtr pvParam, uint fWinIni);
'@
$SPI_SETCURSORS = 0x0057
$applied = [Intersect.CursorNative]::SystemParametersInfo($SPI_SETCURSORS, 0, [IntPtr]::Zero, 0x03)
if ($applied) {
    Write-Output 'pointers reloaded (SPI_SETCURSORS)'
} else {
    # Only a warning: the registry value is what counts, and the cursor changed in testing even so.
    $spiError = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    Write-Output "SPI_SETCURSORS returned FALSE (Win32 error $spiError); the change applies at the next sign-in if not already applied"
}

if ($script:failed -gt 0) {
    Write-Output "$($script:failed) step(s) failed"
    exit 1
}
exit 0
