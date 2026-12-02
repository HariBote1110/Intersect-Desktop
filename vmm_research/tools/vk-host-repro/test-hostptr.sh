#!/bin/sh
# Checks that KosmicKrisp handles every vkhostptr memory layout: clear + copy + readback on
# host-pointer-imported image and buffer memory, as the Venus guest probe does.
# Usage: test-hostptr.sh <path/to/kosmickrisp_mesa_icd.json>
# Passes only if every mode exits 0 and prints the expected pixels (64 128 191 255). A crash in
# the ICD ends the process with SIGABRT (exit 134), which fails the mode.
set -u
ICD="${1:?usage: test-hostptr.sh <kosmickrisp_mesa_icd.json>}"
D="$(cd "$(dirname "$0")" && pwd)"
BIN="$D/vkhostptr"
fail=0
for mode in plain image both imagelinear; do
    out="$(VK_DRIVER_FILES="$ICD" "$BIN" "$mode" 2 2>&1)"
    code=$?
    if [ "$code" -ne 0 ]; then
        echo "FAIL $mode: exit $code"
        fail=1
    elif ! printf '%s\n' "$out" | grep -q '^pixel: 64 128 191 255$'; then
        echo "FAIL $mode: exit 0 but pixels differ"
        fail=1
    else
        echo "PASS $mode"
    fi
done
exit "$fail"
