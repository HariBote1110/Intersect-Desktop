#!/bin/bash
# Build the intersect CLI (release), sign it with the hypervisor entitlement and print its path.
# Extra arguments go to `swift build`, e.g. --scratch-path <dir>.
# The firmware is not copied: point INTERSECT_SECANT_FIRMWARE at SECANT_EFI.fd for now.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product intersect "$@"
BIN_DIR="$(swift build -c release --product intersect --show-bin-path "$@")"
BINARY="$BIN_DIR/intersect"
codesign -s - -f --entitlements Packaging/secant.entitlements "$BINARY"
echo "$BINARY"
