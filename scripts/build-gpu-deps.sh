#!/bin/bash
#
# scripts/build-gpu-deps.sh
#
# Builds the host-side 3D stack used by UTM 5.0.9 for the Neptune path
# (D3D11 guest calls translated by DXMT onto Metal) from pinned sources, on an
# Apple silicon Mac. Nothing here runs inside a virtual machine.
#
# Components, in build order:
#   1. libepoxy       GL / EGL dispatch used by virglrenderer          MIT
#   2. ANGLE          EGL / GLES on Metal (QEMU's ES display path)     BSD-3-Clause
#   3. LLVM 15.0.7    DXMT needs exactly LLVM major 15; no targets      Apache-2.0 with LLVM exceptions
#   4. DXMT           libdxmt-native.dylib, dlopen'd at run time        LGPL-2.1
#   5. virglrenderer  Neptune on, Venus on (VENUS=1), render server as a process MIT
#
# With VENUS=1 (the default) three more components are built before virglrenderer,
# matching UTM's macOS build (build_dependencies.sh:791-800, 868-895):
#   5a. Vulkan-Loader  libvulkan.1.dylib (osy fork, UTM's pin)            Apache-2.0
#   5b. Mesa           KosmicKrisp (Vulkan on Metal), UTM's osy fork pin  MIT
#   5c. virglrenderer  with -Dvenus=true
# Mesa's host tools (mesa-clc, precomp) are built with Homebrew LLVM, as UTM does.
# VENUS=0 gives the earlier prefix (Neptune only). Its stamps are kept apart by name.
#
# DXMT is LGPL-2.1. It is built as a separate dylib and must stay one:
# virglrenderer loads it with dlopen, and nothing here links it statically
# into the application.
#
# Pins are commit SHAs from utmapp/UTM main (scripts/build_dependencies.sh and
# patches/sources). The LLVM patch is pinned to UTM commit 5f13bb3. D3DMetal
# (d3dmetal-native) is excluded by decision. MoltenVK is not built: Venus uses
# KosmicKrisp, which is built here (VENUS=1).
#
# Deviations from UTM (each is also listed in the stage report):
#   - virglrenderer: VENUS=1 passes -Dvenus=true, as UTM does. VENUS=0 passes false.
#   - Mesa's mesa-clc host build uses the Homebrew LLVM (UTM does the same); no
#     LLVM is built for it here.
#   - LLVM: Ninja generator, and -DLLVM_INCLUDE_{TESTS,EXAMPLES,BENCHMARKS,DOCS}=Off
#     to cut build time and disk use. The library set is unchanged.
#   - Out-of-tree build directories under build/<name>. Sources are fetched
#     shallowly (git init, then fetch --depth 1 <sha>), not as tree:0 clones.
#   - ANGLE: -archivePath and -derivedDataPath live under build/angle, so
#     nothing lands in the user's DerivedData.
#   - Compilers: xcrun clang and clang++ directly, not UTM's gcc wrapper (on
#     macOS, gcc is clang). PKG_CONFIG_LIBDIR is limited to this prefix so that
#     Homebrew's libraries are not picked up by accident.
#
# Usage:   scripts/build-gpu-deps.sh            (re-runnable; finished steps are skipped)
#          FORCE=1 scripts/build-gpu-deps.sh    (rebuild every step)
#          GPU_VENUS=0 GPU_PREFIX=... GPU_STAMPS=... scripts/build-gpu-deps.sh
#              (Neptune only, without the Vulkan steps; use this for a prefix built before Venus)
#
# Patches: scripts/patches/dxmt, scripts/patches/virglrenderer and scripts/patches/mesa are applied
#          to the pinned checkouts (after a reset to the pin) in name order; a patch that fails stops
#          the build. They add SECANT_DXMT_STATS counters, a user-interactive QoS on DXMT's encode and
#          finish threads, DXMT translation-layer optimisations (04-08; 04/05/07 are opt-in switches
#          that Secant turns on by default, see DXMTTuningDefaults), a pooled event handle for fired
#          fences in Neptune, and standalone private textures for OPTIMAL images bound to
#          host-pointer-imported memory in KosmicKrisp.
#
# Output:  vmm_research/external/gpu-deps/{src,build,prefix,logs,stamps,downloads}
#          (vmm_research/external/ is gitignored).
#          Step timings and sizes: vmm_research/external/gpu-deps/logs/steps.tsv

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GPU="$ROOT/vmm_research/external/gpu-deps"
SRC="$GPU/src"
BUILD="$GPU/build"
PREFIX="${GPU_PREFIX:-$GPU/prefix}"   # override to build a second prefix beside the first
STAMPS="${GPU_STAMPS:-$GPU/stamps}"   # and keep its step stamps apart (they say what is built)
LOGS="$GPU/logs"
DOWNLOADS="$GPU/downloads"
MIN_FREE_KIB=$((12 * 1024 * 1024))   # never let the free space drop below 12 GiB
MAIN_PID=$$

