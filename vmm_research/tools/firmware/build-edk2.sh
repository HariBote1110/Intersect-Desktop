#!/bin/bash
# Build the edk2 firmware for Secant (ArmVirtQemu, AArch64) on macOS and
# place it in vmm_research/firmware/SECANT_EFI.fd.
#
# Inputs:  vmm_research/external/edk2-stable202608 (read only; never modified)
#          tools/firmware/patches/*.patch (applied in order to a work copy)
# Outputs: vmm_research/firmware/SECANT_EFI.fd
#          vmm_research/firmware/BUILD-INFO.txt
#          vmm_research/firmware/licenses/ (licence texts of the modules)
#
# Toolchain: Apple clang (compiler), and Homebrew tools for the rest:
#   iasl         (acpica)  RamDiskDxe compiles RamDisk.asl with it
#   ld.lld       (lld)     ELF linker for CLANGDWARF
#   llvm-ar, llvm-objcopy, llvm-nm (llvm)  archiver, objcopy, bitcode symbols
# Nothing here downloads anything; a missing tool stops the build with the
# formula to install.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
SRC="$VMM/external/edk2-stable202608"
# Overrides (for side builds; the defaults are the Secant firmware paths):
#   EDK2_WORK  work copy of the edk2 tree (default $VMM/external/edk2-build/edk2)
#   FW_OUT     output directory           (default $VMM/firmware)
#   FW_NAME    image file name            (default SECANT_EFI.fd)
# The tool shims sit beside the work copy, so a side build writes nothing
# under external/edk2-build.
WORK="${EDK2_WORK:-$VMM/external/edk2-build/edk2}"
SHIM="$(dirname "$WORK")/shims"
OUT="${FW_OUT:-$VMM/firmware}"
FW_NAME="${FW_NAME:-SECANT_EFI.fd}"
BUILD_TARGET="${BUILD_TARGET:-RELEASE}"
LLVM_BIN="${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

need() {
    local path="$1" formula="$2"
    if [ ! -x "$path" ]; then
        echo "build-edk2: $path not found; install it with: brew install $formula" >&2
        exit 1
    fi
}
need /opt/homebrew/bin/iasl acpica
need /opt/homebrew/bin/ld.lld lld
need "$LLVM_BIN/llvm-ar" llvm
need "$LLVM_BIN/llvm-objcopy" llvm
need "$LLVM_BIN/llvm-nm" llvm
for tool in clang make python3; do
    command -v "$tool" >/dev/null || { echo "build-edk2: $tool not found" >&2; exit 1; }
done
[ -d "$SRC" ] || { echo "build-edk2: edk2 source not found: $SRC" >&2; exit 1; }

# 1. Work copy (APFS clone, so it costs almost no disk space).
rm -rf "$WORK"
mkdir -p "$(dirname "$WORK")"
cp -c -R "$SRC" "$WORK"

