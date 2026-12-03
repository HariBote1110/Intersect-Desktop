#!/bin/bash
# Build the zero-overhead BGRA8 UAV workaround d3d11.dll shim for FFXIV benchmarks.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
CC="/opt/homebrew/bin/x86_64-w64-mingw32-gcc"
SRC="$SCRIPT_DIR/d3d11_bgra_uav_shim.c"
DEF="$SCRIPT_DIR/d3d11.def"
OUT_DIR="$REPO_ROOT/vmm_research/external/ffxiv-bench/tools"
OUT_DLL="$OUT_DIR/d3d11.dll"

if [ ! -x "$CC" ]; then
  echo "error: mingw-w64 compiler not found: $CC" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
"$CC" -std=gnu11 -O2 -Wall -shared -static-libgcc \
  "$SRC" "$DEF" -o "$OUT_DLL"

echo "[build-shim] built $OUT_DLL"
