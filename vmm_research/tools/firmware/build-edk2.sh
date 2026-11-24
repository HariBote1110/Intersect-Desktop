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
# Toolchain: Apple clang for compiling, rust-lld (ELF linker) and rust-objcopy
# from the Rust 1.95.0 toolchain for linking and objcopy, and the llvm-ar shim
# in shims/. Nothing is downloaded.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VMM="$(cd "$HERE/../.." && pwd)"
SRC="$VMM/external/edk2-stable202608"
WORK="$VMM/external/edk2-build/edk2"
SHIM="$VMM/external/edk2-build/shims"
OUT="$VMM/firmware"
BUILD_TARGET="${BUILD_TARGET:-RELEASE}"
RUST_BIN="${RUST_BIN:-$HOME/.rustup/toolchains/1.95.0-aarch64-apple-darwin/lib/rustlib/aarch64-apple-darwin/bin}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

for tool in clang make python3 "$RUST_BIN/rust-lld" "$RUST_BIN/rust-objcopy"; do
    if [ ! -x "$tool" ] && ! command -v "$tool" >/dev/null; then
        echo "build-edk2: required tool not found: $tool" >&2
        exit 1
    fi
done
# RamDiskDxe compiles its RamDisk.asl with iasl (ACPICA); without it the image
# cannot be built. Nothing here downloads it.
if ! command -v iasl >/dev/null; then
    echo "build-edk2: iasl (ACPICA) is not installed; RamDiskDxe needs it for RamDisk.asl" >&2
    exit 1
fi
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

# 3. Toolchain shims. CLANGDWARF_BIN must end with a slash.
rm -rf "$SHIM"
mkdir -p "$SHIM"
ln -s "$(command -v clang)" "$SHIM/clang"
cat > "$SHIM/ld.lld" <<EOF
#!/bin/sh
exec "$RUST_BIN/rust-lld" -flavor gnu "\$@"
EOF
cat > "$SHIM/llvm-objcopy" <<EOF
#!/bin/sh
exec "$RUST_BIN/rust-objcopy" "\$@"
EOF
cp "$HERE/shims/llvm-ar" "$SHIM/llvm-ar"
chmod +x "$SHIM/ld.lld" "$SHIM/llvm-objcopy" "$SHIM/llvm-ar"

export WORKSPACE="$WORK"
export PACKAGES_PATH="$WORK"
export EDK_TOOLS_PATH="$WORK/BaseTools"
export CONF_PATH="$WORK/Conf"
export CLANGDWARF_BIN="$SHIM/"
export PATH="$SHIM:$PATH"
export PYTHON_COMMAND=python3

# 4. BaseTools.
make -C "$WORK/BaseTools" -j "$JOBS"
cd "$WORK"
# shellcheck disable=SC1091
. ./edksetup.sh

# 5. The image. SECURE_BOOT_ENABLE and TPM2_ENABLE follow the Secant decision
#    (see notes/v3-uefi-boot.md).
build -a AARCH64 -t CLANGDWARF -b "$BUILD_TARGET" \
    -p ArmVirtPkg/ArmVirtQemu.dsc \
    -D SECURE_BOOT_ENABLE=TRUE -D TPM2_ENABLE=FALSE \
    -n "$JOBS"

FD="$WORK/Build/ArmVirtQemu-AARCH64/${BUILD_TARGET}_CLANGDWARF/FV/QEMU_EFI.fd"
[ -f "$FD" ] || { echo "build-edk2: image not produced: $FD" >&2; exit 1; }

# 6. Place the image and its build record.
mkdir -p "$OUT/licenses"
cp "$FD" "$OUT/SECANT_EFI.fd"
SUM="$(shasum -a 256 "$OUT/SECANT_EFI.fd" | cut -d' ' -f1)"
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
    echo "toolchain:"
    echo "  $(clang --version | head -1)"
    echo "  $("$RUST_BIN/rust-lld" -flavor gnu --version | head -2 | tr '\n' ' ')"
    echo "  $(python3 --version 2>&1)"
    echo "  $(make --version | head -1)"
    echo "  llvm-ar: shims/llvm-ar (GNU archive writer, see tools/firmware/shims)"
    echo "build: build -a AARCH64 -t CLANGDWARF -b $BUILD_TARGET -p ArmVirtPkg/ArmVirtQemu.dsc -D SECURE_BOOT_ENABLE=TRUE -D TPM2_ENABLE=FALSE"
    echo "image: firmware/SECANT_EFI.fd"
    echo "size: $(stat -f %z "$OUT/SECANT_EFI.fd") bytes"
    echo "sha256: $SUM"
} > "$OUT/BUILD-INFO.txt"

echo "build-edk2: wrote $OUT/SECANT_EFI.fd (sha256 $SUM)"