ARCH=arm64
MACOS_MIN=12.0        # UTM's MAC_SDKMINVER
DXMT_MACOS_MIN=13.0   # UTM's DXMT_SDKMINVER for macOS
JOBS="$(sysctl -n hw.ncpu)"

# ---- pins ------------------------------------------------------------------

EPOXY_REPO=https://github.com/utmapp/libepoxy.git
EPOXY_COMMIT=bf98587477fe68d07b93319ece7b40a7d0e2eabe

WEBKIT_REPO=https://github.com/utmapp/WebKit.git
WEBKIT_COMMIT=ed78ab6e1a37f4f11583a0bd038f22ec91f3ff10
WEBKIT_SPARSE=(Source/ThirdParty/ANGLE Configurations Tools/ccache)

LLVM15_URL=https://github.com/llvm/llvm-project/releases/download/llvmorg-15.0.7/llvm-project-15.0.7.src.tar.xz
LLVM15_SHA256=8b5fcb24b4128cf04df1b0b9410ce8b1a729cb3c544e6da885d234280dedeac6
LLVM15_TAG=llvmorg-15.0.7
LLVM15_PATCH_URL=https://raw.githubusercontent.com/utmapp/UTM/5f13bb356ac3c19bae01f66d17f4959d1e798012/patches/llvm-project-15.0.7.src.patch
LLVM15_PATCH_SHA256=0447fedc746b9875aeea4f4405fb0d8aff6faaea39bdb1584eda0e546efc4757

DXMT_REPO=https://github.com/utmapp/dxmt.git
DXMT_COMMIT=1fe2e752c98207518a99c9322482f63ebb9f0232

VIRGLRENDERER_REPO=https://github.com/utmapp/virglrenderer.git
VIRGLRENDERER_COMMIT=dd0652b13e589c4c124ea79123a3adcd85173f4f

# UTM's patches/sources (fetched from github.com/utmapp/UTM main; the same file as
# UTM's virglrenderer pin above). Vulkan-Loader and Mesa are UTM's forks.
VULKAN_LOADER_REPO=https://github.com/osy/Vulkan-Loader.git
VULKAN_LOADER_COMMIT=6df86907be582927507637f3f6003ea58bc34517
MESA_REPO=https://gitlab.freedesktop.org/osy/mesa.git
MESA_COMMIT=eed3e1d9bff9eb38890e0f241e87846cdd729fdf

# 1 builds Venus (Vulkan-Loader, KosmicKrisp, virglrenderer with venus); 0 leaves it out.
VENUS="${GPU_VENUS:-1}"

# ---- helpers ---------------------------------------------------------------

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

free_kib() { df -Pk / | awk 'NR == 2 {print $4}'; }

check_disk() {
  local f
  f="$(free_kib)"
  if [ "$f" -lt "$MIN_FREE_KIB" ]; then
    die "free space ${f} KiB is below the 12 GiB floor; stopping"
  fi
}

dir_kib() {
  if [ -e "$1" ]; then du -sk "$1" | awk '{print $1}'; else echo 0; fi
}

retry() {
  local n=0
  until "$@"; do
    n=$((n + 1))
    if [ "$n" -ge 4 ]; then return 1; fi
    log "retry $n: $*"
    sleep $((n * 15))
  done
}

# Fetch one pinned commit into src/<name>. Shallow, so no history is pulled.
# mode "sparse" limits the checkout to WEBKIT_SPARSE (used for WebKit).
fetch_git() {
  local name="$1" url="$2" sha="$3" mode="${4:-full}" dir
  dir="${SRC:?}/${name:?}"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)" = "$sha" ]; then
    log "$name: source already at $sha"
    return 0
  fi
  rm -rf "${dir:?}"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$url"
  if [ "$mode" = sparse ]; then
    retry git -C "$dir" fetch -q --depth 1 --filter=blob:none origin "$sha"
    git -C "$dir" sparse-checkout set --cone -- "${WEBKIT_SPARSE[@]}"
  else
    retry git -C "$dir" fetch -q --depth 1 origin "$sha"
  fi
  git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [ "$(git -C "$dir" rev-parse HEAD)" = "$sha" ] || die "$name: checked-out commit is not $sha"
  log "$name: fetched $sha ($(dir_kib "$dir/.git") KiB of git data)"
}

