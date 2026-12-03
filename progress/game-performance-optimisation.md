# ゲームパフォーマンス最適化の設計判断（Phase 0〜3）

- 日付: 2026-12-04
- 計測詳細: [vmm_research/notes/game-performance-benchmarks-2026-12-04.md](../vmm_research/notes/game-performance-benchmarks-2026-12-04.md)
- 全体計画書: [vmm_research/notes/game-performance-optimization-plan.md](../vmm_research/notes/game-performance-optimization-plan.md)

## Decision

実ゲームプレイ（ウィンドウ表示・マルチ vCPU・並行 I/O）のフレーム時間ばらつき（p99 / max）とスタッター削減を狙い、Phase 0 の Release ベンチマーク（`GamePerf` 4 スイート）で基準値を取ったうえで、実測で有意な改善が確認できた以下を採用した。

- **走査出力テクスチャーハンドルのキャッシュ（`VirtioGPU3D` / `VirglRendererBackend`）**: `(resourceID, layout)` をキーにした最大 8 件の LRU キャッシュを導入し、`RESOURCE_UNREF`・`reset`・レイアウト変更時のみ解放する。毎フレーム `SET_SCANOUT_BLOB` 発行時のハンドル再生成・破棄を排除（3.4〜3.7 倍高速化）。
- **FLUSH 駆動維持＋drawable 枯渇時スキップ（`MetalScanoutPresenter` / `DisplayWindow`）**: 提示結果を `.presented` / `.skipped` / `.unsupported` に分離し、`nextDrawable() == nil` の一時枯渇時に CPU 全画面コピー（GPU スレッド同期停止を伴う 2.5 ms 超のスパイク）へフォールバックしないようにした。加えて同解像度連続更新時の冗長なメインスレッド `deliver` を省略し、`CAMetalLayer` の静的設定再代入を除去（4.15 倍高速化・スパイク消滅）。
- **VM exit ホットパスのロックフリー化（`Control` / `MMIOStatistics` / `VCPU` / `Exceptions`）**: `shouldExit` / `isResetRequested` と vCPU 別出口カウンター（128 B パディング付き）を `Atomic` 化し、`MMIOStatistics` 無効時のロック取得、毎 exit の重複 `HV_REG_PC` 読み出し、エラー時専用の `exitReasonName` 文字列化を撤去。さらに PCIe MMIO ウィンドウ判定を先頭へ移した（51〜102 倍高速化）。
- **スレッド QoS と App Nap 抑止（`SecantMachineLifecycle` / `VirtioGPU3D` / `NVMeWorkerPool`）**: vCPU はホスト UI・DXMT（`USER_INTERACTIVE`）との競合を避けるため `QOS_CLASS_USER_INITIATED` から開始し、`GPU3DWorker` は `.userInteractive`、`NVMeWorkerPool` は `.userInitiated` を設定。VM 実行中は `ProcessInfo.beginActivity([.userInitiated, .latencyCritical])` で App Nap・タイマー統合を抑止する。
- **VirtIO-GPU 3D ホットパスのコピー・確保削減（`VirtioGPU` / `VirtioGPU3D` / `VirglRendererBackend`）**: コマンドチェーンの `.filter` 配列確保を除去し、`GPU3DBackend.submit3D` に可変バッファオーバーロードを追加して `VirglRendererBackend` の `SUBMIT_3D` 二重コピーを解消。`GPU3DWorker` も待機者がいる時のみ `condition.broadcast()` するよう変更（2.65 倍・p99 3.73 倍高速化）。
- **PCI BAR ルックアップのフラットキャッシュ（`PCIHostBridge`）**: 有効な BAR のみを保持するフラット配列 `activeBARs` と `OSAllocatedUnfairLock` を導入し、非 ECAM 判定をロック外へ出した（4 スレッド競合下でも +8.4% 改善）。
- **ストレージ I/O のゼロコピー・ゼロ確保（`VirtioFS` / `NVMeController`）**: `VirtioFS` の `FUSE_READ` / `FUSE_WRITE` をゲスト RAM への直接 `pread` / `pwrite` へ移行し 1 MiB 一時配列確保×3 を撤去（5.24 倍・p99 8.45 倍高速化）。`NVMeController` は `backingFileCalls` を `Atomic<Int>` 化し、`SubmissionEntry` の固定長値型 `CommandWords` 化・ゲスト RAM 直接読み出し・完了エントリのスタックタプル経由直接書き出しで毎コマンド 3 回の配列確保を除去（単体 -17.4%、4 ワーカー並列 -38.7%）。

