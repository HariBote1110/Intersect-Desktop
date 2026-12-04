#!/bin/bash
# Run one reproducible FFXIV: Dawntrail benchmark pass inside win-e0 using a clean
# APFS clone of disk-ffxiv-ready.img and collect guest + host telemetry.
#
# Usage:
#   run-one.sh <tag> <secant-bin> [--window|--headless] [--cpus 4]
#              [--width 1280] [--height 720] [--preset standard|high]
#              [--profile] [--gpu-deps <dir>] [--env KEY=VALUE]...
set -euo pipefail

usage() {
  echo "Usage: $0 <tag> <secant-bin> [--window|--headless] [--cpus 4] [--width 1280] [--height 720] [--preset standard|high] [--profile] [--gpu-deps <dir>] [--env KEY=VALUE]..." >&2
  exit 2
}

if [ $# -lt 2 ]; then
  usage
fi

TAG="$1"
BIN="$2"
shift 2

MODE="window"
CPUS=4
WIDTH=1280
HEIGHT=720
PRESET="standard"
PROFILE=0
GPU_DEPS_OVERRIDE=""
EXTRA_ENVS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --window)
      MODE="window"
      shift
      ;;
    --headless)
      MODE="headless"
      shift
      ;;
    --cpus)
      [ $# -ge 2 ] || usage
      CPUS="$2"
      shift 2
      ;;
    --width)
      [ $# -ge 2 ] || usage
      WIDTH="$2"
      shift 2
      ;;
    --height)
      [ $# -ge 2 ] || usage
      HEIGHT="$2"
      shift 2
      ;;
    --preset)
      [ $# -ge 2 ] || usage
      PRESET="$2"
      shift 2
      ;;
    --profile)
      PROFILE=1
      shift
      ;;
    --gpu-deps)
      [ $# -ge 2 ] || usage
      GPU_DEPS_OVERRIDE="$2"
      shift 2
      ;;
    --env)
      [ $# -ge 2 ] || usage
      case "$2" in
        *=*) ;;
        *)
          echo "error: --env argument must be KEY=VALUE (got '$2')" >&2
          exit 2
          ;;
      esac
      EXTRA_ENVS+=("$2")
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage
      ;;
  esac
done

case "$PRESET" in
  standard|high) ;;
  *)
    echo "error: --preset must be 'standard' or 'high' (got '$PRESET')" >&2
    exit 2
    ;;
esac

REPO="/Users/yuki/GitHub/Intersect-Desktop"
EXT="$REPO/vmm_research/external"
WIN="$EXT/images/win-e0"
BENCH="$EXT/ffxiv-bench"
FW="$REPO/vmm_research/firmware/SECANT_EFI.fd"
GPU_DEPS="${GPU_DEPS_OVERRIDE:-$REPO/build/Intersect Desktop.app/Contents/Resources/gpu-deps}"
WATCH="$REPO/vmm_research/tools/ffxiv-bench/watch_host.py"
BUILD_SHIM="$REPO/vmm_research/tools/ffxiv-bench/build-shim.sh"
SHIM_DLL="$BENCH/tools/d3d11.dll"

RES="$BENCH/results/$TAG"
VMMLOG="$RES/vmm.log"
FIFO="$WIN/ctl-$TAG.fifo"
ISO="$BENCH/run-$TAG.iso"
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

for path in "$BIN" "$FW" "$WIN/disk-ffxiv-ready.img" "$WIN/efi-vars-ffxiv-ready.fd" "$GPU_DEPS" "$WATCH" "$BUILD_SHIM"; do
  if [ ! -e "$path" ]; then
    echo "error: required path not found: $path" >&2
    exit 1
  fi
done
if [ ! -x "$BIN" ]; then
  echo "error: secant binary is not executable: $BIN" >&2
  exit 1
fi

if [ ! -f "$SHIM_DLL" ]; then
  echo "[run:$TAG] building d3d11 BGRA8 UAV shim..."
  "$BUILD_SHIM"
