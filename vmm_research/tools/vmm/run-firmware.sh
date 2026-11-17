#!/bin/bash
# Build, sign and boot the edk2 firmware (ArmVirtQemu) on the V3 VMM.
# The first argument is the UEFI variable store; it is created on first use.
set -euo pipefail
cd "$(dirname "$0")"
if [ $# -lt 1 ]; then
    echo "usage: $0 <vars.fd> [extra vmm arguments]" >&2
    exit 2
fi
EXT=../../external/aavmf-0.0.202605
VARS="$1"
shift
swift build
codesign -s - -f --entitlements vmm.entitlements .build/debug/vmm
exec .build/debug/vmm --firmware "$EXT/usr/share/AAVMF/QEMU_EFI.fd" --vars "$VARS" "$@"
