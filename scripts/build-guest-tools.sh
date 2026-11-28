#!/bin/bash
set -euo pipefail

# Build Packaging/GuestTools: the Windows guest tools that Intersect installs at first logon.
#
# Inputs (already on disk, nothing is downloaded):
#   - vmm_research/external/virtio-win/virtio-win-0.1.302.iso: the w11/ARM64 drivers
#     (viogpudo, vioserial, viofs) and virtiofs.exe, plus the virtio-win licence (BSD-3);
#   - vmm_research/external/winfsp/winfsp-2.2.26323.msi: the WinFsp installer, and its
#     licence (License.txt inside the MSI, read with 7z);
#   - vmm_research/tools/guest/secant-clipboard.ps1: the clipboard agent.
#
# Output: Packaging/GuestTools/ (replaced on every run), with install.cmd and MANIFEST.txt.
# Requires bsdtar (macOS), 7z (p7zip, e.g. `brew install p7zip`) and shasum.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "${script_dir}/.." && pwd)"

virtio_version="0.1.302"
winfsp_version="2.2.26323"
virtio_iso="${root_dir}/vmm_research/external/virtio-win/virtio-win-${virtio_version}.iso"
winfsp_msi="${root_dir}/vmm_research/external/winfsp/winfsp-${winfsp_version}.msi"
clipboard_script="${root_dir}/vmm_research/tools/guest/secant-clipboard.ps1"
out_dir="${root_dir}/Packaging/GuestTools"

for tool in bsdtar 7z shasum; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "error: ${tool} is required" >&2
        exit 1
    fi
done
for input in "${virtio_iso}" "${winfsp_msi}" "${clipboard_script}"; do
    if [ ! -f "${input}" ]; then
        echo "error: missing input ${input}" >&2
        exit 1
    fi
done

work_dir="$(mktemp -d)"
trap 'chmod -R u+w "${work_dir}" 2>/dev/null || true; rm -rf "${work_dir}"' EXIT
stage_dir="${work_dir}/GuestTools"

# Drivers: the ARM64 files for Windows 11, read from the ISO. The .pdb files are skipped.
iso_driver_files=(
    "viogpudo/w11/ARM64/viogpudo.inf"
    "viogpudo/w11/ARM64/viogpudo.sys"
    "viogpudo/w11/ARM64/viogpudo.cat"
    "viogpudo/w11/ARM64/vgpusrv.exe"
    "viogpudo/w11/ARM64/viogpuap.exe"
    "viogpudo/w11/ARM64/viogpures.exe"
    "vioserial/w11/ARM64/vioser.inf"
    "vioserial/w11/ARM64/vioser.sys"
    "vioserial/w11/ARM64/vioser.cat"
    "viofs/w11/ARM64/viofs.inf"
    "viofs/w11/ARM64/viofs.sys"
    "viofs/w11/ARM64/viofs.cat"
    "viofs/w11/ARM64/virtiofs.exe"
)

mkdir -p "${stage_dir}/drivers/viogpudo" "${stage_dir}/drivers/vioser" "${stage_dir}/drivers/viofs" \
    "${stage_dir}/clipboard" "${stage_dir}/winfsp" "${stage_dir}/licenses"

# Some w11 files in the ISO are hard links to the 2k25 entries, so those folders are read too (.pdb skipped).
bsdtar --no-same-permissions --exclude '*.pdb' -xf "${virtio_iso}" -C "${work_dir}" \
    viogpudo/w11/ARM64 viogpudo/2k25/ARM64 vioserial/w11/ARM64 vioserial/2k25/ARM64 viofs/w11/ARM64 \
    virtio-win_license.txt

for path in "${iso_driver_files[@]}"; do
    # viogpudo/w11/ARM64/x -> drivers/viogpudo/x, and likewise for vioser (the folder name is vioser).
    folder="${path%%/*}"
    name="$(basename "${path}")"
    case "${folder}" in
        vioserial) target="vioser" ;;
        *) target="${folder}" ;;
    esac
    cp "${work_dir}/${path}" "${stage_dir}/drivers/${target}/${name}"
done

cp "${work_dir}/virtio-win_license.txt" "${stage_dir}/licenses/virtio-win_license.txt"
cp "${winfsp_msi}" "${stage_dir}/winfsp/winfsp-${winfsp_version}.msi"
7z e -y -so "${winfsp_msi}" License.txt > "${stage_dir}/licenses/winfsp-License.txt"
cp "${clipboard_script}" "${stage_dir}/clipboard/secant-clipboard.ps1"

# install.cmd, written with LF here and converted to CRLF below. Keep it ASCII.
cat > "${work_dir}/install.cmd.lf" <<'EOF'
@echo off
REM Intersect guest tools. Run as administrator, from any folder:
REM   install.cmd
REM Safe to run again: each step checks or replaces what is already in place.
REM Every step's errorlevel is written to the log. The script always exits 0, so a
REM failed step does not stop the others.
setlocal EnableExtensions
set "SRC=%~dp0"
set "DEST=%ProgramFiles%\Intersect"
set "LOGDIR=%ProgramData%\Intersect"
set "LOG=%LOGDIR%\guest-tools-install.log"

if not exist "%LOGDIR%\" mkdir "%LOGDIR%"
call :log "install.cmd start, source %SRC%"

