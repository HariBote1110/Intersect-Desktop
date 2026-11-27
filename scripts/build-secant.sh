#!/bin/bash
# Build the secant VMM (release), sign it with the hypervisor entitlement and print its path.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product secant
codesign -s - -f --entitlements Packaging/secant.entitlements .build/release/secant
echo "$PWD/.build/release/secant"
