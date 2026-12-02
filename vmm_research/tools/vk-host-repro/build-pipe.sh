#!/bin/sh
# Builds vkpipe and its SPIR-V shaders (glslangValidator is a build-time tool only).
set -e
D="$(cd "$(dirname "$0")" && pwd)"
P="$D/../../external/gpu-deps/prefix"
H="$(brew --prefix vulkan-headers 2>/dev/null || echo /opt/homebrew)/include"
glslangValidator -V -S vert "$D/vert.vert" -o "$D/vert.spv" >/dev/null
glslangValidator -V -S frag "$D/frag.frag" -o "$D/frag.spv" >/dev/null
cc -O1 -g -I"$H" -o "$D/vkpipe" "$D/vkpipe.c" -L"$P/lib" -lvulkan -Wl,-rpath,"$P/lib"
