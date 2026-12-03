# Secant virtio-gpu 3D 最適化・QEMU ギャップ解消案（実コードベース）

作成日: 2026-11-30  
対象コード:
- `Sources/SecantCore/VirtioGPU.swift`
- `Sources/SecantCore/VirtioGPU3D.swift`
- `Sources/SecantCore/FrameCapture.swift`
- `Sources/SecantVirgl/VirglRendererBackend.swift`
- `Sources/CVirglShim/vshim.c`
- `Sources/SecantDisplay/DisplayWindow.swift`
- `Sources/SecantMachine/GuestBlobMapper.swift`
- `Sources/SecantMachine/BlobMapGranuleChoice.swift`
- `scripts/build-gpu-deps.sh`

## 全体像と前提

`gpu-3d-e3-fence-wake.md` の計測により、D3D11 単体ベンチ（`d3d11bench`）のスループットは **present 2,563 fps / tris 1,687 fps / fill 74.5 fps** に達し、UTM 版 QEMU（健全起動時 2,100〜2,650 / 1,610〜1,750 / 75.5〜78.5 fps）に並んでいる。

一方で実コードを読むと、**実画面の表示コスト・ホットパスのメモリコピーとロック競合・フェンス起床の信頼性・OS 依存・機能網羅性** に明確なボトルネックと QEMU との差が残っている。以下、効果と実装コストを踏まえて 5 領域・優先度順に整理する。

---

## 優先度マトリクス

| 優先度 | 領域 | 主な対象ファイル | 期待効果 | 難易度 |
|---|---|---|---|---|
| **P0** | 表示パイプラインのゼロコピー化（段階導入含む） | `VirglRendererBackend.swift`, `VirtioGPU3D.swift`, `FrameCapture.swift`, `DisplayWindow.swift` | 高解像度・高 FPS 時の CPU 負荷と表示遅延を大幅削減 | 中〜高 |
| **P0** | ホットパスのコピー削減と `FenceLatency` の定数メモリ化 | `VirtioGPU.swift`, `VirtioGPU3D.swift`, `VirglRendererBackend.swift` | CPU 負荷削減・長時間稼働時のメモリ増加防止 | 低 |
| **P1** | ロック粒度縮小・`kqueue` 統一・missed wake 解消 | `VirtioGPU.swift`, `VirtioGPU3D.swift` | フレームタイムのスパイク（50〜90 ms）解消・高負荷時レイテンシ改善 | 中 |
| **P1** | 動的リサイズ・EDID・アプリ本体への統合 | `VirtioGPU.swift`, `DisplayWindow.swift`, `IntersectSecant` | QEMU / UTM 並みのデスクトップ実用性確保 | 低〜中 |
| **P2** | macOS 15 互換（16 KiB granule）・`vshim.c` 整理・Venus/Vulkan 対応 | `GuestBlobMapper.swift`, `vshim.c`, `build-gpu-deps.sh` | 対応 OS・対応 API（Vulkan）の拡大 | 中〜高 |

---

## 1. 表示パイプラインの最適化（P0）

### 現状のボトルネック（実コード）
1 フレームをウィンドウへ表示するまでに、1920×1080（約 8.3 MB）のフルフレームコピーと同期処理が **3〜4 重** に走っている。

1. **3D リソースの同期リードバックと毎フレーム `MTLBuffer` 確保**
   - `VirglRendererBackend.swift` (`readPixelsThroughMetal`):
     - `RESOURCE_FLUSH` のたびに `device.makeBuffer(length: length, options: .storageModeShared)` を新規確保・解放している。
     - `vshim_gl_finish(shim)` → `blit.copy` → `commands.commit()` → `commands.waitUntilCompleted()` で GPU スレッドを完全同期停止させたあと、`memcpy` で `Resource.pixels` に写している。
2. **Blob scanout の全画面 `memcpy`（ロック保持＋dirty rect 無視）**
   - `VirtioGPU3D.swift` (`readBlobScanout`):
     - `VirtioGPU.lock` を握ったまま `0..<frame.height` の全行を `memcpy` している。
     - `flushResource` が受け取る矩形 `area`（dirty rect）を使わず、常に全画面をコピーしている。
