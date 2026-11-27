#!/bin/bash
# Build Vendor/SecantTPMCore.xcframework: the TPM 2.0 reference (v1.83r1), OpenSSL
# libcrypto (3.5.7) and Secant's glue (secant_tpm_glue.c) merged into one static library
# for macOS arm64, with the glue header and a module map.
#
# Outputs (committed):
#   Vendor/SecantTPMCore.xcframework/
#   Vendor/SecantTPMCore-BUILD-INFO.txt
#   Vendor/licenses/
# Scratch (git-ignored): vmm_research/external/secant-tpm-core-build/
#
# Requires: build-openssl.sh (run automatically if libcrypto is missing), clang, libtool,
# xcodebuild. Nothing is downloaded or installed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
REPO="$(cd "$VMM/.." && pwd)"
REF_ROOT="$VMM/external/ms-tpm-20-ref-v1.83r1"
REF="$REF_ROOT/TPMCmd"
OSSL_SRC="$VMM/external/edk2-stable202608/CryptoPkg/Library/OpensslLib/openssl"
OSSL_LIB="$VMM/external/openssl-3.5.7-build/src/install/lib/libcrypto.a"
OSSL_INC="$VMM/external/openssl-3.5.7-build/src/install/include"
WORK="$VMM/external/secant-tpm-core-build"
TPM_OUT="$WORK/tpm"
STAGE="$WORK/stage"
VENDOR="$REPO/Vendor"
XCF="$VENDOR/SecantTPMCore.xcframework"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
# Zero the archive member timestamps so the library bytes do not change from build to build.
export ZERO_AR_DATE=1

for tool in clang libtool xcodebuild shasum; do
    if ! command -v "$tool" >/dev/null; then
        echo "build-secant-tpm-core: $tool not found; stop (no installs are done here)" >&2
        exit 1
    fi
done

# 1. libcrypto
if [ ! -f "$OSSL_LIB" ]; then
    "$HERE/build-openssl.sh"
fi

# 2. TPM core + BigNum + Ossl + Platform, minus the two platform files we replace.
TPM_OUT="$TPM_OUT" TPM_SKIP_PLATFORM="NVMem Entropy" "$HERE/build-tpm.sh"

# 3. Our glue. Same defines and flags as build-tpm.sh.
INC=(
    -I "$TPM_OUT/overlay"
    -I "$REF/Platform/include" -I "$REF/Platform/include/prototypes"
    -I "$REF/tpm/include" -I "$REF/tpm/include/platform_interface"
    -I "$REF/tpm/include/platform_interface/prototypes"
    -I "$REF/tpm/include/private" -I "$REF/tpm/include/private/prototypes"
    -I "$REF/tpm/include/public" -I "$REF/tpm/cryptolibs"
    -I "$REF/tpm/cryptolibs/common/include" -I "$REF/tpm/cryptolibs/Ossl/include"
    -I "$REF/tpm/cryptolibs/TpmBigNum/include" -I "$REF/TpmConfiguration"
    -I "$OSSL_INC"
)
DEFS=(-DHASH_LIB=Ossl -DSYM_LIB=Ossl -DMATH_LIB=TpmBigNum -DBN_MATH_LIB=Ossl)
CFLAGS=(-std=gnu11 -O2 -g -Wall -Werror -Wformat-security -fstack-protector-all
        -fPIC -fno-common -Wno-error=deprecated-declarations)

rm -rf "$STAGE"
mkdir -p "$STAGE/headers"
clang "${CFLAGS[@]}" "${DEFS[@]}" "${INC[@]}" \
    -c "$HERE/secant_tpm_glue.c" -o "$STAGE/secant_tpm_glue.o"

# 4. One static library: TPM + glue + libcrypto.
libtool -static -o "$STAGE/libSecantTPMCore.a" \
    "$TPM_OUT/libsecanttpm.a" "$STAGE/secant_tpm_glue.o" "$OSSL_LIB"
ranlib "$STAGE/libSecantTPMCore.a"

