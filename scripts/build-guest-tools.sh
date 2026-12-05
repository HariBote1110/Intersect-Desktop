#!/bin/bash
set -euo pipefail

# Build Packaging/GuestTools: the Windows guest tools that Intersect installs at first logon.
#
# Inputs (already on disk, nothing is downloaded):
#   - vmm_research/external/virtio-win/virtio-win-0.1.302.iso: the w11/ARM64 drivers
#     (viogpudo, vioserial, viofs) and virtiofs.exe, plus the virtio-win licence (BSD-3);
#   - vmm_research/external/winfsp/winfsp-2.2.26323.msi: the WinFsp installer, and its
#     licence (License.txt inside the MSI, read with 7z);
#   - vmm_research/tools/guest/secant-clipboard.ps1: the clipboard agent.
#
# Output: Packaging/GuestTools/ (replaced on every run), with install.cmd, display/, cursors/ and MANIFEST.txt.
#   - scripts/guest-tools/: install.cmd and display/ (hand-written, copied as they are).
# Requires bsdtar (macOS), 7z (p7zip, e.g. `brew install p7zip`), shasum and python3.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "${script_dir}/.." && pwd)"

virtio_version="0.1.302"
winfsp_version="2.2.26323"
virtio_iso="${root_dir}/vmm_research/external/virtio-win/virtio-win-${virtio_version}.iso"
winfsp_msi="${root_dir}/vmm_research/external/winfsp/winfsp-${winfsp_version}.msi"
clipboard_script="${root_dir}/vmm_research/tools/guest/secant-clipboard.ps1"
out_dir="${root_dir}/Packaging/GuestTools"

for tool in bsdtar 7z shasum; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "error: ${tool} is required" >&2
        exit 1
    fi
done
for input in "${virtio_iso}" "${winfsp_msi}" "${clipboard_script}"; do
    if [ ! -f "${input}" ]; then
        echo "error: missing input ${input}" >&2
        exit 1
    fi
done

work_dir="$(mktemp -d)"
trap 'chmod -R u+w "${work_dir}" 2>/dev/null || true; rm -rf "${work_dir}"' EXIT
stage_dir="${work_dir}/GuestTools"

# Drivers: the ARM64 files for Windows 11, read from the ISO. The .pdb files are skipped.
iso_driver_files=(
    "viogpudo/w11/ARM64/viogpudo.inf"
    "viogpudo/w11/ARM64/viogpudo.sys"
    "viogpudo/w11/ARM64/viogpudo.cat"
    "viogpudo/w11/ARM64/vgpusrv.exe"
    "viogpudo/w11/ARM64/viogpuap.exe"
    "viogpudo/w11/ARM64/viogpures.exe"
    "vioserial/w11/ARM64/vioser.inf"
    "vioserial/w11/ARM64/vioser.sys"
    "vioserial/w11/ARM64/vioser.cat"
    "viofs/w11/ARM64/viofs.inf"
    "viofs/w11/ARM64/viofs.sys"
    "viofs/w11/ARM64/viofs.cat"
    "viofs/w11/ARM64/virtiofs.exe"
)

mkdir -p "${stage_dir}/drivers/viogpudo" "${stage_dir}/drivers/vioser" "${stage_dir}/drivers/viofs" \
    "${stage_dir}/clipboard" "${stage_dir}/winfsp" "${stage_dir}/licenses" \
    "${stage_dir}/display" "${stage_dir}/network" "${stage_dir}/cursors"

# Some w11 files in the ISO are hard links to the 2k25 entries, so those folders are read too (.pdb skipped).
bsdtar --no-same-permissions --exclude '*.pdb' -xf "${virtio_iso}" -C "${work_dir}" \
    viogpudo/w11/ARM64 viogpudo/2k25/ARM64 vioserial/w11/ARM64 vioserial/2k25/ARM64 viofs/w11/ARM64 \
    virtio-win_license.txt

for path in "${iso_driver_files[@]}"; do
    # viogpudo/w11/ARM64/x -> drivers/viogpudo/x, and likewise for vioser (the folder name is vioser).
    folder="${path%%/*}"
    name="$(basename "${path}")"
    case "${folder}" in
        vioserial) target="vioser" ;;
        *) target="${folder}" ;;
    esac
    cp "${work_dir}/${path}" "${stage_dir}/drivers/${target}/${name}"
done

cp "${work_dir}/virtio-win_license.txt" "${stage_dir}/licenses/virtio-win_license.txt"
cp "${winfsp_msi}" "${stage_dir}/winfsp/winfsp-${winfsp_version}.msi"
7z e -y -so "${winfsp_msi}" License.txt > "${stage_dir}/licenses/winfsp-License.txt"
cp "${clipboard_script}" "${stage_dir}/clipboard/secant-clipboard.ps1"

# install.cmd and display/ are hand-written: their sources live in scripts/guest-tools/, and
# they are copied byte for byte. cursors/intersect-ibeam.cur is generated from
# scripts/make-ibeam-cursor.py. Packaging/GuestTools is checked in, so these must stay identical.
cp "${root_dir}/scripts/guest-tools/install.cmd" "${stage_dir}/install.cmd"
cp -R "${root_dir}/scripts/guest-tools/display/." "${stage_dir}/display/"
cp -R "${root_dir}/scripts/guest-tools/network/." "${stage_dir}/network/"
python3 "${root_dir}/scripts/make-ibeam-cursor.py" --out "${stage_dir}/cursors/intersect-ibeam.cur"

# MANIFEST.txt: every file, with its path relative to GuestTools, size in bytes and SHA-256.
# No timestamps, and the files are sorted, so the output is the same on every run.
manifest="${stage_dir}/MANIFEST.txt"
{
    echo "# Intersect GuestTools"
    echo "# virtio-win ${virtio_version} (viogpudo, vioser, viofs: w11/ARM64)"
    echo "# WinFsp ${winfsp_version}"
    echo "# steps 1b and 1c (install.cmd): display/enable-hwcursor.ps1, display/set-ibeam-cursor.ps1 (cursors/intersect-ibeam.cur)"
    echo "# path<TAB>size<TAB>sha256"
    cd "${stage_dir}"
    LC_ALL=C find . -type f ! -name MANIFEST.txt | LC_ALL=C sort | while IFS= read -r file; do
        rel="${file#./}"
        size="$(stat -f %z "${file}")"
        sha="$(shasum -a 256 "${file}" | cut -d ' ' -f 1)"
        printf '%s\t%s\t%s\n' "${rel}" "${size}" "${sha}"
    done
} > "${manifest}"

rm -rf "${out_dir}"
mkdir -p "$(dirname "${out_dir}")"
cp -R "${stage_dir}" "${out_dir}"

total_bytes="$(LC_ALL=C find "${out_dir}" -type f -exec stat -f %z {} + | awk '{ s += $1 } END { print s + 0 }')"
echo "Built ${out_dir} (${total_bytes} bytes, $(find "${out_dir}" -type f | wc -l | tr -d ' ') files)"