# 2. Patches.
shopt -s nullglob
for patch in "$HERE"/patches/*.patch; do
    echo "build-edk2: applying $(basename "$patch")"
    git -C "$WORK" apply --whitespace=nowarn "$patch"
done
shopt -u nullglob

# 2b. Boot logo. The Secant logo (tools/firmware/logo/Logo.bmp, made by
#     make-logo.py) replaces the TianoCore one. LogoDxe shows it, and Windows
#     shows it too through the ACPI BGRT table. If the file is missing, the
#     stock logo stays and the build record says so.
LOGO_SRC="$HERE/logo/Logo.bmp"
LOGO_RECORD="stock (not replaced)"
if [ -f "$LOGO_SRC" ]; then
    cp "$LOGO_SRC" "$WORK/MdeModulePkg/Logo/Logo.bmp"
    LOGO_RECORD="$(shasum -a 256 "$LOGO_SRC" | cut -d' ' -f1)"
    echo "build-edk2: boot logo replaced with $LOGO_SRC"
else
    echo "build-edk2: logo not found ($LOGO_SRC); keeping the stock MdeModulePkg/Logo/Logo.bmp" >&2
fi

# 3. Tool directory. CLANGDWARF_BIN must end with a slash.
rm -rf "$SHIM"
mkdir -p "$SHIM"
ln -s "$(command -v clang)" "$SHIM/clang"
ln -s "$LLVM_BIN/llvm-ar" "$SHIM/llvm-ar"
ln -s "$LLVM_BIN/llvm-objcopy" "$SHIM/llvm-objcopy"
ln -s /opt/homebrew/bin/ld.lld "$SHIM/ld.lld"

export WORKSPACE="$WORK"
export PACKAGES_PATH="$WORK"
export EDK_TOOLS_PATH="$WORK/BaseTools"
export CONF_PATH="$WORK/Conf"
export CLANGDWARF_BIN="$SHIM/"
export PATH="$SHIM:/opt/homebrew/bin:$PATH"
export PYTHON_COMMAND=python3

# 4. BaseTools.
make -C "$WORK/BaseTools" -j "$JOBS"
cd "$WORK"
# shellcheck disable=SC1091
. ./edksetup.sh

# 5. The image. SECURE_BOOT_ENABLE stays TRUE (see notes/v3-uefi-boot.md).
#    TPM2_ENABLE is TRUE: TPM 2.0 is enabled for the Secant CRB device
#    (see progress/secant-tpm.md). Without a TPM device node in the device
#    tree, the firmware still boots, so VMs without a TPM are unaffected.
build -a AARCH64 -t CLANGDWARF -b "$BUILD_TARGET" \
    -p ArmVirtPkg/ArmVirtQemu.dsc \
    -D SECURE_BOOT_ENABLE=TRUE -D TPM2_ENABLE=TRUE \
    -n "$JOBS"

FD="$WORK/Build/ArmVirtQemu-AARCH64/${BUILD_TARGET}_CLANGDWARF/FV/QEMU_EFI.fd"
[ -f "$FD" ] || { echo "build-edk2: image not produced: $FD" >&2; exit 1; }

# 6. Place the image, its licence texts and its build record.
mkdir -p "$OUT/licenses"
cp "$FD" "$OUT/$FW_NAME"
cp "$SRC/License.txt" "$OUT/licenses/edk2-License.txt"
cp "$SRC/CryptoPkg/Library/OpensslLib/openssl/LICENSE.txt" "$OUT/licenses/openssl-LICENSE.txt"
cp "$SRC/MdePkg/Library/BaseFdtLib/libfdt/BSD-2-Clause" "$OUT/licenses/libfdt-BSD-2-Clause.txt"
SUM="$(shasum -a 256 "$OUT/$FW_NAME" | cut -d' ' -f1)"
{
    echo "Secant firmware build record"
    echo "generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "edk2 tag: $(git -C "$SRC" describe --tags --exact-match 2>/dev/null || echo unknown)"
    echo "edk2 commit: $(git -C "$SRC" rev-parse HEAD)"
    echo "submodules:"
    git -C "$SRC" submodule status | sed 's/^/  /'
    echo "patches:"
    for patch in "$HERE"/patches/*.patch; do
        [ -f "$patch" ] && echo "  $(basename "$patch") $(shasum -a 256 "$patch" | cut -d' ' -f1)"
    done
    echo "logo: Logo.bmp $LOGO_RECORD"
    echo "toolchain:"
    echo "  $(clang --version | head -1)"
    echo "  $(/opt/homebrew/bin/ld.lld --version | head -1)"
    echo "  $(iasl -v 2>&1 | head -2 | tail -1)"
    echo "  $("$LLVM_BIN/llvm-ar" --version | head -2 | tail -1)"
    echo "  $(python3 --version 2>&1)"
    echo "  $(make --version | head -1)"
    echo "build: build -a AARCH64 -t CLANGDWARF -b $BUILD_TARGET -p ArmVirtPkg/ArmVirtQemu.dsc -D SECURE_BOOT_ENABLE=TRUE -D TPM2_ENABLE=TRUE"
    echo "defines: SECURE_BOOT_ENABLE=TRUE TPM2_ENABLE=TRUE"
    echo "image: firmware/$FW_NAME"
    echo "size: $(stat -f %z "$OUT/$FW_NAME") bytes"
    echo "sha256: $SUM"
} > "$OUT/BUILD-INFO.txt"

echo "build-edk2: wrote $OUT/$FW_NAME (sha256 $SUM)"