# Apply scripts/patches/<name>/*.patch to a fresh checkout of the pinned commit, in name order.
# The tree is first reset to HEAD (the pin) and cleaned, so a re-run gives the same result. Any
# patch that does not apply stops the build: a silent partial patch would change the library.
apply_patches() {
  local dir="$1" pdir="$2" p
  [ -d "$pdir" ] || return 0
  git -C "$dir" reset -q --hard HEAD || die "$dir: reset to the pin failed"
  git -C "$dir" clean -fdq || die "$dir: clean failed"
  for p in "$pdir"/*.patch; do
    [ -f "$p" ] || continue
    git -C "$dir" apply --check "$p" || die "patch $(basename "$p") does not apply to $dir"
    git -C "$dir" apply "$p" || die "patch $(basename "$p") failed to apply to $dir"
    log "patch $(basename "$p") applied to $(basename "$dir")"
  done
}

# Download a single file. If a SHA-256 is given it must match; otherwise the
# digest is printed so that it can be pinned.
fetch_file() {
  local url="$1" dest="$2" want="$3" got
  mkdir -p "$(dirname "$dest")"
  if [ ! -f "$dest" ]; then
    log "downloading $url"
    retry curl -fL --silent --show-error -o "$dest.part" "$url"
    mv "$dest.part" "$dest"
  fi
  got="$(shasum -a 256 "$dest" | awk '{print $1}')"
  if [ -n "$want" ] && [ "$got" != "$want" ]; then
    die "SHA-256 mismatch for $dest: got $got, want $want"
  fi
  log "$(basename "$dest") sha256=$got"
}

# Cross file in the same shape as UTM's generate_meson_cross (darwin, macOS).
write_meson_cross() {
  local file="$1" min="$2"
  local cflags="'-arch','$ARCH','-isysroot','$SDKROOT','-target','$ARCH-apple-macos$min','-I$PREFIX/include'"
  local ldflags="'-arch','$ARCH','-isysroot','$SDKROOT','-target','$ARCH-apple-macos$min','-L$PREFIX/lib'"
  cat > "$file" <<EOF
# Generated by scripts/build-gpu-deps.sh. Do not edit.
[properties]
needs_exe_wrapper = true
has_function_pipe2 = false
has_function_dup3 = false
[built-in options]
c_args = [$cflags]
cpp_args = [$cflags]
objc_args = [$cflags]
objcpp_args = [$cflags]
c_link_args = [$ldflags]
cpp_link_args = [$ldflags]
objc_link_args = [$ldflags]
objcpp_link_args = [$ldflags]
[binaries]
c = ['$CC_BIN']
cpp = ['$CXX_BIN']
objc = ['$CC_BIN']
objcpp = ['$CC_BIN']
ar = ['$AR_BIN']
nm = ['$NM_BIN']
ranlib = ['$RANLIB_BIN']
strip = ['$STRIP_BIN', '-x']
pkgconfig = ['$PKG_CONFIG_BIN']
python = ['$PYTHON_BIN']
[host_machine]
system = 'darwin'
kernel = 'xnu'
subsystem = 'macos'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF
}

# meson_build NAME MIN_MACOS MESON_ARGS...
meson_build() {
  local name="$1" min="$2"
  shift 2
  local cross="$BUILD/meson-$name.cross"
  mkdir -p "$BUILD"
  write_meson_cross "$cross" "$min"
  rm -rf "${BUILD:?}/${name:?}"
  log "$name: meson setup"
  PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig" PKG_CONFIG_PATH="" \
    meson setup "$BUILD/$name" "$SRC/$name" \
      --prefix "$PREFIX" --buildtype release --cross-file "$cross" "$@"
  log "$name: compile"
  meson compile -C "$BUILD/$name" -j "$JOBS"
  log "$name: install"
  meson install -C "$BUILD/$name"
  rm -rf "${BUILD:?}/${name:?}"
}

# ---- steps -----------------------------------------------------------------

# libepoxy opens its Apple EGL and GLES libraries by the relative names
# "EGL.framework/Versions/Current/EGL" and "GLESv2.framework/...", which are
# resolved against the current directory, like ANGLE's (see patch_angle_loader).
# The patch adds a helper that resolves such a name against the directory of the
# image holding libepoxy and calls it before dlopen. Names without a slash (the
# Linux sonames) and absolute names are passed through unchanged. Idempotent.
patch_epoxy_loader() {
  local file="$1/src/dispatch_common.c" helper="$BUILD/epoxy-resolve.c.inc"
  [ -f "$file" ] || die "libepoxy dispatch_common.c missing: $file"
  if grep -q -F 'epoxy_resolve_lib(lib_name' "$file"; then
    return 0
  fi
  mkdir -p "$BUILD"
  cat > "$helper" <<'HELPER'
#ifndef _WIN32
/* Apple framework names are relative. Resolve them against the directory of the image that
 * holds libepoxy, so that the process's current directory does not have to be the prefix. */
static const char *
epoxy_resolve_lib(const char *lib_name, char *buf, size_t size)
{
    Dl_info info;
    const char *slash;
    if (lib_name[0] == '/' || strchr(lib_name, '/') == NULL
        || !dladdr((void *)&epoxy_resolve_lib, &info)) {
        return lib_name;
    }
    slash = strrchr(info.dli_fname, '/');
    if (slash == NULL || (size_t)(slash - info.dli_fname) + 1 + strlen(lib_name) + 1 > size) {
        return lib_name;
    }
    snprintf(buf, size, "%.*s/%s", (int)(slash - info.dli_fname), info.dli_fname, lib_name);
    return buf;
}
#endif

HELPER
  HELPER_FILE="$helper" perl -0pi -e 'BEGIN { local $/; open my $h, "<", $ENV{HELPER_FILE} or die; our $H = <$h>; close $h; } s/\nstatic bool\nget_dlopen_handle\(/\n$main::H\nstatic bool\nget_dlopen_handle(/' "$file"
  perl -0pi -e 's/        \*handle = dlopen\(lib_name, flags\);/        char resolved[4096];\n        *handle = dlopen(epoxy_resolve_lib(lib_name, resolved, sizeof(resolved)), flags);/' "$file"
  grep -q -F 'epoxy_resolve_lib(lib_name, resolved' "$file" \
    || die "libepoxy loader patch did not apply to $file"
}