fi

mkdir -p "$RES/guest-out"
STAGE=$(mktemp -d "$BENCH/.stage-$TAG.XXXXXX")
mkdir -p "$STAGE/e0auto"
cp "$SHIM_DLL" "$STAGE/d3d11.dll"

python3 - "$STAGE/e0auto/loop.cmd" "$WIDTH" "$HEIGHT" "$PRESET" <<'PY'
import pathlib
import sys

out_path, width, height, preset = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

common_args = [
    "SYS.Language=1",
    "SYS.Fps=0",
    "SYS.ScreenMode=0",
    f"SYS.ScreenWidth={width}",
    f"SYS.ScreenHeight={height}",
    f"SYS.FullScreenWidth={width}",
    f"SYS.FullScreenHeight={height}",
    "SYS.DynamicRezoType=0",
    "SYS.DynamicRezoThreshold=0",
    "SYS.GraphicsRezoScale=100",
    "SYS.GraphicsRezoUpscaleType=0",
]

presets = {
    "standard": [
        "SYS.LodType_DX11=1",
        "SYS.GrassEnableDynamicInterference=0",
        "SYS.ReflectionType_DX11=0",
        "SYS.AntiAliasing_DX11=1",
        "SYS.TranslucentQuality_DX11=0",
        "SYS.GrassQuality_DX11=1",
        "SYS.ShadowLOD_DX11=1",
        "SYS.ShadowBgLOD=1",
        "SYS.ShadowVisibilityTypeSelf_DX11=1",
        "SYS.ShadowVisibilityTypeOther_DX11=0",
        "SYS.ShadowTextureSizeType_DX11=1",
        "SYS.ShadowCascadeCountType_DX11=1",
        "SYS.ShadowSoftShadowType_DX11=0",
        "SYS.ShadowLightValidType=0",
        "SYS.PhysicsTypeSelf_DX11=2",
        "SYS.PhysicsTypeOther_DX11=1",
        "SYS.TextureRezoType=0",
        "SYS.TextureFilterQuality_DX11=1",
        "SYS.TextureAnisotropicQuality_DX11=2",
        "SYS.Vignetting_DX11=0",
        "SYS.RadialBlur_DX11=1",
        "SYS.SSAO_DX11=3",
        "SYS.Glare_DX11=2",
        "SYS.DepthOfField_DX11=1",
        "SYS.ParallaxOcclusion_DX11=0",
        "SYS.Tessellation_DX11=0",
        "SYS.GlareRepresentation_DX11=0",
        "SYS.DistortionWater_DX11=2",
    ],
    # HighDesktop values extracted from ffxiv-dawntrail-bench.exe PresetSettings_List[1].
    "high": [
        "SYS.LodType_DX11=0",
        "SYS.GrassEnableDynamicInterference=1",
        "SYS.ReflectionType_DX11=3",
        "SYS.AntiAliasing_DX11=3",
        "SYS.TranslucentQuality_DX11=1",
        "SYS.GrassQuality_DX11=3",
        "SYS.ShadowLOD_DX11=1",
        "SYS.ShadowBgLOD=0",
        "SYS.ShadowVisibilityTypeSelf_DX11=1",
        "SYS.ShadowVisibilityTypeOther_DX11=1",
        "SYS.ShadowTextureSizeType_DX11=2",
        "SYS.ShadowCascadeCountType_DX11=2",
        "SYS.ShadowSoftShadowType_DX11=1",
        "SYS.ShadowLightValidType=1",
        "SYS.PhysicsTypeSelf_DX11=2",
        "SYS.PhysicsTypeOther_DX11=2",
        "SYS.TextureRezoType=1",
        "SYS.TextureFilterQuality_DX11=2",
        "SYS.TextureAnisotropicQuality_DX11=1",
        "SYS.Vignetting_DX11=1",
        "SYS.RadialBlur_DX11=1",
        "SYS.SSAO_DX11=5",
        "SYS.Glare_DX11=2",
        "SYS.DepthOfField_DX11=1",
        "SYS.ParallaxOcclusion_DX11=1",
        "SYS.Tessellation_DX11=1",
        "SYS.GlareRepresentation_DX11=1",
        "SYS.DistortionWater_DX11=2",
    ],
}