3. **表示側の全行 `memcmp` + `memcpy` + `CGImage` 用 `Data` コピー**
   - `VirtioGPU.swift` (`captureScanout`) → `FrameCapture.swift` (`copyChangedRows`):
     - ここでも `VirtioGPU.lock` を握ったまま全行 `memcmp` して差分行を `BGRXFrame.storage` に `memcpy`。
   - `FrameCapture.swift` (`BGRXFrame.makeImage`):
     - `let data = Data(bytes: storage, count: width * height * 4)` で **さらに全画素を別バッファへコピー** して `CGImage` を作り、`DisplayWindow.swift` (`DisplayView.present`) で `imageLayer.contents` に設定している。

### 最適化案
- **案 1-A（即効・低リスク）: CPU 経路の無駄な確保とコピーを削る**
  1. `VirglRendererBackend`: リードバック用共有 `MTLBuffer` をインスタンスに保持し、`length` が変わった時だけ再確保する。
  2. `VirtioGPU3D.readBlobScanout`: `flushResource` の `area`（dirty rect）を渡して該当行・列だけ `memcpy` する（`SET_SCANOUT_BLOB` 初回のみ全画面）。
  3. `BGRXFrame` / `DisplayWindow`: `BGRXFrame` のバックエンドをダブルバッファ化した `IOSurface` に置き換え、`CALayer.contents = ioSurface` で直接渡す。これにより `Data(bytes:)` コピーと `CGImage` 生成・WindowServer への追加アップロードを無くせる。
- **案 1-B（本命・QEMU/UTM 同等）: `MTLTexture` ゼロコピー提示**
  1. `DisplayView` に `CAMetalLayer` を持たせる（2D / ramfb / bootFramebuffer 時は既存レイヤーまたは Metal テクスチャアップロード、3D 時は直接描画）。
  2. `vshim_resource_metal_texture` で得た `MTLTexture`（および Neptune 共有 blob の `IOSurface` / `MTLTexture`）を GPU スレッドからロックフリーの最新スロット経由で `CAMetalLayer` へ渡し、フルスクリーン quad / blit で提示する。
  3. CPU リードバック（`readPixelsThroughMetal` / `readBlobScanout`）は `SIGUSR1` スクリーンショット時のみ実行するオンデマンド経路へ退避する。

### 検証方法
- 1920×1080 60 fps 動画再生または `d3d11bench`（ウィンドウ表示あり）で、ホスト側 `secant` の CPU% と `LatencyTrace` の `.gpuFlush` → `.present` 間隔を前後比較する。

---

## 2. ホットパスのメモリ割り当て削減と定数メモリ化（P0）

### 現状のボトルネック（実コード）
1. **`SUBMIT_3D` ごとの多重配列コピー**
   - `VirtioGPU.swift` (`readBytes`): リクエストごとに `var bytes: [UInt8] = []` を新規確保し、`append(contentsOf:)` で連結。
   - `VirtioGPU3D.swift` (`submit3D`): `let commands = Array(request[32..<(32 + size)])` でコマンド本体を再コピー。
   - `VirglRendererBackend.swift` (`submit3D`): `var buffer = commands` → `withUnsafeMutableBytes` でさらにコピーが発生し得る。
2. **応答ヘッダ生成時の細切れ配列連結**
   - `VirtioGPU.swift` (`reply`): `littleEndianBytes` を `+` / `+=` で 4〜5 回連結し、1 コマンドごとに複数の `[UInt8]` をヒープ確保している。
3. **`FenceLatency` の無制限メモリ増加**
   - `VirtioGPU3D.swift` (`FenceLatency`): `private var nanoseconds: [UInt64] = []` に全フェンスのレイテンシを追記し続ける。10 秒のベンチ 5 回だけで約 38 万件（約 3 MB）溜まり、数時間のゲームプレイでは数千万件（数百 MB）に達し、終了時の `nanoseconds.sorted()` も重くなる。

### 最適化案
- **案 2-A: GPU スレッド専用の再利用スクラッチバッファとゼロコピー `submit3D`**
  - `VirtioGPU` の GPU スレッド専有領域に再利用バッファ（`requestScratch: [UInt8]`）を持ち、毎コマンド `removeAll(keepingCapacity: true)` で使い回す。
  - 単一ディスクリプタかつサイズ適合時は `memory.pointer` から直接 `UnsafeRawBufferPointer` を作り、`GPU3DBackend.submit3D(context:bytes:)` に渡して `Array` 化をゼロにする。
  - 応答ヘッダ（24 バイト）はスタック上の固定配列／構造体に書き込み、ペイロードが無い `OK_NODATA` 等は `copyOut` へ直接渡す（`PendingFence` も 24 バイトヘッダ値型で保持すればヒープ確保が消える）。
