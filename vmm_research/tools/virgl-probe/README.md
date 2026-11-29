# virgl-probe

`scripts/build-gpu-deps.sh` で作ったホスト側 3D スタック（virglrenderer / ANGLE / libepoxy / DXMT）が、VM の外で初期化できて capset を返すかを確かめる小さな probe です。

## 何を確かめるか

1. ANGLE（Metal バックエンド）で EGL ディスプレイを開き、サーフェスなしのコンテキストを current にする（QEMU の `qemu_egl_init_dpy_cocoa` と同じ経路）。
2. `virgl_renderer_init` を `VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_NEPTUNE` で呼ぶ。ANGLE が `EGL_METAL_DEVICE_ANGLE` を返す場合だけ `NATIVE_SHARE_TEXTURE` を足す（QEMU の macOS 向けフラグ計算から VENUS を除いたもの）。コールバックは version 4。
3. capset 1, 2, 7 を読み、capset 7（NEPTUNE）の `wire_format_version` と `caps_flags` を取り出す。
4. NEPTUNE（capset 7）と VIRGL2（capset 2）のコンテキストを作って破棄し、`virgl_renderer_cleanup` で後始末する。

各戻り値は標準出力に出します。コールバックは `[cb]` の接頭辞で記録します。

## ビルドと実行

前提: `scripts/build-gpu-deps.sh` が完了していること（`vmm_research/external/gpu-deps/prefix` が必要）。

```sh
scripts/build-gpu-deps.sh                      # 未完了の工程だけを実行（再実行可）
vmm_research/tools/virgl-probe/build.sh        # probe をビルド
vmm_research/external/gpu-deps/probe/virgl-probe
```

- 出力先は `vmm_research/external/gpu-deps/probe/`（`vmm_research/external/` は gitignore 済み）。
- 既定で `RENDER_SERVER_EXEC_PATH` を `prefix/libexec/virgl_render_server` に、`NPT_D3D11_LIBRARY_PATH` / `NPT_DXGI_LIBRARY_PATH` / `NPT_D3D12_LIBRARY_PATH` を `prefix/lib/libdxmt-native.dylib` に設定します（既に環境変数があればそれを優先）。
- `libGLESv2` はリンカが「許可されていないクライアント」と拒否するため、実行時に `dlopen` して `glGetString` を引いています。
- 終了コードは全工程が成功したとき 0 です。

## 実行結果（実機、macOS 26.6.2 / Apple M4）

```
virgl-probe (GPU_PREFIX=/Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix)
env RENDER_SERVER_EXEC_PATH=/Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix/libexec/virgl_render_server
env NPT_D3D11_LIBRARY_PATH=/Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix/lib/libdxmt-native.dylib
env NPT_DXGI_LIBRARY_PATH=/Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix/lib/libdxmt-native.dylib
env NPT_D3D12_LIBRARY_PATH=/Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix/lib/libdxmt-native.dylib
egl: version 1.5, vendor "Google Inc. (Apple)"
egl: EGL_KHR_surfaceless_context=yes
gl: vendor "Google Inc. (Apple)"
gl: renderer "ANGLE (Apple, Apple M4, OpenGL 4.1 Metal - 90.5)"
gl: version "OpenGL ES 3.0.0 (ANGLE 2.1.22612 git hash: 40dfb3a8bd65)"
egl: EGL_METAL_DEVICE_ANGLE available=no
egl init rc=0
virgl_renderer_init flags=0x8200 (NATIVE_SHARE_TEXTURE off)
  [cb] create_gl_context scanout=0 shared=0 client=3 -> 0x2
  [cb] destroy_gl_context 0x2
  [cb] create_gl_context scanout=0 shared=0 client=3 -> 0x3
virgl_renderer_init rc=0
capset 1: present=yes max_version=1 max_size=308
capset 2: present=yes max_version=2 max_size=1408
capset 7: present=yes max_version=0 max_size=60
capset 7 fill: wire_format_version=2 caps_flags=0x40 (60 bytes)
virgl_renderer_context_create_with_flags(ctx=1, capset=7 NEPTUNE, "probe") rc=0
  [cb] create_gl_context scanout=0 shared=1 client=3 -> 0x4
virgl_renderer_context_create(ctx=2, VIRGL2, "probe") rc=0
virgl_renderer_context_destroy(1) done
  [cb] destroy_gl_context 0x4
virgl_renderer_context_destroy(2) done
  [cb] destroy_gl_context 0x0
  [cb] destroy_gl_context 0x3
virgl_renderer_cleanup done
result: OK (0 failing step(s))
probe_exit=0
```

### 結果の読み方

- `egl init rc=0`、`virgl_renderer_init rc=0`。
- capset 1、2、7 はすべて存在。capset 7 の `wire_format_version` は 2。
- NEPTUNE と VIRGL2 のコンテキストはどちらも rc 0。

### 未達・注意

- `EGL_METAL_DEVICE_ANGLE available=no` のため `NATIVE_SHARE_TEXTURE` は立っていない（QEMU の 0x9240 とは一致しない。QEMU 側は 0x8200 相当）。原因は未調査。`EGL_EXT_device_query` の拡張が ANGLE から見えているかの確認が要る。
- `caps_flags=0x40` の各ビットの意味は確認していない。
- render server が実際に起動して DXMT が読まれたかは、この probe の出力だけでは断定できない（`NPT_*` 環境変数は設定したが、ログは取っていない）。

## 関連ファイル

- `scripts/build-gpu-deps.sh`: 依存のビルド（pin、フラグ、ずれの説明はスクリプトのヘッダ）。
- `vmm_research/tools/virgl-probe/probe.c`: probe 本体。
- `vmm_research/tools/virgl-probe/build.sh`: probe のビルド。
