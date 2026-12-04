# ゲームパフォーマンス最適化の設計判断（Phase 0〜3 ＋ 実ゲーム検証）

- 日付: 2026-12-04
- ホスト側マイクロベンチマーク詳細: [vmm_research/notes/game-performance-benchmarks-2026-12-04.md](../vmm_research/notes/game-performance-benchmarks-2026-12-04.md)
- 実ゲーム（FFXIV: 黄金のレガシー）計測詳細: [vmm_research/notes/game-performance-ffxiv-2026-12-04.md](../vmm_research/notes/game-performance-ffxiv-2026-12-04.md)
- 全体計画書: [vmm_research/notes/game-performance-optimization-plan.md](../vmm_research/notes/game-performance-optimization-plan.md)

## Decision

実ゲームプレイ（ウィンドウ表示・マルチ vCPU・並行 I/O）のフレーム時間ばらつき（p99 / max）とスタッター削減を狙い、Phase 0 の Release ベンチマーク（`GamePerf` 4 スイート）で基準値を取ったうえで、実測で有意な改善が確認できた以下を採用した。

- **走査出力テクスチャーハンドルのキャッシュ（`VirtioGPU3D` / `VirglRendererBackend`）**: `(resourceID, layout)` をキーにした最大 8 件の LRU キャッシュを導入し、`RESOURCE_UNREF`・`reset`・レイアウト変更時のみ解放する。毎フレーム `SET_SCANOUT_BLOB` 発行時のハンドル再生成・破棄を排除（3.4〜3.7 倍高速化）。
- **FLUSH 駆動維持＋drawable 枯渇時スキップ＋`framebufferOnly = true` レンダーパス描画（`MetalScanoutPresenter` / `DisplayWindow`）**: 提示結果を `.presented` / `.skipped` / `.unsupported` に分離し、`nextDrawable() == nil` の一時枯渇時に CPU 全画面コピー（GPU スレッド同期停止を伴う 2.5 ms 超のスパイク）へフォールバックしないようにした。加えて同解像度連続更新時の冗長なメインスレッド `deliver` を省略し、`CAMetalLayer` の静的設定再代入を除去（4.15 倍高速化・スパイク消滅）。さらに `MTLBlitCommandEncoder.copy`（`framebufferOnly = false`・`displaySyncEnabled` 既定 `true`）から、`(device, pixelFormat)` キャッシュ付き 3 頂点フルスクリーントライアングル `MTLRenderCommandEncoder`（`loadAction = .dontCare`・`framebufferOnly = true`・`displaySyncEnabled = false`、`8bab235` / `3878d42`）へ移行し、実ゲーム A/B（`exp-m5-blit → exp-m5-fbonly`）で `+0.85 fps`・`3D min 8 → 14 fps`・`FrameTime max -52.1%`・`WindowServer CPU -17.4%`・`secant CPU -9.0 pt` を確認した。
- **VM exit ホットパスのロックフリー化（`Control` / `MMIOStatistics` / `VCPU` / `Exceptions`）**: `shouldExit` / `isResetRequested` と vCPU 別出口カウンター（128 B パディング付き）を `Atomic` 化し、`MMIOStatistics` 無効時のロック取得、毎 exit の重複 `HV_REG_PC` 読み出し、エラー時専用の `exitReasonName` 文字列化を撤去。さらに PCIe MMIO ウィンドウ判定を先頭へ移した（51〜102 倍高速化）。
- **スレッド QoS と App Nap 抑止（`SecantMachineLifecycle` / `VirtioGPU3D` / `NVMeWorkerPool`）**: vCPU はホスト UI・DXMT（`USER_INTERACTIVE`）との競合を避けるため `QOS_CLASS_USER_INITIATED` から開始し、`GPU3DWorker` は `.userInteractive`、`NVMeWorkerPool` は `.userInitiated` を設定。VM 実行中は `ProcessInfo.beginActivity([.userInitiated, .latencyCritical])` で App Nap・タイマー統合を抑止する。
- **VirtIO-GPU 3D ホットパスのコピー・確保削減（`VirtioGPU` / `VirtioGPU3D` / `VirglRendererBackend`）**: コマンドチェーンの `.filter` 配列確保を除去し、`GPU3DBackend.submit3D` に可変バッファオーバーロードを追加して `VirglRendererBackend` の `SUBMIT_3D` 二重コピーを解消。`GPU3DWorker` も待機者がいる時のみ `condition.broadcast()` するよう変更（2.65 倍・p99 3.73 倍高速化）。
- **PCI BAR ルックアップのフラットキャッシュ（`PCIHostBridge`）**: 有効な BAR のみを保持するフラット配列 `activeBARs` と `OSAllocatedUnfairLock` を導入し、非 ECAM 判定をロック外へ出した（4 スレッド競合下でも +8.4% 改善）。
- **ストレージ I/O のゼロコピー・ゼロ確保（`VirtioFS` / `NVMeController`）**: `VirtioFS` の `FUSE_READ` / `FUSE_WRITE` をゲスト RAM への直接 `pread` / `pwrite` へ移行し 1 MiB 一時配列確保×3 を撤去（5.24 倍・p99 8.45 倍高速化）。`NVMeController` は `backingFileCalls` を `Atomic<Int>` 化し、`SubmissionEntry` の固定長値型 `CommandWords` 化・ゲスト RAM 直接読み出し・完了エントリのスタックタプル経由直接書き出しで毎コマンド 3 回の配列確保を除去（単体 -17.4%、4 ワーカー並列 -38.7%）。
- **DXMT → Metal 変換層最適化パッチ（`04`〜`08`）**: 実ゲーム（FFXIV: 黄金のレガシー 1280x720 StandardDesktop、Phase 1〜3 で `26.99 → 43.08 fps`、8 vCPU で `49.30 fps`）の GPU 変換層ボトルネックを削るため、`VirglRenderer` 25/25 合格および実測確認済みの以下 5 本を採用した（`04`/`05`/`07` は既定 OFF オプトイン、`06`/`08` は常時有効の純粋修正）。
  - `04-fast-math.patch`（`SECANT_DXMT_FAST_MATH=1` / `d3d11.fastMath`）: PS/CS で `!refactoringAllowed` 一括無効化をバイパスしつつ命令単位 `explicit_precise_mask` を維持し `nnan`/`ninf` 含む全 FMF を付与（VS/HS/DS/GS は Z-fighting 防止のため `nnan+ninf+afn+nsz` のみ）。8 vCPU で `49.30 → 49.88 fps`（3D 中央値 `47 → 49 fps`）。Visual QA で描画破綻なしを確認。
  - `05-defer-query-flush.patch` (v2, `SECANT_DXMT_DEFER_QUERY_FLUSH=1` / `d3d11.deferQueryFlush`): D3D11 クエリ `End()` ごとの `promote_flush` を遅延し、各クエリに `End()` 時点の `CurrentSeqId()` を記録して既コミットクエリ（`issued_seq < CurrentSeqId()`）の `GetData` フラッシュを完全スキップ（未コミットクエリの `DONOTFLUSH` ガードは閾値 `4`）。v1 で `49.88 → 51.02 fps`（Score `6,867`、`command_buffers` -25.2%・`submit_to_complete_us` -37.2%）、v2 で `skipped_committed = 5.37M` かつ前面表示 A/B でさらに `+2.36 fps`・`0.1% Low 48.18 fps`・`p99.9 20.76 ms`・最大 `109 fps`。
  - `06-constexpr-guid.patch`: `com_guid.hpp` の GUID パーサを `consteval`＋`static constexpr` 化し、`libdxmt-native.dylib` 内トップ（CPU 約 11%）だった実行時 GUID パースを `nm` 上 0 シンボルへ完全除去（前面表示 A/B で `+2.54 fps`、ロード `-1.99 s`）。
  - `07-empty-signal-defer.patch`（`SECANT_DXMT_COALESCE_EMPTY_SIGNAL=1` / `d3d11.coalesceEmptySignal`）: `Flush()` 直後の空チャンク `Signal()` で空 `MTLCommandBuffer` を発行せず、`CommandQueue` の完了順序保証キュー経由で `WaitForFinishThread` から `WMT::SharedEvent::signalValue()` を通知。空 CB `18,462〜18,921` 回削減（総 CB `-52.2%` vs 標準 DXMT）、同一負荷 A/B で `+0.59 fps`・`FrameTime max 39.2 ms`。
  - `08-clear-merge-arraylen.patch`: `dxmt_context.cpp` `(Clear, Render)` の `array_length` 比較を `std::max(1u, ...)` で正規化し、単一スライス配列 (`1`) と非配列 (`0`) 混在時の `ClearPass` 統合失敗を解消（同一負荷 A/B で `+1.01 fps`、3D 中央値 `+2.0 fps`）。

