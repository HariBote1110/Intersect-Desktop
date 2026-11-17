#!/bin/bash
# Build the test-only UEFI chainloader (efi/chain.c) as an AArch64 PE/COFF image.
# Needs Apple clang and an LLD with the COFF ("link") flavour, e.g. rust-lld from a rustup toolchain.
set -euo pipefail
cd "$(dirname "$0")"
LLD="${LLD:-$(ls -d ~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/aarch64-apple-darwin/bin)/rust-lld}"
clang -target aarch64-pc-win32-coff -ffreestanding -fno-stack-protector -fshort-wchar -O2 -c chain.c -o chain.obj
"$LLD" -flavor link /entry:efi_main /subsystem:efi_application /machine:arm64 /nodefaultlib /out:chain.efi chain.obj
rm -f chain.obj
echo "built $(pwd)/chain.efi"
