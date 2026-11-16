#!/bin/bash
# Build, sign and boot the Alpine kernel on the V1 VMM.
set -euo pipefail
cd "$(dirname "$0")"
EXT=../../external/alpine-3.24.4-netboot
swift build
codesign -s - -f --entitlements vmm.entitlements .build/debug/vmm
exec .build/debug/vmm --kernel "$EXT/Image" --initrd "$EXT/initramfs-virt" \
    --append "console=ttyAMA0 earlycon=pl011,0x9000000 rdinit=/bin/sh" "$@"
