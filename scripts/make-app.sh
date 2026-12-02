#!/bin/bash
set -euo pipefail

# Build the release executable as IntersectApp, then package it as Intersect Desktop.app.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "${script_dir}/.." && pwd)"
build_dir="${root_dir}/build"
app_dir="${build_dir}/Intersect Desktop.app"
contents_dir="${app_dir}/Contents"
macos_dir="${contents_dir}/MacOS"
resources_dir="${contents_dir}/Resources"
release_executable="${root_dir}/.build/release/IntersectApp"
package_access_resources="${root_dir}/.build/release/IntersectAppPackageResources"

cd "${root_dir}"

# Third-party licence texts (Packaging/Licenses): fails the packaging when they do not match the sources.
"${root_dir}/scripts/collect-licences.sh" --check
swift build -c release --product IntersectApp

rm -rf "${app_dir}"
mkdir -p "${macos_dir}" "${resources_dir}"

cp "${release_executable}" "${macos_dir}/Intersect"
cp "${root_dir}/Packaging/Info.plist" "${contents_dir}/Info.plist"

if [ -d "${package_access_resources}" ]; then
    cp -R "${package_access_resources}/" "${resources_dir}/"
fi

# UI strings: SwiftUI and String(localized:) look them up in Contents/Resources/<lang>.lproj.
cp -R "${root_dir}/Packaging/en.lproj" "${root_dir}/Packaging/ja.lproj" "${resources_dir}/"

# Secant firmware, found by IntersectRuntime in Contents/Resources, and its licence notes.
secant_firmware_dir="${root_dir}/vmm_research/firmware"
cp "${secant_firmware_dir}/SECANT_EFI.fd" "${secant_firmware_dir}/LICENSES.md" "${resources_dir}/"

# Third-party licence texts and manifest.json, read by the Licences screen (Bundle "Licenses").
# Replaces the older Resources/licenses folder, which nothing read.
ditto "${root_dir}/Packaging/Licenses" "${resources_dir}/Licenses"

# Windows guest tools (drivers, WinFsp, clipboard agent, install.cmd), built by scripts/build-guest-tools.sh.
cp -R "${root_dir}/Packaging/GuestTools" "${resources_dir}/GuestTools"

# App icon (Packaging/Intersect.icns, built from Packaging/Branding; CFBundleIconFile names it).
cp "${root_dir}/Packaging/Intersect.icns" "${resources_dir}/"

# Optional 3D renderer libraries (scripts/build-gpu-deps.sh). Used only when a prefix is given by
# GPU_DEPS_PREFIX, or when the default prefix exists; otherwise the app is packaged without them.
# IntersectRuntime finds them in Contents/Resources/gpu-deps (see GPUDepsResolver).
copy_gpu_deps() {
    local prefix="$1"
    local destination="$2"
    local item source
    mkdir -p "${destination}/lib"
    # What VirglRendererBackend and vshim.c load at run time: the renderer, ANGLE's EGL and GLES
    # (with their framework folders), DXMT's native dylib, epoxy, the Venus pieces (the Vulkan
    # loader that virglrenderer links as @rpath/libvulkan.1.dylib, the KosmicKrisp driver and its
    # ICD manifest, whose library_path is relative to the manifest), and the render server in libexec.
    for item in \
        lib/libvirglrenderer.1.dylib \
        lib/libvirglrenderer.dylib \
        lib/libEGL.dylib \
        lib/libGLESv2.dylib \
        lib/EGL.framework \
        lib/GLESv2.framework \
        lib/libdxmt-native.dylib \
        lib/libepoxy.0.dylib \
        lib/libepoxy.dylib \
        lib/libvulkan.1.dylib \
        lib/libvulkan.dylib \
        lib/libvulkan_kosmickrisp.dylib \
        share/vulkan/icd.d/kosmickrisp_mesa_icd.json \
        libexec; do
        source="${prefix}/${item}"
        if [ ! -e "${source}" ] && [ ! -L "${source}" ]; then
            echo "gpu-deps prefix is missing ${item}: ${prefix}" >&2
            return 1
        fi
        mkdir -p "$(dirname "${destination}/${item}")"
        if [ -L "${source}" ]; then
            # ditto dereferences a symlink given as the whole source (checked: it copies the target),
            # so a top-level link is copied with cp -P. Links inside a copied folder stay links.
            cp -P "${source}" "${destination}/${item}"
        else
            ditto "${source}" "${destination}/${item}"
        fi
    done
    verify_gpu_deps_bundle "${destination}" || return 1
}

# Fails loudly if the bundled gpu-deps still refer to the build machine. Checks, for every Mach-O
# file: install name, dependencies and LC_RPATH entries must not name /Users/ or /opt/homebrew.
# Then: every @rpath dependency of a bundled library resolves inside lib/, and the ICD manifest's
# library_path resolves to a file in the bundle. (Strings compiled into binaries, such as debug
# source paths or the render server's build-time default, are not load references and are not
# checked here; vshim.c overrides the render server path at run time.)
verify_gpu_deps_bundle() {
    local root="$1" f hits dep icd library_path bad=0
    while IFS= read -r -d '' f; do
        otool -h "$f" >/dev/null 2>&1 || continue
        hits="$( { otool -D "$f" | tail -n +2; otool -L "$f" | tail -n +2; \
                  otool -l "$f" | awk '/cmd LC_RPATH/{getline; getline; print $2}'; } \
                | grep -E '/Users/|/opt/homebrew' || true )"
        if [ -n "${hits}" ]; then
            echo "gpu-deps bundle: ${f#${root}/} refers to the build machine:" >&2
            echo "${hits}" >&2
            bad=1
        fi
        while IFS= read -r dep; do
            case "${dep}" in
                @rpath/*)
                    if [ ! -e "${root}/lib/${dep#@rpath/}" ]; then
                        echo "gpu-deps bundle: ${f#${root}/} needs ${dep}, which is not in lib/" >&2
                        bad=1
                    fi ;;
            esac
        done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
    done < <(find "${root}" -type f -print0)
    icd="${root}/share/vulkan/icd.d/kosmickrisp_mesa_icd.json"
    if grep -q -E '/Users/|/opt/homebrew' "${icd}"; then
        echo "gpu-deps bundle: ${icd#${root}/} refers to the build machine" >&2
        bad=1
    fi
    library_path="$(sed -nE 's/.*"library_path"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "${icd}")"
    if [ ! -f "$(dirname "${icd}")/${library_path}" ]; then
        echo "gpu-deps bundle: ICD library_path '${library_path}' does not resolve from ${icd#${root}/}" >&2
        bad=1
    fi
    if [ "${bad}" != 0 ]; then
        echo "gpu-deps bundle verification failed: ${root}" >&2
        return 1
    fi
    echo "gpu-deps bundle verified: ${root}"
}

gpu_deps_default="${root_dir}/vmm_research/external/gpu-deps/prefix"
if [ -n "${GPU_DEPS_PREFIX:-}" ]; then
    copy_gpu_deps "${GPU_DEPS_PREFIX}" "${resources_dir}/gpu-deps"
    echo "Bundled 3D renderer libraries from ${GPU_DEPS_PREFIX}"
elif [ -d "${gpu_deps_default}" ]; then
    copy_gpu_deps "${gpu_deps_default}" "${resources_dir}/gpu-deps"
    echo "Bundled 3D renderer libraries from ${gpu_deps_default}"
fi

codesign --force --sign - --entitlements "${root_dir}/Packaging/Intersect.entitlements" "${app_dir}"
codesign --verify --deep --strict "${app_dir}"

echo "Packaged ${app_dir}"