# 5. Headers: our header and the module map only.
cp "$HERE/secant_tpm.h" "$STAGE/headers/secant_tpm.h"
cat > "$STAGE/headers/module.modulemap" <<'MAP'
module SecantTPMCore {
    header "secant_tpm.h"
    export *
}
MAP

# 6. xcframework.
rm -rf "$XCF"
mkdir -p "$VENDOR"
xcodebuild -create-xcframework \
    -library "$STAGE/libSecantTPMCore.a" \
    -headers "$STAGE/headers" \
    -output "$XCF" >/dev/null

# 7. Licences.
mkdir -p "$VENDOR/licenses"
cp "$REF_ROOT/LICENSE" "$VENDOR/licenses/ms-tpm-20-ref-LICENSE.txt"
cp "$OSSL_SRC/LICENSE.txt" "$VENDOR/licenses/openssl-LICENSE.txt"

# 8. Build info.
REF_COMMIT="$(git -C "$REF_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
REF_TAG="$(git -C "$REF_ROOT" describe --tags --exact-match 2>/dev/null || echo v1.83r1)"
OSSL_VERSION="$(. "$VMM/external/openssl-3.5.7-build/src/VERSION.dat" 2>/dev/null; echo "${MAJOR:-?}.${MINOR:-?}.${PATCH:-?}")"
PATCH_SUM="$(shasum -a 256 "$HERE/bnossl-openssl-3.5.patch" | cut -d' ' -f1)"
GLUE_SUM="$(shasum -a 256 "$HERE/secant_tpm_glue.c" | cut -d' ' -f1)"
HDR_SUM="$(shasum -a 256 "$HERE/secant_tpm.h" | cut -d' ' -f1)"
LIB_SUM="$(shasum -a 256 "$STAGE/libSecantTPMCore.a" | cut -d' ' -f1)"
LIB_SIZE="$(stat -f %z "$STAGE/libSecantTPMCore.a")"
cat > "$VENDOR/SecantTPMCore-BUILD-INFO.txt" <<INFO
SecantTPMCore build info
========================

TPM reference:   Microsoft ms-tpm-20-ref, tag $REF_TAG, commit $REF_COMMIT
                 (TCG TPM 2.0 Library 1.83, Platform 1.83 r1)
OpenSSL:         $OSSL_VERSION (the copy vendored by edk2 stable202608)
Toolchain:       $(clang --version | head -1)
                 $(xcodebuild -version | head -1)
                 macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), arch arm64

Patches (applied to a work copy, the reference tree is not written):
  tools/tpm/bnossl-openssl-3.5.patch  sha256 $PATCH_SUM
    raises the OpenSSL version guard in BnToOsslMath.h from 3.1 to 3.6 (struct layout checked).

Own sources (replace reference files, which are not compiled):
  Platform/src/NVMem.c    replaced by secant_tpm_glue.c (memory-only NV, no NVChip file)
  Platform/src/Entropy.c  replaced by secant_tpm_glue.c (arc4random_buf)
  tools/tpm/secant_tpm_glue.c  sha256 $GLUE_SUM
  tools/tpm/secant_tpm.h       sha256 $HDR_SUM

Defines:
  HASH_LIB=Ossl SYM_LIB=Ossl MATH_LIB=TpmBigNum BN_MATH_LIB=Ossl
  SIMULATION=YES (reference default), RUNTIME_SIZE_CHECKS=YES, ACT_SUPPORT=YES,
  NV_MEMORY_SIZE=16384, VTPM=YES
Flags: -std=gnu11 -O2 -g -Wall -Werror -Wformat-security -fstack-protector-all -fPIC -fno-common
       -Wno-error=deprecated-declarations

Library:         Vendor/SecantTPMCore.xcframework/macos-arm64/libSecantTPMCore.a
                 $LIB_SIZE bytes, sha256 $LIB_SUM
Headers:         secant_tpm.h, module.modulemap (module SecantTPMCore)
Licences:        Vendor/licenses/ms-tpm-20-ref-LICENSE.txt, Vendor/licenses/openssl-LICENSE.txt
INFO

echo "build-secant-tpm-core: $XCF"
du -sh "$XCF"
find "$XCF" -type f -exec ls -l {} \;
