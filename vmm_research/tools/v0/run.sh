#!/bin/sh
set -euo pipefail

# Build, ad-hoc sign with the hypervisor entitlement, then run.
# Everything happens inside this package's directory.

cd "$(dirname "$0")"

swift build
codesign -s - -f --entitlements v0.entitlements .build/debug/v0
exec .build/debug/v0
