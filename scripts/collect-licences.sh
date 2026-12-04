#!/bin/bash
#
# scripts/collect-licences.sh
#
# Regenerates the third-party licence texts and the patch copies under Packaging/Licenses from
# the local sources (the gpu-deps source trees, the LLVM tarball, Vendor/, the firmware licences
# and Packaging/GuestTools/licenses). manifest.json is hand-written and is only validated here.
#
#   scripts/collect-licences.sh          regenerate Packaging/Licenses (idempotent)
#   scripts/collect-licences.sh --check  verify, without changing the tree; fails when:
#     (a) manifest.json is not valid against the schema (ids unique and [a-z0-9-], files exist and
#         are non-empty, the first component is intersect),
#     (b) a Mach-O file that make-app.sh bundles from vmm_research/external/gpu-deps/prefix is not
#         covered by a component (see the map below),
#     (c) a text or patch copy differs from what the sources produce, or a patch copy differs from
#         scripts/patches.
#
# A text whose source is not on disk keeps its checked-in copy (for example Vulkan-Loader, whose
# source was deleted after the build). A text with neither a source nor a copy is an error.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "${script_dir}/.." && pwd)"
gpu_dir="${root_dir}/vmm_research/external/gpu-deps"
lic_dir="${root_dir}/Packaging/Licenses"
llvm_tarball="${gpu_dir}/downloads/llvm-project-15.0.7.src.tar.xz"
failures=0

fail() { echo "collect-licences: $*" >&2; failures=$((failures + 1)); }

# copy_text SOURCE DEST: copy a file, or keep the checked-in DEST when SOURCE is not on disk.
copy_text() {
    local src="$1" dest="$2"
    mkdir -p "$(dirname "${dest}")"
    if [ -f "${src}" ]; then
        rm -f "${dest}"
        cp "${src}" "${dest}"
    elif [ -s "${dest}" ]; then
        echo "keeping checked-in copy (source not on disk): ${dest#${lic_dir}/}"
    else
        fail "no source and no copy for ${dest#${lic_dir}/} (source: ${src})"
    fi
}

# copy_llvm_member MEMBER DEST: one file out of the pinned LLVM 15.0.7 tarball (read, not extracted).
copy_llvm_member() {
    local member="$1" dest="$2"
    mkdir -p "$(dirname "${dest}")"
    if [ -f "${llvm_tarball}" ]; then
        rm -f "${dest}"
        tar -xOf "${llvm_tarball}" "llvm-project-15.0.7.src/${member}" > "${dest}"
    elif [ -s "${dest}" ]; then
        echo "keeping checked-in copy (tarball not on disk): ${dest#${lic_dir}/}"
    else
        fail "no tarball and no copy for ${dest#${lic_dir}/}"
    fi
}