build_epoxy() {
  fetch_git libepoxy "$EPOXY_REPO" "$EPOXY_COMMIT"
  dir_kib "$SRC/libepoxy/.git" > "$LOGS/libepoxy.dl"
  patch_epoxy_loader "$SRC/libepoxy"
  meson_build libepoxy "$MACOS_MIN" -Dtests=false -Dglx=no -Degl=yes
}

# ANGLE's macOS build opens its GLES dispatch library as the relative name
# "GLESv2.framework/Versions/Current/GLESv2" (SearchType::SystemDir), which is
# resolved against the process's current directory. The shim used to chdir into
# prefix/lib for that. The patch makes the macOS branch use SearchType::ModuleDir
# instead, so libEGL loads GLESv2 from its own directory and no chdir is needed.
# Applied to the sparse checkout before each ANGLE build; a no-op once applied.
patch_angle_loader() {
  local file="$1/src/common/system_utils.cpp"
  [ -f "$file" ] || die "ANGLE system_utils.cpp missing: $file"
  perl -0pi -e 's/(defined\(ANGLE_PLATFORM_MACOS\)\n\s*std::string frameworkPath = [^\n]*\n\s*return OpenSystemLibraryWithExtensionAndGetError\(frameworkPath\.c_str\(\), )SearchType::SystemDir/$1SearchType::ModuleDir/' "$file"
  grep -q -F 'frameworkPath.c_str(), SearchType::ModuleDir' "$file" \
    || die "ANGLE loader patch did not apply to $file"
}

