#!/bin/bash
# Build the secant VMM (release), sign it with the hypervisor entitlement and print its path.
# The restart check is built and signed alongside it (S7).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product secant
swift build -c release --product secant-restart-check
codesign -s - -f --entitlements Packaging/secant.entitlements .build/release/secant
codesign -s - -f --entitlements Packaging/secant.entitlements .build/release/secant-restart-check
echo "$PWD/.build/release/secant"
