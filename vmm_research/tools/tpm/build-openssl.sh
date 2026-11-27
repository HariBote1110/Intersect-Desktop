#!/bin/bash
# Build libcrypto (OpenSSL 3.5.7, as vendored by edk2) out of tree for macOS arm64.
#
# Inputs:  vmm_research/external/edk2-stable202608/CryptoPkg/Library/OpensslLib/openssl (read only)
# Outputs: vmm_research/external/openssl-3.5.7-build/src/install  (include/, lib/libcrypto.a)
#
# Nothing is downloaded or installed. The copy is made with `cp -c` (APFS clone),
# so the read-only source tree is never written to.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
SRC="$VMM/external/edk2-stable202608/CryptoPkg/Library/OpensslLib/openssl"
BUILD="$VMM/external/openssl-3.5.7-build"
WORK="$BUILD/src"
PREFIX="$WORK/install"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

for tool in perl make clang; do
    if ! command -v "$tool" >/dev/null; then
        echo "build-openssl: $tool not found; stop (no installs are done here)" >&2
        exit 1
    fi
done
if [ ! -f "$SRC/VERSION.dat" ]; then
    echo "build-openssl: source tree not found at $SRC" >&2
    exit 1
fi

if [ ! -d "$WORK" ]; then
    mkdir -p "$BUILD"
    cp -c -R "$SRC" "$WORK"
fi

cd "$WORK"
if [ ! -f "$PREFIX/lib/libcrypto.a" ]; then
    ./Configure darwin64-arm64-cc no-shared no-tests no-apps --prefix="$PREFIX"
    make -j"$JOBS"
    make install_sw
fi

echo "build-openssl: installed to $PREFIX"
ls -l "$PREFIX/lib/libcrypto.a"