- **案 2-B: `FenceLatency` の固定長ヒストグラム化**
  - `nanoseconds: [UInt64]` を廃止し、対数ビン（例: 0〜100 µs は 10 µs 刻み、それ以上は 2 のべき乗・サブビン）の固定配列と `count` / `max` のみにする。メモリ O(1)、集計 O(1) になる。

### 検証方法
- Instruments（Allocations / Time Profiler）で `d3d11bench` 実行中の `secant.virtio-gpu.3d` スレッドのヒープ確保回数と CPU 消費を比較する。

---

## 3. ロック粒度縮小・`kqueue` 統一・missed wake 解消（P1）

### 現状のボトルネック（実コード）
1. **粗い `VirtioGPU.lock`**
   - `VirtioGPU.swift` (`execute`): コマンド実行全体で `lock.lock()` を保持しているため、`backend.submit3D` や `readBlobScanout`、`readScanoutPixels` の間、表示スレッドの `captureScanout` やカーソル取得が完全にブロックされる。
2. **`GPU3DWorker` の二重起床と `pollfd` 毎回構築**
   - `VirtioGPU3D.swift` (`GPU3DWorker.request()`): キュー通知ごとに `condition.lock()` + `broadcast()` + `unlock()` のうえで毎回 `write(wakeWrite, &byte, 1)` を実行している。
   - `waitForDescriptors`: 毎ループ `pendingFenceDescriptors()` でコンテキスト重複排除の線形探索と `vshim_context_poll_fd` 呼び出し、`pollfd` 配列の新規確保、`drainWake()`（`read` ループ）を行っている。
   - `completeRetirements()`: リタイアごとに `var kept: [PendingFence] = []` で全要素を再確保している。
3. **Missed wake（50 ms 安全網待ち）と最大 90 ms 遅延**
   - `gpu-3d-e3-fence-wake.md` で、fence fd が起床せず 50 ms タイムアウトで回収されたログが実測されている（1 回限り出力のため正確な頻度は未計測）。
   - `vrend`（VIRGL2）とグローバルフェンス（ctx 0）は `fenceDescriptor` が `-1` のため 1 ms ポーリングのまま。

### 最適化案
- **案 3-A: GPU スレッド専有状態と共有状態のロック分離**
  - `backend` 呼び出し（`submit3D`, `createContext`, `createBlob`, `transfer*`）および `blobHostMappings`・`contextIDs` は GPU スレッドしか触らない（`reset` も `worker.post` 経由で GPU スレッドへ寄せる）ため、`VirtioGPU.lock` の外で実行する。
  - `lock` はフレームバッファ参照の差し替え・カーソル状態・統計カウンタ更新のマイクロ秒単位の区間だけに限定する。
- **案 3-B: `kqueue` 統一＋起床コアレッシング＋fd キャッシュ**
  - `NSCondition` + `pipe` + `poll` を `kqueue`（`EVFILT_USER` による起床 + コンテキスト作成時に 1 回だけ取得して `EV_ADD` する fence fd の `EVFILT_READ`）に置き換える。
  - `wakePending` アトミックフラグを入れ、GPU スレッドがすでに稼働中・起床済みなら `kevent(EVFILT_USER)` をスキップして vCPU 側のシステムコールを省く。
  - `pendingFences` はインプレース削除（`removeAll(where:)`）またはコンテキスト/リング別の FIFO デックにする（同一リング内は単調増加なので先頭から pop するだけで O(1)）。
- **案 3-C: missed wake の計測と原因特定**
  - `missedWakeLogged` をカウンタ化し、`context`・`ringIndex`・経過時間をトレース出力して、OOB フェンス経路や `poll` 前の pipe 消費順序による取り逃しを切り分ける。

### 検証方法
- `d3d11bench` でフェンスレイテンシ（中央値・p90・p99・max）と missed wake 発生回数、ベンチ中およびアイドル時の `top` / `ps` CPU% を比較する。

---

## 4. 動的リサイズ・EDID・アプリ本体統合（P1）

### 現状の不足（実コード）
- `VirtioGPU.swift`: `eventsRead` と `raiseEvent(_:)` が定義済みだが呼び出し元がゼロ。`displayInfoPayload()` は初期化時の `preferredWidth` / `preferredHeight` 固定、`num_scanouts` も `1` 固定、`VIRTIO_GPU_F_EDID` 未対応。
- `secant/main.swift` のみ `--virtio-gpu-3d` / `--gpu-deps` を受け取り、`IntersectSecant` / `IntersectApp` には未配線。