## Alternatives considered

- **表示駆動の `CVDisplayLink` / `CADisplayLink` 化（棄却）**: `RESOURCE_FLUSH` 駆動（取り込み待ち 9→1 ms）と逆向きとなり、入力→表示の遅延が平均半フレーム〜1 フレーム悪化するため採用しなかった。問題の本質は FLUSH 駆動のまま `.skipped` 分離と配送間引きで解消できた。
- **`USBTablet.bInterval` の短縮（棄却）**: `XHCIController` の `EndpointState.interval` はコンテキスト読み書きのみでポーリング間隔を強制しておらず、`dataReady` で即時 TRB 完了しているため効果ゼロと確認し棄却した。
- **`VirtioPCI.swift` の `apply(effects)` ロック外移動（棄却）**: `interruptLineActive` の状態遷移順と `interruptHandler` 配信順の一致を保証するため意図的にロック保持中で呼び出されている（`VirtioPCI.swift:1048-1058`）。ロック外へ移すと既存の並行割り込み順序テスト（`VirtioPCITests.swift:1271-1309`）が破綻するため棄却した。
- **`-Xswiftc -cross-module-optimization` のビルド適用（見送り）**: 交互 3 ラウンドの単一変数比較で、クリーンビルド時間が +12.9%（31.2 s → 35.2 s）増加する一方、主要ホットパスが `SecantCore` 内に閉じて標準 WMO が効いているため大半のベンチマークが ±5% の誤差範囲に留まった（`Control+MMIOStats` 4 vCPU で -0.4 ns/exit のみ）。費用対効果が見合わないため不採用とした。
- **`dataAbortLock` の RW ロック化（保留）**: バックグラウンド経路を含む 5 箇所で取得されており、実 VM 計測でフレーム時間 p99 への競合影響を確認し、全デバイスのロック／再入監査一覧を整備するまで着手しない。

## Constraints / Gotchas

- **Swift Testing の並列実行による計測ノイズ**: `swift test -c release --filter "GamePerf"` をそのまま実行すると 4 スイート（8 スレッド全力スピンの `Control+MMIOStats` を含む）が同時実行され、4 P-core の Apple M4 上で他ベンチマークのレイテンシが 2〜3 倍に膨らむ。性能比較時は必ずスイート別に `--no-parallel` で分離実行すること。
- **Release テストビルドの `--build-tests` 制約**: `swift build -c release --build-tests` は testability を有効化せず `@testable import SecantTPM` 等で失敗する。Release テストの事前ビルドには `swift test -c release --list-tests` を使用する。
- **`PCIHostBridge` のマルチスレッド天井**: 4 スレッド同時 `mmioWrite` では `OSAllocatedUnfairLock` 自体のキャッシュライン競合（約 90 ns/op）が支配的になる。BAR 探索アルゴリズムをさらに詰めても 4 スレッド競合ベンチマークは大きく動かないため、必要なら不変スナップショット等ロックレス読み取り設計が必要。
- **`NVMeWorkerPool` のライフサイクル**: `stop()` メソッドを持たず `deinit` でワーカースレッドを終了する。テスト・ベンチマークでは全完了を待機してから `NVMeController` と `NVMeWorkerPool` をスコープ終了で解放すること。
