#!/bin/bash
# One-time unattended installation of FFXIV: Dawntrail benchmark and PresentMon v2.6.0
# into the win-e0 guest image, producing disk-ffxiv-ready.img and efi-vars-ffxiv-ready.fd.
set -euo pipefail

REPO="/Users/yuki/GitHub/Intersect-Desktop"
EXT="$REPO/vmm_research/external"
WIN="$EXT/images/win-e0"
BENCH="$EXT/ffxiv-bench"
BIN="$BENCH/bin/secant-04d34cd"
FW="$REPO/vmm_research/firmware/SECANT_EFI.fd"
GPU_DEPS="$REPO/build/Intersect Desktop.app/Contents/Resources/gpu-deps"
SRC_FFXIV="$BENCH/share/ffxiv"
SRC_PM="$BENCH/tools/PresentMon-2.6.0-x64.exe"
WATCH="$REPO/vmm_research/tools/ffxiv-bench/watch_host.py"

LOG_DIR="$BENCH/install-log"
VMMLOG="$LOG_DIR/vmm-install.log"
FIFO="$WIN/ctl-install.fifo"
ISO="$BENCH/install-ffxiv.iso"
STAGE=""
ATTACHED_DEV=""

cleanup() {
  if [ -n "$ATTACHED_DEV" ]; then
    diskutil unmountDisk "$ATTACHED_DEV" >/dev/null 2>&1 || true
    hdiutil detach "$ATTACHED_DEV" >/dev/null 2>&1 || true
  fi
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then
    rm -rf "$STAGE"
  fi
  rm -f "$ISO" "$FIFO"
}
trap cleanup EXIT

if ps -axo command | grep -v grep | grep -q "win-e0/disk.img"; then
  echo "error: win-e0/disk.img is currently in use by another process" >&2
  exit 1
fi
if [ -d /Volumes/Untitled/e0 ]; then
  echo "error: guest disk appears to be mounted at /Volumes/Untitled" >&2
  exit 1
fi

for path in "$BIN" "$FW" "$WIN/disk-pristine.img" "$WIN/efi-vars-pristine.fd" \
            "$SRC_FFXIV/game/ffxiv_dx11.exe" "$SRC_PM" "$GPU_DEPS" "$WATCH"; do
  if [ ! -e "$path" ]; then
    echo "error: required path not found: $path" >&2
    exit 1
  fi
done

mkdir -p "$LOG_DIR"
STAGE=$(mktemp -d "$BENCH/.stage-install.XXXXXX")
mkdir -p "$STAGE/e0auto"

echo "[install] staging FFXIV files via APFS clone..."
cp -Rc "$SRC_FFXIV" "$STAGE/ffxiv"
cp -c "$SRC_PM" "$STAGE/PresentMon.exe"

python3 - "$STAGE/e0auto/loop.cmd" <<'PY'
import pathlib, sys
script = "\r\n".join([
    "@echo off",
    "setlocal EnableExtensions",
    'set "DRV=%~d1"',
    'set "OUT_BASE=%~2"',
    'set "OUT_DIR=%OUT_BASE%ffxiv-install\\"',
    'mkdir "%OUT_DIR%" 2>nul',
    'set "LOG=%OUT_DIR%install.log"',
    'echo %DATE% %TIME% install start DRV=%DRV% > "%LOG%"',
    "",
    'robocopy "%DRV%\\ffxiv" C:\\ffxiv /E /NFL /NDL /NP /R:2 /W:2 /MT:4 >> "%LOG%" 2>&1',
    'set "RC=%ERRORLEVEL%"',
    'echo %DATE% %TIME% robocopy_exit=%RC% >> "%LOG%"',
    "",
    'copy /Y "%DRV%\\PresentMon.exe" C:\\e0\\PresentMon.exe >> "%LOG%" 2>&1',
    'set "PM_RC=%ERRORLEVEL%"',
    'echo %DATE% %TIME% copy_presentmon_exit=%PM_RC% >> "%LOG%"',
    "",
    'set "STATUS=OK"',
    'if %RC% GEQ 8 set "STATUS=FAIL_ROBOCOPY"',
    'if %PM_RC% NEQ 0 set "STATUS=FAIL_PRESENTMON"',
    'if not exist C:\\ffxiv\\game\\ffxiv_dx11.exe set "STATUS=MISSING_FFXIV"',
    'if not exist C:\\e0\\PresentMon.exe set "STATUS=MISSING_PRESENTMON"',
    "",
    'dir C:\\ffxiv\\game\\ffxiv_dx11.exe C:\\e0\\PresentMon.exe >> "%LOG%" 2>&1',
    'echo %DATE% %TIME% status=%STATUS% >> "%LOG%"',
    'echo %STATUS% > "%OUT_DIR%DONE.txt"',
    "shutdown /s /t 10",
    "exit /b 0",
    "",
])
pathlib.Path(sys.argv[1]).write_bytes(script.encode("ascii"))
PY