### 最適化・改善案
- **案 4-A: ウィンドウリサイズ連動の動的解像度変更**
  - `VirtioGPU` に `updatePreferredDisplaySize(width:height:)` を追加し、`preferredWidth`/`preferredHeight` を更新したうえで `raiseEvent(Self.eventDisplay)` と PCI config change 割り込み（`VirtioPCIDevice` 側の config interrupt）を発火させる。
  - `DisplayView.setFrameSize` からデバウンス付き（例: 200 ms）で呼び出し、ゲスト側 `viogpu3d` が自動で解像度追従できるようにする。
  - 必要に応じて `VIRTIO_GPU_F_EDID (1)` と `GET_EDID (0x010a)` を実装し、macOS の HiDPI（Retina）相当の物理サイズ・リフレッシュレートを伝える。
- **案 4-B: `IntersectApp` への 3D GPU 統合**
  - VM 定義スキーマに 3D GPU 有効化フラグを追加し、アプリバンドル内（または設定パス）の `gpu-deps` プレフィックスを自動解決して `SecantMachineConfiguration` へ渡す。

---

## 5. OS 互換性・`vshim.c` 整理・対応 API 拡大（P2）

### 現状の制約（実コード）
1. **macOS 15（16 KiB IPA granule）での blob マッピング失敗**
   - `BlobMapGranuleChoice.swift` は macOS 26 の `hv_vm_config_set_ipa_granule(HV_IPA_GRANULE_4KB)` に依存。macOS 15 では 16 KiB フォールバックとなり、4 KiB 境界の blob が `ERR_UNSPEC` になる。
   - `GuestBlobMapper.swift` では `mapping.size / granule * granule` と端数を切り捨てており、granule 未満の末尾アクセスが保護されない。
2. **`vshim.c` のプロセスワイド `chdir`**
   - `vshim_open` / `vshim_init` で `enter_dir` / `leave_dir` によりプロセス全体のカレントディレクトリを変更している。アプリ本体（マルチスレッド）へ統合した際、他スレッドの相対パス操作と競合するリスクがある。
3. **Vulkan（Venus）未有効化**
   - `scripts/build-gpu-deps.sh` が `-Dvenus=false` 固定で、`VirglRendererBackend.queryCapsets()` も `[1, 2, 7]` のみ。

### 最適化・改善案
- **案 5-A: `chdir` 依存の完全除去**
  - `scripts/build-gpu-deps.sh` の `fixup_install_names` で `libEGL.dylib` / `libvirglrenderer.dylib` の `GLESv2` / `EGL` 参照を `@loader_path` 相対に統一（または `dlopen` 順と `LC_RPATH` で解決）し、`vshim.c` の `IN_LIB_DIR` / `chdir` を削除する。
- **案 5-B: 16 KiB granule 環境と端数サイズの検証**
  - まず `VIRTIO_GPU_F_BLOB_ALIGNMENT` を広告して `viogpu3d` が 16 KiB 境界で割り当てるか実機確認する。対応しない場合、macOS 15 向けフォールバックとして未整列ページのみ MMIO trap でホストポインタへ中継する仕組み（低速だが動作保証）を検討する。
  - `GuestBlobMapper` の端数サイズについても、virglrenderer の実際の `mmap` サイズがページ切り上げになっているかを確認し、安全に切り上げマップ可能か検証する。
- **案 5-C: Vulkan（Venus）の段階的追加**
  - `build-gpu-deps.sh` に MoltenVK（または KosmicKrisp）＋ Vulkan-Loader を組み込み、`-Dvenus=true` でビルドするオプションを用意する。
  - `VirglRendererBackend.queryCapsets()` に `VIRTGPU_DRM_CAPSET_VENUS (4)` を追加し、`vkcube` で動作確認する。

---

## 推奨する実行順序

1. **フェーズ 1（短期・低リスクで効果大）**: 案 2-B（`FenceLatency` 定数メモリ化）＋ 案 2-A（`submit3D` / `reply` のコピー削減）＋ 案 1-A（`MTLBuffer` 再利用・dirty rect コピー・`IOSurface` 化）＋ 案 3-C（missed wake 計数）
2. **フェーズ 2（描画の本格高速化）**: 案 1-B（`CAMetalLayer` ゼロコピー表示）＋ 案 3-A / 3-B（ロック分離と `kqueue` 統一）
3. **フェーズ 3（QEMU 並みの実用性・API 拡大）**: 案 4-A / 4-B（動的リサイズ・アプリ統合）＋ 案 5-A（`chdir` 除去）＋ 案 5-C（Venus / Vulkan）
