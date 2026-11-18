#!/bin/bash
set -euo pipefail

# Build the release executable as IntersectApp, then package it as Intersect.app.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root_dir="$(cd "${script_dir}/.." && pwd)"
build_dir="${root_dir}/build"
app_dir="${build_dir}/Intersect.app"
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

codesign --force --sign - --entitlements "${root_dir}/Packaging/Intersect.entitlements" "${app_dir}"
codesign --verify --deep --strict "${app_dir}"

echo "Packaged ${app_dir}"
