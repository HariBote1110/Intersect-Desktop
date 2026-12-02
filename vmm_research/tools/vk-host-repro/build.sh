#!/bin/sh
# Builds vkhost against the local prefix's Vulkan headers and loader.
set -e
D="$(cd "$(dirname "$0")" && pwd)"
P="$D/../../external/gpu-deps/prefix"
H="$(brew --prefix vulkan-headers 2>/dev/null || echo /opt/homebrew)/include"
cc -O1 -g -I"$H" -o "$D/vkhost" "$D/vkhost.c" -L"$P/lib" -lvulkan -Wl,-rpath,"$P/lib"