cli_args = " ".join(common_args + presets[preset])

lines = [
    "@echo off",
    "setlocal EnableExtensions",
    'set "OUT_BASE=%~2"',
    'set "OUT_DIR=%OUT_BASE%ffxiv\\"',
    'mkdir "%OUT_DIR%" 2>nul',
    'del /Q "%OUT_DIR%*" 2>nul',
    'del /Q C:\\ffxiv\\data\\*.dat 2>nul',
    'del /Q C:\\ffxiv\\ffxivbenchmarklauncher.ini 2>nul',
    "",
    "(",
    "echo [EVN]",
    "echo LAUNGUAGE=1",
    "echo SPEC_DX11=8",
    f"echo SCREENWIDTH_DX11={width}",
    f"echo SCREENHEIGHT_DX11={height}",
    ") > C:\\ffxiv\\ffxivbenchmarklauncher.ini",
    "",
    'set "LOG=%OUT_DIR%loop.log"',
    'echo %DATE% %TIME% ffxiv start > "%LOG%"',
    'start "" /b C:\\e0\\PresentMon.exe --process_name ffxiv_dx11.exe --output_file "%OUT_DIR%presentmon.csv" --terminate_on_proc_exit --stop_existing_session --no_console_stats > "%OUT_DIR%presentmon.log" 2>&1',
    "timeout /t 2 /nobreak >nul",
    "",
    "cd /d C:\\ffxiv",
    'copy /Y "%~d1\\d3d11.dll" C:\\ffxiv\\game\\d3d11.dll >> "%LOG%" 2>&1',
    'echo %DATE% %TIME% exec ffxiv_dx11.exe >> "%LOG%"',
    f".\\game\\ffxiv_dx11.exe {cli_args}",
    'set "FF_RC=%ERRORLEVEL%"',
    'echo %DATE% %TIME% exec done exit=%FF_RC% >> "%LOG%"',
    "",
    "timeout /t 5 /nobreak >nul",
    "taskkill /IM PresentMon.exe /F >nul 2>&1",
    "",
    'copy /Y C:\\ffxiv\\ffxivbenchmarklauncher.ini "%OUT_DIR%" >> "%LOG%" 2>&1',
    'mkdir "%OUT_DIR%data" 2>nul',
    'copy /Y C:\\ffxiv\\data\\* "%OUT_DIR%data\\" >> "%LOG%" 2>&1',
    'wevtutil qe System /c:20 /rd:true /f:text /q:"*[System[(Level=1 or Level=2 or Level=3)]]" > "%OUT_DIR%events-system.txt" 2>&1',
    'wevtutil qe Application /c:20 /rd:true /f:text /q:"*[System[(Level=1 or Level=2 or Level=3)]]" > "%OUT_DIR%events-app.txt" 2>&1',
    'echo OK > "%OUT_DIR%DONE.txt"',
    "shutdown /s /t 15",
    "exit /b 0",
    "",
]
pathlib.Path(out_path).write_bytes("\r\n".join(lines).encode("ascii"))
PY

echo "[run:$TAG] building run ISO..."
rm -f "$ISO"
hdiutil makehybrid -udf -default-volume-name FFXIVRUN -o "$ISO" "$STAGE" >/dev/null
rm -rf "$STAGE"
STAGE=""

echo "[run:$TAG] cloning disk-ffxiv-ready.img -> disk.img..."
rm -f "$WIN/disk.img" "$WIN/efi-vars.fd" "$FIFO"
cp -c "$WIN/disk-ffxiv-ready.img" "$WIN/disk.img"
cp -c "$WIN/efi-vars-ffxiv-ready.fd" "$WIN/efi-vars.fd"

