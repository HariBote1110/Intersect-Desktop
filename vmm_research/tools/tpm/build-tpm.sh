#!/bin/bash
# Build the Microsoft TPM 2.0 reference implementation (v1.83r1) as a static
# library for macOS arm64: vmm_research/external/tpm-build/libsecanttpm.a.
#
# Inputs (read only; nothing under the reference tree is written):
#   vmm_research/external/ms-tpm-20-ref-v1.83r1/TPMCmd
#   vmm_research/external/openssl-3.5.7-build/src/install   (run build-openssl.sh first)
# Outputs:
#   vmm_research/external/tpm-build/libsecanttpm.a
#   vmm_research/external/tpm-build/include/   (headers a consumer needs, mirrored layout)
#   vmm_research/external/tpm-build/obj/       (object files)
#
# Source list: the reference CMake lists (tpm/src/CMakeLists.txt, the
# full_generate_tpm_sources function), TpmBigNum and Ossl from their CMake
# files, and every Platform/src/*.c (Platform/CMakeLists.txt).
# Defines: the same as tpm/cmake/tpm_support.cmake (HASH_LIB, SYM_LIB, MATH_LIB,
# BN_MATH_LIB). Flags follow the autotools configure.ac (-std=gnu11, -Wall,
# -Werror, -Wformat-security, -fstack-protector-all, -fPIC, -fno-common).
# SIMULATION stays YES (the reference default, TpmBuildSwitches.h); it makes NV a
# file named NVChip in the current directory.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
REF="$VMM/external/ms-tpm-20-ref-v1.83r1/TPMCmd"
OSSL="$VMM/external/openssl-3.5.7-build/src/install"
OUT="${TPM_OUT:-$VMM/external/tpm-build}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

for tool in clang ar ranlib; do
    if ! command -v "$tool" >/dev/null; then
        echo "build-tpm: $tool not found; stop (no installs are done here)" >&2
        exit 1
    fi
done
if [ ! -f "$OSSL/lib/libcrypto.a" ] || [ ! -d "$OSSL/include/openssl" ]; then
    echo "build-tpm: OpenSSL not built; run tools/tpm/build-openssl.sh first" >&2
    exit 1
fi

# --- source list -----------------------------------------------------------
CORE_LIST=$(sed -n '/function(full_generate_tpm_sources)/,/endfunction()/p' \
    "$REF/tpm/src/CMakeLists.txt" | grep -o '"[^"]*\.c"' | tr -d '"')
CORE_COUNT=$(printf '%s\n' "$CORE_LIST" | grep -c . || true)
if [ "$CORE_COUNT" -lt 100 ]; then
    echo "build-tpm: expected about 150 core sources, found $CORE_COUNT" >&2
    exit 1
fi

SOURCES=()
while IFS= read -r f; do SOURCES+=("tpm/src/$f"); done <<< "$CORE_LIST"
for f in BnConvert BnEccConstants BnMath BnMemory BnUtil TpmBigNumThunks; do
    SOURCES+=("tpm/cryptolibs/TpmBigNum/$f.c")
done
for f in BnToOsslMath TpmToOsslSupport; do
    SOURCES+=("tpm/cryptolibs/Ossl/$f.c")
done
while IFS= read -r f; do SOURCES+=("${f#"$REF/"}"); done < <(ls "$REF"/Platform/src/*.c)

# TPM_SKIP_PLATFORM: space-separated Platform/src basenames replaced by our own code
# (build-secant-tpm-core.sh skips NVMem and Entropy and links secant_tpm_glue.c instead).
FILTERED=()
for s in "${SOURCES[@]}"; do
    skip=0
    for x in ${TPM_SKIP_PLATFORM:-}; do
        if [ "$s" = "Platform/src/$x.c" ]; then skip=1; fi
    done
    if [ "$skip" -eq 0 ]; then FILTERED+=("$s"); fi
done
SOURCES=("${FILTERED[@]}")

# --- overlay: one header patched for OpenSSL 3.5 ---------------------------
# BnToOsslMath.h refuses OpenSSL >= 3.1 (its bignum_st copy is only checked up to
# 3.0). The struct layout is the same in 3.5.7 (edk2 copy, crypto/bn/bn_local.h),
# so the guard is raised to 3.6 by tools/tpm/bnossl-openssl-3.5.patch. The patched
# copy goes first on the include path; the reference tree is not written.
PATCH="$HERE/bnossl-openssl-3.5.patch"
rm -rf "$OUT/overlay"
mkdir -p "$OUT/overlay/Ossl"
patch -s -o "$OUT/overlay/Ossl/BnToOsslMath.h" \
    "$REF/tpm/cryptolibs/Ossl/include/Ossl/BnToOsslMath.h" < "$PATCH"

# --- include paths and flags -----------------------------------------------
INC=(
    -I "$OUT/overlay"
    -I "$REF/Platform/include" -I "$REF/Platform/include/prototypes"
    -I "$REF/tpm/include" -I "$REF/tpm/include/platform_interface"
    -I "$REF/tpm/include/platform_interface/prototypes"
    -I "$REF/tpm/include/private" -I "$REF/tpm/include/private/prototypes"
    -I "$REF/tpm/include/public" -I "$REF/tpm/cryptolibs"
    -I "$REF/tpm/cryptolibs/common/include" -I "$REF/tpm/cryptolibs/Ossl/include"
    -I "$REF/tpm/cryptolibs/TpmBigNum/include" -I "$REF/TpmConfiguration"
    -I "$OSSL/include"
)
DEFS=(-DHASH_LIB=Ossl -DSYM_LIB=Ossl -DMATH_LIB=TpmBigNum -DBN_MATH_LIB=Ossl)
CFLAGS=(-std=gnu11 -O2 -g -Wall -Werror -Wformat-security -fstack-protector-all
        -fPIC -fno-common -Wno-error=deprecated-declarations)

# --- compile ----------------------------------------------------------------
rm -rf "$OUT/obj" "$OUT/libsecanttpm.a"
mkdir -p "$OUT/obj"
count=0
for src in "${SOURCES[@]}"; do
    obj="$OUT/obj/${src%.c}.o"
    mkdir -p "$(dirname "$obj")"
    if ! clang "${CFLAGS[@]}" "${DEFS[@]}" "${INC[@]}" -c "$REF/$src" -o "$obj"; then
        echo "build-tpm: compile failed: $src" >&2
        exit 1
    fi
    count=$((count + 1))
done
echo "build-tpm: compiled $count sources"

# --- archive ----------------------------------------------------------------
find "$OUT/obj" -name '*.o' -print0 | xargs -0 ar rcs "$OUT/libsecanttpm.a"
ranlib "$OUT/libsecanttpm.a"

# --- consumer include tree ----------------------------------------------------
# Mirrors what the -I paths above resolve, so a consumer can use `-I include`:
#   <TpmConfiguration/...>  <public/...>  <platform_interface/...>  <Platform/...>
rm -rf "$OUT/include"
mkdir -p "$OUT/include/TpmConfiguration" "$OUT/include/Platform"
cp "$REF"/TpmConfiguration/TpmConfiguration/*.h "$OUT/include/TpmConfiguration/"
cp -R "$REF/tpm/include/public" "$OUT/include/public"
cp -R "$REF/tpm/include/platform_interface" "$OUT/include/platform_interface"
cp -R "$REF/Platform/include/." "$OUT/include/Platform/"

echo "build-tpm: library $OUT/libsecanttpm.a"
ls -l "$OUT/libsecanttpm.a"
