#!/bin/sh
# Builds probe.c against the prefix produced by scripts/build-gpu-deps.sh.
# Output: vmm_research/external/gpu-deps/probe/virgl-probe (gitignored).
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
PREFIX="$ROOT/vmm_research/external/gpu-deps/prefix"
OUT_DIR="$ROOT/vmm_research/external/gpu-deps/probe"

[ -f "$PREFIX/lib/libvirglrenderer.dylib" ] || {
    echo "missing $PREFIX/lib/libvirglrenderer.dylib; run scripts/build-gpu-deps.sh first" >&2
    exit 1
}

mkdir -p "$OUT_DIR"
CC="$(xcrun --sdk macosx --find clang)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

"$CC" -std=c11 -Wall -Wextra -O1 \
    -arch arm64 -isysroot "$SDKROOT" -mmacosx-version-min=12.0 \
    -DGPU_PREFIX="\"$PREFIX\"" \
    -I"$PREFIX/include" -I"$PREFIX/include/virgl" \
    "$HERE/probe.c" -o "$OUT_DIR/virgl-probe" \
    -L"$PREFIX/lib" -lvirglrenderer -lEGL \
    -Wl,-rpath,"$PREFIX/lib"

echo "built $OUT_DIR/virgl-probe"
