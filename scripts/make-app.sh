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

# Secant firmware and its licences, found by IntersectRuntime in Contents/Resources.
secant_firmware_dir="${root_dir}/vmm_research/firmware"
cp "${secant_firmware_dir}/SECANT_EFI.fd" "${secant_firmware_dir}/LICENSES.md" "${resources_dir}/"
mkdir -p "${resources_dir}/licenses"
cp -R "${secant_firmware_dir}/licenses/" "${resources_dir}/licenses/"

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
    # (with their framework folders), DXMT's native dylib, epoxy, and the render server in libexec.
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
        libexec; do
        source="${prefix}/${item}"
        if [ ! -e "${source}" ] && [ ! -L "${source}" ]; then
            echo "gpu-deps prefix is missing ${item}: ${prefix}" >&2
            return 1
        fi
        if [ -L "${source}" ]; then
            # ditto follows a symlink passed as a single file; cp -P keeps the link itself.
            cp -P "${source}" "${destination}/${item}"
        else
            ditto "${source}" "${destination}/${item}"
        fi
    done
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
