#!/usr/bin/env bash
# vkprobe.exe をビルドする（x64 PE、mingw-w64、d3d11bench と同じツールチェーン）。
# Vulkan ヘッダーは Homebrew の vulkan-headers を使い、vulkan-1.dll は実行時に読み込む（import ライブラリ不要）。
set -euo pipefail
cd "$(dirname "$0")"
CC="${CC:-/opt/homebrew/bin/x86_64-w64-mingw32-gcc}"
VKH="${VKH:-/opt/homebrew/Cellar/vulkan-headers/1.4.363.0/include}"
"$CC" -std=gnu11 -O2 -Wall -municode -mconsole -static -static-libgcc \
    -I"$VKH" -o vkprobe.exe vkprobe.c