# copy_patches NAME OUT: scripts/patches/NAME/*.patch into OUT/NAME/patches (OUT mirrors Packaging/Licenses).
copy_patches() {
    local name="$1" dest="$2/$1/patches"
    rm -rf "${dest}"
    mkdir -p "${dest}"
    cp "${root_dir}/scripts/patches/${name}"/*.patch "${dest}/"
}

# generate OUT: write every generated text and patch copy under OUT (OUT mirrors Packaging/Licenses).
generate() {
    local out="$1"
    copy_text "${root_dir}/LICENSE" "${out}/intersect/LICENSE.txt"

    local webkit="${gpu_dir}/src/WebKit/Source/ThirdParty/ANGLE"
    copy_text "${webkit}/LICENSE" "${out}/angle/LICENSE.txt"
    copy_text "${webkit}/src/common/third_party/xxhash/LICENSE" "${out}/angle/xxhash-LICENSE.txt"

    copy_text "${gpu_dir}/src/libepoxy/COPYING" "${out}/libepoxy/LICENSE.txt"

    copy_text "${gpu_dir}/src/virglrenderer/COPYING" "${out}/virglrenderer/LICENSE.txt"
    copy_patches virglrenderer "${out}"

    copy_text "${gpu_dir}/src/dxmt/COPYING.LIB" "${out}/dxmt/LGPL-2.1.txt"
    copy_text "${gpu_dir}/src/dxmt/LICENSE" "${out}/dxmt/DXMT-LICENSE.txt"
    copy_patches dxmt "${out}"

    copy_llvm_member llvm/LICENSE.TXT "${out}/llvm/LICENSE.txt"
    copy_llvm_member llvm/lib/Support/BLAKE3/LICENSE "${out}/llvm/BLAKE3-LICENSE.txt"
    copy_llvm_member llvm/lib/Support/COPYRIGHT.regex "${out}/llvm/regex-COPYRIGHT.txt"
    # The Unicode notice is the comment block (lines 17-62) of the generated file below, read from
    # the tarball and written with a source line. Falls back to the checked-in copy if absent.
    local unicode_member="llvm/lib/Support/UnicodeNameToCodepointGenerated.cpp"
    if [ -f "${llvm_tarball}" ]; then
        mkdir -p "${out}/llvm"
        {
            echo "Source: llvm-project-15.0.7.src/${unicode_member} (LLVM 15.0.7 tarball), lines 17-62: the Unicode, Inc. licence notice carried in that generated file's comment block. Identifier: Unicode-DFS-2016 (the SPDX licence whose text this is)."
            echo
            tar -xOf "${llvm_tarball}" "llvm-project-15.0.7.src/${unicode_member}" | sed -n '17,62p'
        } > "${out}/llvm/Unicode-LICENSE.txt"
    elif [ ! -s "${out}/llvm/Unicode-LICENSE.txt" ]; then
        fail "no tarball and no copy for llvm/Unicode-LICENSE.txt"
    fi

    # Vulkan-Loader: no local source (deleted after the build). The checked-in LICENSE.txt is kept.

    copy_text "${gpu_dir}/src/mesa/docs/license.rst" "${out}/kosmickrisp/mesa-LICENSE.txt"

    copy_text "${root_dir}/Vendor/licenses/ms-tpm-20-ref-LICENSE.txt" "${out}/ms-tpm/LICENSE.txt"
    copy_text "${root_dir}/Vendor/licenses/openssl-LICENSE.txt" "${out}/openssl/LICENSE.txt"

    local firmware="${root_dir}/vmm_research/firmware/licenses"
    copy_text "${firmware}/edk2-License.txt" "${out}/edk2/LICENSE.txt"
    copy_text "${firmware}/libfdt-BSD-2-Clause.txt" "${out}/libfdt/LICENSE.txt"

    local guest="${root_dir}/Packaging/GuestTools/licenses"
    copy_text "${guest}/virtio-win_license.txt" "${out}/virtio-win/LICENSE.txt"
    copy_text "${guest}/winfsp-License.txt" "${out}/winfsp/LICENSE.txt"
}

# Map from a path under gpu-deps/prefix (as make-app.sh bundles it) to a component id.
# First match wins. Keep in step with the copy list in scripts/make-app.sh.
component_map() {
    cat <<'MAP'
lib/libvulkan_kosmickrisp*      kosmickrisp
lib/libdxmt-native*             dxmt
lib/libEGL*                     angle
lib/libGLESv2*                  angle
lib/EGL.framework/*             angle
lib/GLESv2.framework/*          angle
lib/libepoxy*                   libepoxy
lib/libvirglrenderer*           virglrenderer
libexec/virgl_render_server     virglrenderer
lib/libvulkan.1.dylib           vulkan-loader
lib/libvulkan.dylib             vulkan-loader
MAP
}

# The items make-app.sh copies from the prefix (the for-loop list).
bundled_items() {
    sed -n '/for item in/,/; do/p' "${root_dir}/scripts/make-app.sh" \
        | sed -e 's/\\$//' -e 's/;.*$//' \
        | tr -s ' \t' '\n' \
        | grep -E '^(lib|share|libexec)(/|$)' || true
}

check_manifest() {
    python3 -I - "${lic_dir}/manifest.json" "${lic_dir}" <<'PY' || fail "manifest.json is not valid"
import json, os, re, sys

manifest_path, lic_dir = sys.argv[1], sys.argv[2]
errors = []

def need_text(obj, where):
    if not isinstance(obj, str) or not obj.strip():
        errors.append(f"{where}: empty or not a string")

def need_bilingual(obj, where, required):
    if obj is None:
        if required:
            errors.append(f"{where}: missing")
        return
    if not isinstance(obj, dict):
        errors.append(f"{where}: must be an object with en and ja")
        return
    for lang in ("en", "ja"):
        need_text(obj.get(lang), f"{where}.{lang}")

try:
    with open(manifest_path, encoding="utf-8") as handle:
        data = json.load(handle)
except (OSError, ValueError) as error:
    print(f"manifest.json: {error}", file=sys.stderr)
    sys.exit(1)

if data.get("schemaVersion") != 1:
    errors.append("schemaVersion must be 1")
components = data.get("components")
if not isinstance(components, list) or not components:
    errors.append("components must be a non-empty list")
    components = []
else:
    if components[0].get("id") != "intersect":
        errors.append("the first component must be intersect")
    seen = set()
    for index, comp in enumerate(components):
        cid = comp.get("id")
        where = f"components[{index}] ({cid})"
        if not isinstance(cid, str) or not re.fullmatch(r"[a-z0-9-]+", cid):
            errors.append(f"components[{index}]: id must match [a-z0-9-]+")
            continue
        if cid in seen:
            errors.append(f"{where}: duplicate id")
        seen.add(cid)
        for key in ("name", "version", "licence"):
            need_text(comp.get(key), f"{where}.{key}")
        if "homepage" in comp:
            need_text(comp["homepage"], f"{where}.homepage")
        need_bilingual(comp.get("usage"), f"{where}.usage", True)
        need_bilingual(comp.get("notice"), f"{where}.notice", False)
        need_bilingual(comp.get("sourceOffer"), f"{where}.sourceOffer", False)
        files = comp.get("files")
        if not isinstance(files, list) or not files:
            errors.append(f"{where}.files: must be a non-empty list")
            continue
        for name in files:
            if not isinstance(name, str) or not name or os.path.isabs(name) or ".." in name.split("/"):
                errors.append(f"{where}.files: bad path {name!r}")
                continue
            path = os.path.join(lic_dir, cid, name)
            if not os.path.isfile(path):
                errors.append(f"{where}.files: missing {cid}/{name}")
            elif os.path.getsize(path) == 0:
                errors.append(f"{where}.files: empty {cid}/{name}")

if errors:
    for line in errors:
        print(f"manifest.json: {line}", file=sys.stderr)
    sys.exit(1)
print(f"manifest.json: {len(components)} components, valid")
PY
}

check_macho_coverage() {
    local prefix="${gpu_dir}/prefix" ids item path file rel id pattern mapped count=0
    if [ ! -d "${prefix}" ]; then
        echo "Mach-O coverage: no gpu-deps prefix on disk, nothing to cover"
        return 0
    fi
    ids="$(python3 -I -c 'import json,sys
for c in json.load(open(sys.argv[1], encoding="utf-8"))["components"]: print(c["id"])' "${lic_dir}/manifest.json")"
    while IFS= read -r item; do
        path="${prefix}/${item}"
        if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then
            fail "make-app.sh bundles ${item}, which is missing from the prefix"
            continue
        fi
        if [ -d "${path}" ]; then
            files="$(find "${path}" -type f)"
        else
            files="${path}"
        fi
        while IFS= read -r file; do
            [ -n "${file}" ] || continue
            file -b "${file}" | grep -q 'Mach-O' || continue
            rel="${file#${prefix}/}"
            mapped=""
            while read -r pattern id; do
                # shellcheck disable=SC2254
                case "${rel}" in
                    ${pattern}) mapped="${id}"; break ;;
                esac
            done < <(component_map)
            count=$((count + 1))
            if [ -z "${mapped}" ]; then
                fail "Mach-O ${rel} is bundled but not covered by a component (scripts/collect-licences.sh component_map)"
            elif ! grep -qx -- "${mapped}" <<<"${ids}"; then
                fail "Mach-O ${rel} maps to ${mapped}, which is not in manifest.json"
            fi
        done <<<"${files}"
    done < <(bundled_items)
    echo "Mach-O coverage: ${count} bundled Mach-O files checked"
}

check_all() {
    check_manifest

    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/collect-licences.XXXXXX")"
    trap "rm -rf '${tmp}'" EXIT
    cp -R "${lic_dir}/." "${tmp}/"
    chmod -R u+w "${tmp}"
    generate "${tmp}"
    if ! diff -r "${lic_dir}" "${tmp}" > "${tmp}.diff" 2>&1; then
        fail "Packaging/Licenses differs from the local sources (or has stray files):"
        sed -e 's/^/  /' "${tmp}.diff" | head -40 >&2
    fi
    rm -f "${tmp}.diff"

    local name
    for name in dxmt virglrenderer; do
        if ! diff -r "${root_dir}/scripts/patches/${name}" "${lic_dir}/${name}/patches" >/dev/null 2>&1; then
            fail "${name} patch copies differ from scripts/patches/${name}"
        fi
    done

    check_macho_coverage

    if [ "${failures}" -ne 0 ]; then
        echo "collect-licences: --check FAILED (${failures} problem(s))" >&2
        return 1
    fi
    echo "collect-licences: --check passed"
}

case "${1:-}" in
    --check)
        check_all
        ;;
    "")
        generate "${lic_dir}"
        if [ "${failures}" -ne 0 ]; then
            echo "collect-licences: ${failures} problem(s), see above" >&2
            exit 1
        fi
        check_manifest
        echo "collect-licences: regenerated ${lic_dir}"
        ;;
    *)
        echo "usage: $0 [--check]" >&2
        exit 2
        ;;
esac