echo "[install] building UDF ISO at $ISO..."
rm -f "$ISO"
hdiutil makehybrid -udf -default-volume-name FFXIVINST -o "$ISO" "$STAGE" >/dev/null

# Reclaim staging directory immediately after ISO creation.
rm -rf "$STAGE"
STAGE=""

echo "[install] cloning pristine win-e0 image..."
rm -f "$WIN/disk.img" "$WIN/efi-vars.fd" "$FIFO"
cp -c "$WIN/disk-pristine.img" "$WIN/disk.img"
cp -c "$WIN/efi-vars-pristine.fd" "$WIN/efi-vars.fd"

echo "[install] booting secant-04d34cd headless for guest installation..."
SECANT_VIRTIO_TRACE=0 caffeinate -dimsu "$BIN" \
  --firmware "$FW" \
  --vars "$WIN/efi-vars.fd" \
  --nvme "$WIN/disk.img" \
  --cpus 4 \
  --memory-mib 8192 \
  --usb-input \
  --usb-net \
  --usb-cdrom "$ISO" \
  --virtio-gpu 1920x1080 \
  --virtio-gpu-3d \
  --gpu-boot-framebuffer \
  --display-size 1920x1080 \
  --control-fifo "$FIFO" \
  --gpu-deps "$GPU_DEPS" \
  > "$VMMLOG" 2>&1 &
CAF=$!

sleep 3
if ! kill -0 "$CAF" 2>/dev/null; then
  echo "error: secant failed to start; check $VMMLOG" >&2
  exit 1
fi

python3 "$WATCH" "$CAF" "$VMMLOG" "$LOG_DIR" "$FIFO" --timeout-min 20 > "$LOG_DIR/watch-stdout.log" 2>&1 &
WPID=$!

set +e
wait "$CAF"
SECANT_RC=$?
set -e
wait "$WPID" 2>/dev/null || true
echo "[install] secant exited with status $SECANT_RC"

if ! grep -q "stopped after" "$VMMLOG"; then
  echo "error: VMM log does not report a clean stop; check $VMMLOG" >&2
  exit 1
fi

echo "[install] mounting disk.img read-only to verify installation..."
ATTACHED_DEV=$(hdiutil attach -readonly -nomount "$WIN/disk.img" | head -1 | awk '{print $1}')
DATA_SLICE=$(diskutil list "$ATTACHED_DEV" | awk '/Microsoft Basic Data/{print $NF; exit}')
if [ -z "$DATA_SLICE" ]; then
  DATA_SLICE="$(basename "$ATTACHED_DEV")s3"
fi
diskutil mount readOnly "/dev/$DATA_SLICE" >/dev/null
sleep 1

MNT=$(python3 -c 'import plistlib, subprocess, sys; d=plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", sys.argv[1]])); print(d.get("MountPoint", ""))' "/dev/$DATA_SLICE")
if [ -z "$MNT" ] || [ ! -d "$MNT" ]; then
  echo "error: failed to determine mount point for /dev/$DATA_SLICE" >&2
  exit 1
fi

if [ -f "$MNT/e0/out/ffxiv-install/install.log" ]; then
  cp -f "$MNT/e0/out/ffxiv-install/install.log" "$LOG_DIR/install.log"
fi
if [ -f "$MNT/e0/out/ffxiv-install/DONE.txt" ]; then
  cp -f "$MNT/e0/out/ffxiv-install/DONE.txt" "$LOG_DIR/DONE.txt"
fi
if [ -f "$MNT/e0/out/auto.log" ]; then
  cp -f "$MNT/e0/out/auto.log" "$LOG_DIR/auto.log"
fi

if [ ! -f "$MNT/ffxiv/game/ffxiv_dx11.exe" ] || [ ! -f "$MNT/e0/PresentMon.exe" ]; then
  echo "error: expected guest files missing on $MNT" >&2
  exit 1
fi

echo "[install] verified guest files on $MNT:"
ls -lh "$MNT/ffxiv/game/ffxiv_dx11.exe" "$MNT/e0/PresentMon.exe"

diskutil unmountDisk "$ATTACHED_DEV" >/dev/null
hdiutil detach "$ATTACHED_DEV" >/dev/null
ATTACHED_DEV=""

echo "[install] cloning ready images..."
rm -f "$WIN/disk-ffxiv-ready.img" "$WIN/efi-vars-ffxiv-ready.fd"
cp -c "$WIN/disk.img" "$WIN/disk-ffxiv-ready.img"
cp -c "$WIN/efi-vars.fd" "$WIN/efi-vars-ffxiv-ready.fd"

echo "[install] complete: $WIN/disk-ffxiv-ready.img and $WIN/efi-vars-ffxiv-ready.fd"