- **同梱への反映と 04/05/07 の既定有効化（2026-12-05、`eb87bc3` / `a03bb30`）**: `scripts/build-gpu-deps.sh` で DXMT を再ビルドし、`04`〜`08` を当てた `libdxmt-native.dylib` を `scripts/make-app.sh` で `Contents/Resources/gpu-deps` に同梱した。`04`/`05`/`07` はパッチ側では既定 OFF のままにし、Secant が `VirglRendererBackend.open` の冒頭で `DXMTTuningDefaults.apply()` により `SECANT_DXMT_FAST_MATH` / `SECANT_DXMT_DEFER_QUERY_FLUSH` / `SECANT_DXMT_COALESCE_EMPTY_SIGNAL` を `setenv(…, "1", 0)` で立てる。`virgl_render_server` は子プロセスなのでこれを継承する。利用者がすでに値を置いていれば（`0` や空文字を含む）上書きしないので、個別に切りたいときは `=0` を渡す。

## Alternatives considered

- **パッチ側で 04/05/07 の既定を ON に書き換える（不採用）**: DXMT の上流パッチを小さく保ち、A/B 計測で個別に切れる環境変数の経路を残すため、既定値は Secant 側で与えることにした。

- **表示駆動の `CVDisplayLink` / `CADisplayLink` 化（棄却）**: `RESOURCE_FLUSH` 駆動（取り込み待ち 9→1 ms）と逆向きとなり、入力→表示の遅延が平均半フレーム〜1 フレーム悪化するため採用しなかった。問題の本質は FLUSH 駆動のまま `.skipped` 分離と配送間引きで解消できた。
- **`USBTablet.bInterval` の短縮（棄却）**: `XHCIController` の `EndpointState.interval` はコンテキスト読み書きのみでポーリング間隔を強制しておらず、`dataReady` で即時 TRB 完了しているため効果ゼロと確認し棄却した。
- **`VirtioPCI.swift` の `apply(effects)` ロック外移動（棄却）**: `interruptLineActive` の状態遷移順と `interruptHandler` 配信順の一致を保証するため意図的にロック保持中で呼び出されている（`VirtioPCI.swift:1048-1058`）。ロック外へ移すと既存の並行割り込み順序テスト（`VirtioPCITests.swift:1271-1309`）が破綻するため棄却した。
- **`-Xswiftc -cross-module-optimization` のビルド適用（見送り）**: 交互 3 ラウンドの単一変数比較で、クリーンビルド時間が +12.9%（31.2 s → 35.2 s）増加する一方、主要ホットパスが `SecantCore` 内に閉じて標準 WMO が効いているため大半のベンチマークが ±5% の誤差範囲に留まった（`Control+MMIOStats` 4 vCPU で -0.4 ns/exit のみ）。費用対効果が見合わないため不採用とした。
- **vCPU スレッドの `QOS_CLASS_USER_INTERACTIVE` 昇格（棄却）**: 実ゲーム（FFXIV 6 vCPU）で単一変数計測した結果、`47.59 → 41.96 fps`（-5.63 fps、ロード `18.22 → 22.86 s`）と大幅悪化。`virgl_render_server`（DXMT encode/finish）や `WindowServer` とスケジューリング競合するため、`QOS_CLASS_USER_INITIATED` 維持を確定した。
- **複数ワーカー共有の `DXMT_SHADER_CACHE_PATH`（棄却）**: 24 個の `virgl_render_server` ワーカーが単一 SQLite WAL キャッシュへ同時アクセスしロック競合を起こし、`47.59 → 42.56 fps`（-5.03 fps）へ悪化したため不採用。
- **`virglrenderer` `03-resource-lookup-cache.patch`（見送り・削除）**: `NPT_TRANSPORT_RESOURCE_UNMAP` のミューテックス 5 回・ハッシュ探索 4 回を削減したが、実ゲーム計測では `47.59 → 47.69 fps`（+0.10 fps、誤差範囲）。`npt-ring` が 70% アイドルでボトルネックではなかったため削除した。
- **`05-defer-query-flush` v3（`DONOTFLUSH` 閾値 `4 → 256` ＋ `EventState::Stall` 無効化、棄却）**: `poll_flushes` は `21,381 → 11` まで激減したものの、未コミットクエリを最大 25.6 ms 遅延させた結果 FFXIV 側の同期待ちが発生し、同一負荷下比較でも閾値 `4`（`05v2`）が `K0..K49` `+4.46 fps`・ロード `-2.57 s`・`p99.9 27.4 vs 46.4 ms` と優位だったため棄却した。
- **`MTLCommandBuffer` の `retainedReferences = false`（保留）**: `profile-r1` で `objc_release` は 0.5% 未満と上積み余地が小さい一方、`ResourceInitializer`・`CAMetalDrawable`・`MTLD3D11Fence` の 3 箇所で寿命管理改修が必須となるため優先度を下げた。
- **`dataAbortLock` の RW ロック化（保留）**: バックグラウンド経路を含む 5 箇所で取得されており、実 VM 計測でフレーム時間 p99 への競合影響を確認し、全デバイスのロック／再入監査一覧を整備するまで着手しない。