REM 0. The steps below change the system, so they need an elevated prompt.
net session >nul 2>&1
if errorlevel 1 call :log "not elevated: the steps below will probably fail"

REM 1. Drivers: add viogpudo, vioser and viofs to the driver store and install them
REM    wherever they match a device. pnputil is safe to repeat.
call :pnp "%SRC%drivers\viogpudo\viogpudo.inf"
call :pnp "%SRC%drivers\vioser\vioser.inf"
call :pnp "%SRC%drivers\viofs\viofs.inf"

REM 2. WinFsp: install silently, unless the WinFsp launcher service is already there.
call :winfsp

REM 3. Shared folder: copy virtiofs.exe, then create or update the VirtioFsSvc service
REM    (tag share, mounted at Z:, case-insensitive) and start it.
if not exist "%DEST%\" mkdir "%DEST%"
copy /y "%SRC%drivers\viofs\virtiofs.exe" "%DEST%\virtiofs.exe" >nul
call :report "copy virtiofs.exe" %errorlevel%
call :virtiofs_service

REM 4. Clipboard: copy the agent, then create or replace the logon task that runs it
REM    hidden, with the highest rights (as the hand install did).
copy /y "%SRC%clipboard\secant-clipboard.ps1" "%DEST%\secant-clipboard.ps1" >nul
call :report "copy secant-clipboard.ps1" %errorlevel%
schtasks /Create /F /TN "Intersect Clipboard" /SC ONLOGON /RL HIGHEST /TR "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%DEST%\secant-clipboard.ps1\"" >nul
call :report "schtasks Intersect Clipboard" %errorlevel%

call :log "install.cmd end"
exit /b 0

REM ---- subroutines ----

:log
REM %~1: a plain message. Appends it, with a timestamp, to the log and shows it.
echo %date% %time% %~1>>"%LOG%"
echo %~1
goto :eof

:report
REM %~1: the step's name. %~2: its errorlevel.
if "%~2"=="0" call :log "%~1: ok"
if not "%~2"=="0" call :log "%~1: FAILED, errorlevel %~2"
goto :eof

:pnp
REM %~1: an INF file to add to the driver store and install where it matches.
pnputil /add-driver "%~1" /install >nul
call :report "pnputil %~nx1" %errorlevel%
goto :eof

:winfsp
REM Install WinFsp only when the WinFsp launcher service is missing.
sc query WinFsp.Launcher >nul 2>&1
if errorlevel 1 goto :winfsp_install
call :log "WinFsp already installed: skipped"
goto :eof

:winfsp_install
REM WinFsp is installed for every user, silently, without a restart.
msiexec /i "%SRC%winfsp\winfsp-2.2.26323.msi" /qn /norestart
call :report "install WinFsp 2.2.26323" %errorlevel%
goto :eof

:virtiofs_service
REM Create the service. If it already exists, sc create fails and the same settings are applied with sc config.
sc create VirtioFsSvc binPath= "\"%DEST%\virtiofs.exe\" -t share -m Z: -i" start= auto DisplayName= "Intersect VirtIO-FS" depend= "WinFsp.Launcher/VirtioFsDrv" >nul
if errorlevel 1 sc config VirtioFsSvc binPath= "\"%DEST%\virtiofs.exe\" -t share -m Z: -i" start= auto depend= "WinFsp.Launcher/VirtioFsDrv" >nul
call :report "configure VirtioFsSvc" %errorlevel%
REM Start the service unless it is already running.
sc query VirtioFsSvc | find "RUNNING" >nul
if errorlevel 1 sc start VirtioFsSvc >nul
call :report "start VirtioFsSvc" %errorlevel%
goto :eof
EOF

awk '{ printf "%s\r\n", $0 }' "${work_dir}/install.cmd.lf" > "${stage_dir}/install.cmd"
rm "${work_dir}/install.cmd.lf"

# MANIFEST.txt: every file, with its path relative to GuestTools, size in bytes and SHA-256.
# No timestamps, and the files are sorted, so the output is the same on every run.
manifest="${stage_dir}/MANIFEST.txt"
{
    echo "# Intersect GuestTools"
    echo "# virtio-win ${virtio_version} (viogpudo, vioser, viofs: w11/ARM64)"
    echo "# WinFsp ${winfsp_version}"
    echo "# path<TAB>size<TAB>sha256"
    cd "${stage_dir}"
    LC_ALL=C find . -type f ! -name MANIFEST.txt | LC_ALL=C sort | while IFS= read -r file; do
        rel="${file#./}"
        size="$(stat -f %z "${file}")"
        sha="$(shasum -a 256 "${file}" | cut -d ' ' -f 1)"
        printf '%s\t%s\t%s\n' "${rel}" "${size}" "${sha}"
    done
} > "${manifest}"

rm -rf "${out_dir}"
mkdir -p "$(dirname "${out_dir}")"
cp -R "${stage_dir}" "${out_dir}"

total_bytes="$(LC_ALL=C find "${out_dir}" -type f -exec stat -f %z {} + | awk '{ s += $1 } END { print s + 0 }')"
echo "Built ${out_dir} (${total_bytes} bytes, $(find "${out_dir}" -type f | wc -l | tr -d ' ') files)"
