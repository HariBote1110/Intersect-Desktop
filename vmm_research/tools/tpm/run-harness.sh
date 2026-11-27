#!/bin/bash
# Build the host harness against libsecanttpm.a and run it in a fresh directory.
#
# The TPM keeps its NV state in a file named NVChip in the current directory, so
# the run happens in external/tpm-build/run/, which is emptied first. A fresh NV
# file means the TPM is manufactured again on every run.
#
# Requires: build-openssl.sh and build-tpm.sh to have run.
# Output:   external/tpm-build/harness (binary), external/tpm-build/run/NVChip
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
OUT="$VMM/external/tpm-build"
OSSL_LIB="$VMM/external/openssl-3.5.7-build/src/install/lib/libcrypto.a"
LIB="$OUT/libsecanttpm.a"
RUN="$OUT/run"
BIN="$OUT/harness"

for f in "$LIB" "$OSSL_LIB" "$OUT/include"; do
    if [ ! -e "$f" ]; then
        echo "run-harness: $f missing; run build-openssl.sh and build-tpm.sh first" >&2
        exit 1
    fi
done

clang -std=gnu11 -O2 -Wall -Werror \
    -DHASH_LIB=Ossl -DSYM_LIB=Ossl -DMATH_LIB=TpmBigNum -DBN_MATH_LIB=Ossl \
    -I "$OUT/include" \
    -o "$BIN" "$HERE/harness.c" "$LIB" "$OSSL_LIB"

rm -rf "$RUN"
mkdir -p "$RUN"
cd "$RUN"
"$BIN"
ls -l "$RUN/NVChip"
