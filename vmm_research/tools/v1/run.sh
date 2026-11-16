#!/bin/bash
# Build, sign and boot the Alpine kernel on the V1 VMM.
set -euo pipefail
cd "$(dirname "$0")"
EXT=../../external/alpine-3.24.4-netboot
swift build
codesign -s - -f --entitlements v1.entitlements .build/debug/v1
exec .build/debug/v1 --kernel "$EXT/Image" --initrd "$EXT/initramfs-virt" \
    --append "console=ttyAMA0 earlycon=pl011,0x9000000 rdinit=/bin/sh" "$@"
