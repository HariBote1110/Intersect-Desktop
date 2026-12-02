#!/bin/sh
# Builds vkhost against the local prefix's Vulkan headers and loader.
set -e
D="$(cd "$(dirname "$0")" && pwd)"
P="$D/../../external/gpu-deps/prefix"
H="$(brew --prefix vulkan-headers 2>/dev/null || echo /opt/homebrew)/include"
cc -O1 -g -I"$H" -o "$D/vkhost" "$D/vkhost.c" -L"$P/lib" -lvulkan -Wl,-rpath,"$P/lib"
cc -O1 -g -I"$H" -o "$D/vkhostptr" "$D/vkhostptr.c" -L"$P/lib" -lvulkan -Wl,-rpath,"$P/lib"
# Diagnostic trace layer (implicit layer). Load with VK_ADD_IMPLICIT_LAYER_PATH=<dir of the json> and VKTRACE_LOG=<file>.
clang -dynamiclib -fPIC -O1 -g -Wall -Wno-unused-function -I"$H" -o "$D/vktrace/libvktrace.dylib" "$D/vktrace/vktrace.c"
sed "s|@LIBPATH@|$D/vktrace/libvktrace.dylib|" "$D/vktrace/VkLayer_vktrace.json.in" > "$D/vktrace/VkLayer_vktrace.json"