build_angle() {
  fetch_git WebKit "$WEBKIT_REPO" "$WEBKIT_COMMIT" sparse
  dir_kib "$SRC/WebKit/.git" > "$LOGS/angle.dl"
  local angle_src="$SRC/WebKit/Source/ThirdParty/ANGLE"
  local archive="$BUILD/angle/ANGLE" derived="$BUILD/angle/derived"
  [ -d "$angle_src" ] || die "ANGLE sources missing from the sparse checkout"
  patch_angle_loader "$angle_src"
  rm -rf "${BUILD:?}/angle"
  mkdir -p "$BUILD/angle"
  # Same flags as UTM's build_angle (build_dependencies.sh:712-730), with the
  # archive and DerivedData kept under build/angle.
  ( cd "$angle_src" && env -i PATH="$PATH" HOME="$HOME" xcodebuild archive \
      -archivePath "$archive" \
      -derivedDataPath "$derived" \
      -scheme ANGLE \
      -sdk macosx \
      -arch "$ARCH" \
      -configuration Release \
      WEBCORE_LIBRARY_DIR="/usr/local/lib" \
      NORMAL_UMBRELLA_FRAMEWORKS_DIR="" \
      CODE_SIGNING_ALLOWED=NO \
      GCC_TREAT_WARNINGS_AS_ERRORS=NO \
      MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN" )
  mkdir -p "$PREFIX/lib" "$PREFIX/include"
  rsync -a "$archive.xcarchive/Products/usr/local/lib/" "$PREFIX/lib/"
  rsync -a "$angle_src/include/" "$PREFIX/include/"
  rm -rf "${BUILD:?}/angle"
}

build_llvm15() {
  local tarball="$DOWNLOADS/llvm-project-15.0.7.src.tar.xz"
  local patch="$DOWNLOADS/llvm-project-15.0.7.src.patch"
  local tree="$SRC/llvm-project-15.0.7.src"
  fetch_file "$LLVM15_URL" "$tarball" "$LLVM15_SHA256"
  stat -f%z "$tarball" | awk '{print int(($1 + 1023) / 1024)}' > "$LOGS/llvm15.dl"
  fetch_file "$LLVM15_PATCH_URL" "$patch" "$LLVM15_PATCH_SHA256"
  rm -rf "${tree:?}" "${BUILD:?}/llvm"
  mkdir -p "$SRC"
  tar -xf "$tarball" -C "$SRC"
  log "llvm15: applying UTM patch"
  patch -d "$tree" -p1 < "$patch"
  log "llvm15: configure (LLVM_TARGETS_TO_BUILD empty)"
  cmake -S "$tree/llvm" -B "$BUILD/llvm" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_C_COMPILER="$CC_BIN" \
    -DCMAKE_CXX_COMPILER="$CXX_BIN" \
    -DCMAKE_AR="$AR_BIN" \
    -DCMAKE_RANLIB="$RANLIB_BIN" \
    -DCMAKE_OSX_SYSROOT="$SDKROOT" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    -DLLVM_ENABLE_ZSTD=Off \
    -DLLVM_TARGETS_TO_BUILD="" \
    -DLLVM_BUILD_TOOLS=Off \
    -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=Off \
    -DLLVM_ENABLE_TERMINFO=Off \
    -DLLVM_INCLUDE_TESTS=Off \
    -DLLVM_INCLUDE_EXAMPLES=Off \
    -DLLVM_INCLUDE_BENCHMARKS=Off \
    -DLLVM_INCLUDE_DOCS=Off
  log "llvm15: build"
  cmake --build "$BUILD/llvm" --parallel "$JOBS"
  log "llvm15: install"
  cmake --install "$BUILD/llvm"
  rm -rf "${BUILD:?}/llvm" "${tree:?}"
}

build_dxmt() {
  fetch_git dxmt "$DXMT_REPO" "$DXMT_COMMIT"
  retry git -C "$SRC/dxmt" submodule update --init --depth 1 --recursive
  dir_kib "$SRC/dxmt/.git" > "$LOGS/dxmt.dl"
  apply_patches "$SRC/dxmt" "$ROOT/scripts/patches/dxmt"
  # UTM builds DXMT with its own macOS target floor (13.0) and -Dnative_llvm_path.
  meson_build dxmt "$DXMT_MACOS_MIN" -Dnative_llvm_path="$PREFIX"
}

build_virglrenderer() {
  local venus=false
  if [ "$VENUS" = 1 ]; then venus=true; fi
  fetch_git virglrenderer "$VIRGLRENDERER_REPO" "$VIRGLRENDERER_COMMIT"
  dir_kib "$SRC/virglrenderer/.git" > "$LOGS/virglrenderer.dl"
  apply_patches "$SRC/virglrenderer" "$ROOT/scripts/patches/virglrenderer"
  meson_build virglrenderer "$MACOS_MIN" \
    -Dtests=false -Dcheck-gl-errors=false -Dvenus="$venus" -Dneptune=true \
    -Dvulkan-dload=false -Drender-server-mode=process
}

# Vulkan-Loader (UTM: build_dependencies.sh:791-794). UPDATE_DEPS fetches Vulkan-Headers.
# UTM strips the minor version from libvulkan.1.dylib; the same is done here, so the
# dylib that virglrenderer links is a real file in the prefix.
build_vulkan_loader() {
  fetch_git vulkan-loader "$VULKAN_LOADER_REPO" "$VULKAN_LOADER_COMMIT"
  dir_kib "$SRC/vulkan-loader/.git" > "$LOGS/vulkan-loader.dl"
  local tree="$SRC/vulkan-loader" build="$BUILD/vulkan-loader" dylib link
  rm -rf "${build:?}"
  cmake -S "$tree" -B "$build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_C_COMPILER="$CC_BIN" \
    -DCMAKE_CXX_COMPILER="$CXX_BIN" \
    -DCMAKE_OSX_SYSROOT="$SDKROOT" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    -DUPDATE_DEPS=On \
    -DBUILD_TESTS=Off
  cmake --build "$build" --parallel "$JOBS"
  cmake --install "$build"
  dylib="$PREFIX/lib/libvulkan.1.dylib"
  if [ -L "$dylib" ]; then
    link="$(readlink "$dylib")"
    mv "$PREFIX/lib/$link" "$dylib"
  fi
  [ -f "$dylib" ] || die "Vulkan-Loader did not install $dylib"
  rm -rf "${build:?}" "${tree:?}"
}

# Mesa's KosmicKrisp (UTM: build_dependencies.sh:868-895). mesa-clc and the precompiler
# are built first for the host with Homebrew LLVM and installed under $PREFIX/host, then
# the macOS driver is built against them. The ICD manifest's library_path is rewritten
# relative to the manifest, so the prefix can move.
# Mesa's build needs Python modules (mako, pyyaml, ply) that the system Python does not have.
# They go into a build-only venv under gpu-deps/venv, created on first use from PyPI. Mesa's
# steps run with this venv first on PATH; nothing is installed into the system Python.
MESA_PYTHON_PACKAGES="mako pyyaml ply packaging"
ensure_mesa_venv() {
  local venv="$GPU/venv"
  if [ ! -x "$venv/bin/python3" ]; then
    log "creating build-only venv at $venv"
    python3 -m venv "$venv"
  fi
  if ! "$venv/bin/python3" -c 'import mako, yaml, ply, packaging' >/dev/null 2>&1; then
    log "installing Mesa build modules into $venv: $MESA_PYTHON_PACKAGES"
    retry "$venv/bin/pip" install --quiet $MESA_PYTHON_PACKAGES
  fi
  MESA_VENV_BIN="$venv/bin"
}

build_mesa_kosmickrisp() {
  fetch_git mesa "$MESA_REPO" "$MESA_COMMIT"
  apply_patches "$SRC/mesa" "$ROOT/scripts/patches/mesa"
  dir_kib "$SRC/mesa/.git" > "$LOGS/mesa.dl"
  ensure_mesa_venv
  local host="$BUILD/mesa-host" icd_dir="$PREFIX/share/vulkan/icd.d" icd
  local llvm_prefix spirv_prefix
  # Homebrew LLVM and SPIRV-LLVM Translator are BUILD-TIME tools only (user-approved): Mesa's
  # CLC path needs them to build mesa_clc and kk_clc. Nothing from them is shipped; the host
  # tools are removed from the prefix after the target build (checked with otool afterwards).
  llvm_prefix="$(brew --prefix llvm 2>/dev/null || true)"
  spirv_prefix="$(brew --prefix spirv-llvm-translator 2>/dev/null || true)"
  [ -n "$llvm_prefix" ] && [ -x "$llvm_prefix/bin/llvm-config" ] \
    || die "Homebrew llvm (build-time) is missing"
  [ -n "$spirv_prefix" ] && [ -f "$spirv_prefix/lib/pkgconfig/LLVMSPIRVLib.pc" ] \
    || die "Homebrew spirv-llvm-translator (build-time) is missing"
  # Mesa's meson probes python3.16 ... python3.10 on PATH and takes the first with mako. A broken
  # pyenv shim is skipped by using a fixed PATH: the venv first, then LLVM, then Homebrew and system bins.
  local mesa_path="$MESA_VENV_BIN:$llvm_prefix/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  local host_pkg="$spirv_prefix/lib/pkgconfig"
  rm -rf "${host:?}"
  # Host tools (mesa_clc, kk_clc) as UTM's build_mesa_host does.
  env -i PATH="$mesa_path" HOME="$HOME" PKG_CONFIG_PATH="$host_pkg" meson setup "$host" "$SRC/mesa" \
    --prefix "$PREFIX/host" --buildtype=release \
    -Dllvm=enabled -Dstrip=true -Dopengl=false -Dgallium-drivers= \
    -Dvulkan-drivers=kosmickrisp -Dplatforms=macos \
    -Dmesa-clc=enabled -Dinstall-mesa-clc=true \
    -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true
  env -i PATH="$mesa_path" HOME="$HOME" PKG_CONFIG_PATH="$host_pkg" meson compile -C "$host" -j "$JOBS"
  env -i PATH="$mesa_path" HOME="$HOME" PKG_CONFIG_PATH="$host_pkg" meson install -C "$host"
  rm -rf "${host:?}"
  # Target: the KosmicKrisp Vulkan driver only (no gallium, GL, EGL or tests). It finds the host
  # tools on PATH: mesa_clc and kk_clc (-Dmesa-clc=system, -Dprecomp-compiler=system).
  ( export PATH="$PREFIX/host/bin:$mesa_path"
    meson_build mesa "$MACOS_MIN" -Dmesa-clc=system -Dprecomp-compiler=system \
      -Dllvm=disabled -Dgallium-drivers= -Dvulkan-drivers=kosmickrisp -Dplatforms=macos \
      -Dopengl=false -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dglx=disabled \
      -Dbuild-tests=false -Dvideo-codecs= )
  # The host tools link Homebrew LLVM; they are build-time only and do not go into the prefix.
  rm -rf "$PREFIX/host"
  mkdir -p "$icd_dir"
  icd="$(ls "$icd_dir"/kosmickrisp_mesa_icd.*.json 2>/dev/null | head -n 1 || true)"
  [ -n "$icd" ] || die "Mesa did not install a KosmicKrisp ICD manifest under $icd_dir"
  sed -E -i '' 's|("library_path"[[:space:]]*:[[:space:]]*")[^"]*/(libvulkan_kosmickrisp\.dylib)(")|\1../../../lib/\2\3|' "$icd"
  mv "$icd" "$icd_dir/kosmickrisp_mesa_icd.json"
}

# ---- orchestration ---------------------------------------------------------

monitor() {
  # Samples free space and the build directory of the running step every 20 s.
  # It stops the whole run if free space falls below the floor.
  local f cur b p
  while sleep 20; do
    f="$(free_kib)"
    echo "$(date +%s) $f" >> "$LOGS/disk.log"
    cur="$(cat "$LOGS/current" 2>/dev/null || true)"
    if [ -n "$cur" ] && [ -d "$BUILD/$cur" ]; then
      b="$(dir_kib "$BUILD/$cur")"
      p="$(cat "$LOGS/$cur.peak" 2>/dev/null || echo 0)"
      if [ "$b" -gt "$p" ]; then echo "$b" > "$LOGS/$cur.peak"; fi
    fi
    if [ "$f" -lt "$MIN_FREE_KIB" ]; then
      echo "disk guard tripped at $f KiB" >> "$LOGS/disk.log"
      kill -TERM "$MAIN_PID" 2>/dev/null || true
      exit 1
    fi
  done
}

# run_step NAME FUNCTION PINNED_COMMIT
run_step() {
  local name="$1" fn="$2" pin="$3" stamp="$STAMPS/$1.done"
  if [ -f "$stamp" ] && [ -z "${FORCE:-}" ]; then
    log "$name: already built ($(cat "$stamp")), skipping"
    return 0
  fi
  check_disk
  local t0 t1 pre_prefix post_prefix free_before free_after dl peak
  t0="$(date +%s)"
  pre_prefix="$(dir_kib "$PREFIX")"
  free_before="$(free_kib)"
  echo "$name" > "$LOGS/current"
  log "$name: start, pin $pin (log: $LOGS/$name.log)"
  "$fn" > "$LOGS/$name.log" 2>&1
  : > "$LOGS/current"
  t1="$(date +%s)"
  post_prefix="$(dir_kib "$PREFIX")"
  free_after="$(free_kib)"
  dl="$(cat "$LOGS/$name.dl" 2>/dev/null || echo 0)"
  peak="$(cat "$LOGS/$name.peak" 2>/dev/null || echo 0)"
  printf '%s\twall=%ss\tdownload_kib=%s\tbuild_peak_kib=%s\tinstalled_kib=%s\tfree_before_kib=%s\tfree_after_kib=%s\tpin=%s\n' \
    "$name" "$((t1 - t0))" "$dl" "$peak" "$((post_prefix - pre_prefix))" "$free_before" "$free_after" "$pin" \
    >> "$LOGS/steps.tsv"
  fixup_install_names
  echo "$pin" > "$stamp"
  log "$name: done in $((t1 - t0)) s, free $free_after KiB"
}

# Install names, dependencies and rpaths of the prefix's Mach-O files, so that the prefix works
# from any location (the app bundle copies it to Contents/Resources/gpu-deps, and another Mac
# has no repo checkout). Rules, applied to lib/*.dylib, libexec/* and bin/*:
#   - a dylib in lib/ gets the id @rpath/<its file name>;
#   - a dependency on a file that lives in lib/ is rewritten to @rpath/<its file name> when it is
#     named by an absolute path under the prefix, by /Users/ or /opt/homebrew, or by the
#     @loader_path/../../../ layout of ANGLE's Xcode archive;
#   - every file gets one LC_RPATH: @loader_path for lib/, @loader_path/../lib for libexec/ and bin/;
#     absolute LC_RPATHs that point at the build machine are removed;
#   - a changed file is signed again, ad hoc, since Apple silicon refuses modified unsigned images.
# Idempotent. run_step calls it before each component's stamp is written, so a component rebuilt
# alone is fixed too, and main calls it once more at the end.
fixup_install_names() {
  local f fw
  for f in "$PREFIX"/lib/*.dylib "$PREFIX"/libexec/* "$PREFIX"/bin/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    otool -h "$f" >/dev/null 2>&1 || continue   # Mach-O only
    fix_mach_o "$f"
  done
  # Framework layout: libEGL looks up GLESv2 as "GLESv2.framework/Versions/Current/GLESv2", and
  # virglrenderer's winsys looks up EGL the same way (Apple framework convention). Symlinks into lib/.
  for fw in GLESv2 EGL; do
    if [ -f "$PREFIX/lib/lib$fw.dylib" ]; then
      mkdir -p "$PREFIX/lib/$fw.framework/Versions/Current"
      ln -sfn ../../../lib$fw.dylib "$PREFIX/lib/$fw.framework/Versions/Current/$fw"
    fi
  done
}

# One Mach-O file. See fixup_install_names for the rules.
fix_mach_o() {
  local f="$1" base dep depbase own_id want_rpath rp changed=0
  base="$(basename "$f")"
  if [ "$(dirname "$f")" = "$PREFIX/lib" ]; then
    want_rpath=@loader_path
    own_id="@rpath/$base"
    if [ "$(otool -D "$f" | tail -n +2)" != "$own_id" ]; then
      install_name_tool -id "$own_id" "$f"
      changed=1
    fi
  else
    want_rpath=@loader_path/../lib
  fi
  own_id="$(otool -D "$f" | tail -n +2)"   # empty for an executable
  while IFS= read -r dep; do
    [ -n "$dep" ] && [ "$dep" != "$own_id" ] || continue
    case "$dep" in
      "$PREFIX"/*|/Users/*|/opt/homebrew/*|@loader_path/*) ;;
      *) continue ;;
    esac
    depbase="${dep##*/}"
    if [ -e "$PREFIX/lib/$depbase" ] || [ -L "$PREFIX/lib/$depbase" ]; then
      install_name_tool -change "$dep" "@rpath/$depbase" "$f"
      changed=1
    fi
  done < <(otool -L "$f" | tail -n +2 | awk '{print $1}')
  for rp in $(otool -l "$f" | awk '/cmd LC_RPATH/{getline; getline; print $2}'); do
    case "$rp" in
      /Users/*|/opt/homebrew/*|"$PREFIX"*)
        install_name_tool -delete_rpath "$rp" "$f"
        changed=1 ;;
    esac
  done
  if ! otool -l "$f" | grep -q -F "path $want_rpath (offset"; then
    install_name_tool -add_rpath "$want_rpath" "$f"
    changed=1
  fi
  if [ "$changed" = 1 ]; then
    codesign --force --sign - "$f" >/dev/null 2>&1 || die "codesign failed for $f"
    log "install names fixed: ${f#$PREFIX/}"
  fi
}

print_pins() {
  log "pinned sources:"
  log "  libepoxy       $EPOXY_REPO @ $EPOXY_COMMIT"
  log "  ANGLE          $WEBKIT_REPO @ $WEBKIT_COMMIT (sparse: ${WEBKIT_SPARSE[*]})"
  log "  LLVM           $LLVM15_TAG (src tarball; patch from UTM 5f13bb3)"
  log "  DXMT           $DXMT_REPO @ $DXMT_COMMIT"
  log "  virglrenderer  $VIRGLRENDERER_REPO @ $VIRGLRENDERER_COMMIT"
  if [ "$VENUS" = 1 ]; then
    log "  Vulkan-Loader  $VULKAN_LOADER_REPO @ $VULKAN_LOADER_COMMIT"
    log "  Mesa (KosmicKrisp) $MESA_REPO @ $MESA_COMMIT"
  fi
}

main() {
  mkdir -p "$SRC" "$BUILD" "$PREFIX" "$STAMPS" "$LOGS" "$DOWNLOADS"
  SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  CC_BIN="$(xcrun --sdk macosx --find clang)"
  CXX_BIN="$(xcrun --sdk macosx --find clang++)"
  AR_BIN="$(xcrun --sdk macosx --find ar)"
  NM_BIN="$(xcrun --sdk macosx --find nm)"
  RANLIB_BIN="$(xcrun --sdk macosx --find ranlib)"
  STRIP_BIN="$(xcrun --sdk macosx --find strip)"
  PYTHON_BIN="$(command -v python3)"
  PKG_CONFIG_BIN="$(command -v pkg-config)"
  export SDKROOT CC_BIN CXX_BIN AR_BIN NM_BIN RANLIB_BIN STRIP_BIN PYTHON_BIN PKG_CONFIG_BIN

  print_pins
  log "free space at start: $(free_kib) KiB; floor: $MIN_FREE_KIB KiB"
  monitor &
  MONITOR_PID=$!
  trap 'kill $MONITOR_PID 2>/dev/null || true' EXIT
  trap 'log "failed; last lines of the current step log:"; tail -n 40 "$LOGS/$(cat "$LOGS/current" 2>/dev/null).log" >&2 2>/dev/null || true' ERR

  # ANGLE first: its EGL headers are needed by libepoxy's EGL dispatch (UTM
  # builds ANGLE before epoxy for the same reason, build_dependencies.sh:789-790).
  run_step angle build_angle "$WEBKIT_COMMIT"
  run_step libepoxy build_epoxy "$EPOXY_COMMIT"
  run_step llvm15 build_llvm15 "$LLVM15_TAG"
  run_step dxmt build_dxmt "$DXMT_COMMIT"
  if [ "$VENUS" = 1 ]; then
    run_step vulkan-loader build_vulkan_loader "$VULKAN_LOADER_COMMIT"
    run_step mesa-kosmickrisp build_mesa_kosmickrisp "$MESA_COMMIT"
    run_step virglrenderer-venus build_virglrenderer "$VIRGLRENDERER_COMMIT venus"
  else
    run_step virglrenderer build_virglrenderer "$VIRGLRENDERER_COMMIT"
  fi

  fixup_install_names
  log "all steps done; free space $(free_kib) KiB (minimum seen: $(sort -k2 -n "$LOGS/disk.log" | head -1 | awk '{print $2}') KiB)"
  log "step table: $LOGS/steps.tsv"
}

main "$@"