## Constraints / Gotchas

- **`collect-licences.sh --check` の書き込み不具合（`b1e31ea` で修正）**: 以前は `copy_patches` が出力先を無視して常に `Packaging/Licenses` に書き込んでいた。そのため照合モードでチェックイン済みの側が書き換わり、パッチを追加すると `make-app.sh` が「Only in Packaging/Licenses/…/patches」で失敗していた。`scripts/patches/<name>` にパッチを足したら、`scripts/collect-licences.sh` を実行して `Packaging/Licenses/<name>/patches` の複製もコミットすること（LGPL の対応ソースとして同梱される）。

- **Swift Testing の並列実行による計測ノイズ**: `swift test -c release --filter "GamePerf"` をそのまま実行すると 4 スイート（8 スレッド全力スピンの `Control+MMIOStats` を含む）が同時実行され、4 P-core の Apple M4 上で他ベンチマークのレイテンシが 2〜3 倍に膨らむ。性能比較時は必ずスイート別に `--no-parallel` で分離実行すること。
- **Release テストビルドの `--build-tests` 制約**: `swift build -c release --build-tests` は testability を有効化せず `@testable import SecantTPM` 等で失敗する。Release テストの事前ビルドには `swift test -c release --list-tests` を使用する。
- **`PCIHostBridge` のマルチスレッド天井**: 4 スレッド同時 `mmioWrite` では `OSAllocatedUnfairLock` 自体のキャッシュライン競合（約 90 ns/op）が支配的になる。BAR 探索アルゴリズムをさらに詰めても 4 スレッド競合ベンチマークは大きく動かないため、必要なら不変スナップショット等ロックレス読み取り設計が必要。
- **`NVMeWorkerPool` のライフサイクル**: `stop()` メソッドを持たず `deinit` でワーカースレッドを終了する。テスト・ベンチマークでは全完了を待機してから `NVMeController` と `NVMeWorkerPool` をスコープ終了で解放すること。