SECANT_ENVS=("SECANT_VIRTIO_TRACE=0")
if [ "$PROFILE" -eq 1 ]; then
  SECANT_ENVS+=("SECANT_DXMT_STATS=1" "NPT_DEBUG=profile")
fi
if [ "${#EXTRA_ENVS[@]}" -gt 0 ]; then
  SECANT_ENVS+=("${EXTRA_ENVS[@]}")
fi

{
  echo "tag=$TAG"
  echo "binary=$BIN"
  shasum "$BIN"
  echo "mode=$MODE"
  echo "cpus=$CPUS"
  echo "width=$WIDTH"
  echo "height=$HEIGHT"
  echo "preset=$PRESET"
  echo "profile=$PROFILE"
  echo "gpu_deps=$GPU_DEPS"
  if [ "${#EXTRA_ENVS[@]}" -gt 0 ]; then
    for env_entry in "${EXTRA_ENVS[@]}"; do
      echo "env=$env_entry"
    done
  fi
  echo "start=$(date +%FT%T)"
} > "$RES/meta.txt"

SECANT_ARGS=(
  --firmware "$FW"
  --vars "$WIN/efi-vars.fd"
  --nvme "$WIN/disk.img"
  --cpus "$CPUS"
  --memory-mib 8192
  --usb-input
  --usb-net
  --usb-cdrom "$ISO"
  --virtio-gpu 1920x1080
  --virtio-gpu-3d
  --gpu-boot-framebuffer
  --display-size 1920x1080
  --control-fifo "$FIFO"
  --gpu-deps "$GPU_DEPS"
)

if [ "$MODE" = "window" ]; then
  SECANT_ARGS+=(--window --no-auto-resize)
fi

echo "[run:$TAG] booting $BIN ($MODE, cpus=$CPUS, ${WIDTH}x${HEIGHT}, preset=$PRESET, profile=$PROFILE)..."
env "${SECANT_ENVS[@]}" caffeinate -dimsu "$BIN" "${SECANT_ARGS[@]}" > "$VMMLOG" 2>&1 &
CAF=$!

sleep 3
if ! kill -0 "$CAF" 2>/dev/null; then
  echo "error: secant failed to start; check $VMMLOG" >&2
  exit 1
fi
echo "secant_pid=$CAF" >> "$RES/meta.txt"

WATCH_ARGS=(--timeout-min 25)
if [ "$PROFILE" -eq 1 ]; then
  WATCH_ARGS+=(--profile)
fi
python3 "$WATCH" "$CAF" "$VMMLOG" "$RES" "$FIFO" "${WATCH_ARGS[@]}" > "$RES/watch-stdout.log" 2>&1 &
WPID=$!

set +e
wait "$CAF"
SECANT_RC=$?
set -e
wait "$WPID" 2>/dev/null || true

{
  echo "secant_exit=$SECANT_RC"
  echo "end=$(date +%FT%T)"
} >> "$RES/meta.txt"
echo "[run:$TAG] secant exited with status $SECANT_RC"

echo "[run:$TAG] mounting disk.img read-only to extract guest results..."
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

if [ -d "$MNT/e0/out/ffxiv" ]; then
  cp -R "$MNT/e0/out/ffxiv" "$RES/guest-out/"
else
  echo "warning: $MNT/e0/out/ffxiv not found" >&2
fi
if [ -f "$MNT/e0/out/auto.log" ]; then
  cp -f "$MNT/e0/out/auto.log" "$RES/guest-out/auto.log"
fi

diskutil unmountDisk "$ATTACHED_DEV" >/dev/null
hdiutil detach "$ATTACHED_DEV" >/dev/null
ATTACHED_DEV=""

echo "[run:$TAG] results saved to $RES"
