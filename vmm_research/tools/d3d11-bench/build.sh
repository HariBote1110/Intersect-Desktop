#!/usr/bin/env bash
# d3d11bench.exe をビルドする（x64 PE、mingw-w64）。Windows 上では不要。
set -euo pipefail
cd "$(dirname "$0")"
CC="${CC:-/opt/homebrew/bin/x86_64-w64-mingw32-gcc}"
"$CC" -std=gnu11 -O2 -Wall -municode -mconsole -static -static-libgcc \
    -o d3d11bench.exe d3d11bench.c \
    -ld3d11 -ldxgi -ld3dcompiler_47 -ldxguid
