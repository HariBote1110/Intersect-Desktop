# ゲームパフォーマンス最適化 実測レポート（Phase 0〜3）

- 日付: 2026-12-04
- 関連計画書: [game-performance-optimization-plan.md](game-performance-optimization-plan.md)
- 関連判断ログ: [progress/game-performance-optimisation.md](../../progress/game-performance-optimisation.md)

## 目的 / 仮説

[game-performance-optimization-plan.md](game-performance-optimization-plan.md) で特定した VMM・表示・GPU 3D・ストレージ I/O ホットパスのボトルネックに対し、**実測ベースで効果がある最適化のみを採用し、効果のない変更・正しさを損なう変更は棄却する**ことを目的とする。

検証した主な仮説:
1. `SET_SCANOUT_BLOB` のテクスチャーハンドル再利用（LRU キャッシュ）により、スワップチェーン切替時の毎フレーム再生成・破棄が消え処理時間が短縮する。
2. `FramePump` の同解像度メインスレッド配送省略と、`MetalScanoutPresenter` の drawable 一時枯渇時スキップ（`.skipped`）により、FLUSH 駆動の低遅延を維持したまま CPU フォールバック誤爆（2.5 ms 超のスパイク）を撲滅できる。
3. `Control` / `MMIOStatistics`（無効時）のロックフリー化と VM exit の冗長処理削減により、マルチ vCPU の毎 exit オーバーヘッドが大幅に低下する。
4. `VirtioGPU` / `VirtioGPU3D` / `VirglRendererBackend` の `.filter` 配列確保除去・`SUBMIT_3D` 単一コピー化・`GPU3DWorker` の不要 `broadcast` 削減により、`SUBMIT_3D` バッチ処理が高速化する。
5. `PCIHostBridge` の有効 BAR フラットキャッシュと `OSAllocatedUnfairLock` により BAR MMIO ルックアップが高速化する。
6. `VirtioFS` のゲスト RAM 直接 `pread` / `pwrite` ゼロコピー化により 1 MiB 読み込みレイテンシが大幅に短縮する。
7. `NVMeController` の `SubmissionEntry` 固定長値型化・ゲスト RAM 直接読み出し・完了エントリのスタック経由直接書き出しにより、I/O コマンド単体および 4 ワーカー並列スループットが向上する。
8. `-Xswiftc -cross-module-optimization`（項目 6-4）によりモジュール境界を跨ぐホットパスが高速化する。
9. （事前調査）`USBTablet.bInterval` 短縮（項目 6-3）および `VirtioPCI.apply(effects)` のロック外移動（項目 4-4）に実益・安全性があるか確認する。

## 環境

- マシン / CPU: Apple M4（10 コア: P-core 4 + E-core 6）
- OS: macOS 26.6.2 (`Build 25G83`)
- ツールチェイン: `swift-driver version: 1.148.6` / `Apple Swift version 6.3.2 (swiftlang-6.3.2.1.108 clang-2100.1.1.101)` / `Target: arm64-apple-macosx26.0`
- 3D 依存ライブラリ (`SECANT_TEST_GPU_DEPS`): `"$PWD/build/Intersect Desktop.app/Contents/Resources/gpu-deps"`
- 対象コミット範囲:
  - Phase 0 ベースライン: `40781be`
  - Phase 1〜3-3 完了時点: `9a8028f`
  - NVMe ベンチマーク追加: `0c2c5aa`
  - NVMe 値型化・直接書き出し完了: `a1cd67c`
- 制約事項: 検証用 Windows ゲストイメージ（`vmm_research/external/`）は Unraid へ退避済み（`vmm_research/external.MOVED.txt`）のため、本レポートの定量計測はホスト側の Release ベンチマーク 4 スイート（11 テスト）とユニットテストによる。実 VM 計測（`--trace-latency` / 実ゲーム p99）は未検証事項として残す。

## 手順

### 1. 分離 Release ベンチマーク（3 試行中央値）

Swift Testing の既定並列実行では 4 スイート（特に 8 スレッドで 4 P-core を飽和させる `Control+MMIOStats`）が同時に走り、他スイートのレイテンシに CPU 競合ノイズが乗ることを確認したため、各スイートを `--no-parallel` で完全直列・分離実行した。

```bash
for suite in GamePerfCoreBenchmark GamePerfDisplayBenchmark GamePerfMachineBenchmark GamePerfVirglBenchmark; do
  SECANT_TEST_GPU_DEPS="$PWD/build/Intersect Desktop.app/Contents/Resources/gpu-deps" \
    swift test -c release --skip-build --no-parallel --filter "$suite"
done
```

- ベンチマーク定義ファイル（いずれも `#if !DEBUG`）:
  - `Tests/SecantCoreTests/GamePerfCoreBenchmarkTests.swift`
  - `Tests/SecantDisplayTests/GamePerfDisplayBenchmarkTests.swift`
  - `Tests/SecantMachineTests/GamePerfMachineBenchmarkTests.swift`
  - `Tests/SecantVirglTests/GamePerfVirglBenchmarkTests.swift`

### 2. `-Xswiftc -cross-module-optimization` 単一変数比較実験（`a1cd67c`）

既存 `.build` に影響しないよう別 `--scratch-path`（`/tmp/secant-cmo-exp-off` / `/tmp/secant-cmo-exp-on`）を使用。

1. クリーン `--product secant` ビルド時間（`/usr/bin/time -p`）とバイナリサイズ（`stat -f%z`）を計測。
2. `swift test -c release [--Xswiftc -cross-module-optimization] --list-tests` で Release テストバンドルを構築。
3. 3 ラウンド交互（OFF → ON × 3）で上記 4 スイートの `--skip-build --no-parallel` を実行し中央値を比較。

### 3. 回帰テスト

```bash
SECANT_TEST_GPU_DEPS="$PWD/build/Intersect Desktop.app/Contents/Resources/gpu-deps" swift test
```

## 結果

### 1. Phase 0 ベースライン (`40781be`) vs Phase 1〜3-3 (`9a8028f`, 分離 3 試行中央値)

| ベンチマーク項目 | 対象フェーズ・コミット | Phase 0 (`40781be`) | `9a8028f` 分離中央値 (3 試行) | 変化 |
| :--- | :--- | :--- | :--- | :--- |
| `SET_SCANOUT_BLOB same-res x500` | Phase 1-1 (`9d74ae1`) | p50 `14.00 us` / p99 `39.12 us` / total `7.89 ms` (取得 500) | p50 `3.79 us` / p99 `8.79 us` / total `2.08 ms` (取得 1) | **p50 3.69x / p99 4.45x / 取得 500→1** |
| `SET_SCANOUT_BLOB 3-buf swapchain x600` | Phase 1-1 (`9d74ae1`) | p50 `13.58 us` / p99 `36.88 us` / total `8.75 ms` (取得 600, 解放 599) | p50 `4.00 us` / p99 `13.38 us` / total `2.47 ms` (取得 2, 解放 0) | **p50 3.40x / 合計 3.54x / 解放 599→0** |
| `FramePump FLUSH->present (500 frames)` | Phase 1-2a/b (`c39ffbe`, `26b7076`) | p50 `11.42 us` / p99 `39.08 us` / total `6.55 ms` (配送 500) | p50 `2.75 us` / p99 `5.92 us` / total `1.59 ms` (配送 1) | **p50 4.15x / p99 6.60x / 配送 500→1** |
| `FramePump no-drawable tick 1080p x30` | Phase 1-2b (`26b7076`) | p50 `745.04 us` / p99 `2541.17 us` / total `23.29 ms` (fallback 30) | p50 `0.12 us` / p99 `0.75 us` / total `0.00 ms` (fallback 0) | **約 6,200x / 2.5 ms スパイク消滅** |
| `Control+MMIOStats(off) 4 vCPUs` | Phase 1-3 (`f4ed5d6`) | `173.0 ns/exit` (`5.78 M/s`, total `138.42 ms`) | `3.4 ns/exit` (`297.98 M/s`, total `2.68 ms`) | **50.9x 高速化 (-98.0%)** |
| `Control+MMIOStats(off) 8 vCPUs` | Phase 1-3 (`f4ed5d6`) | `213.6 ns/exit` (`4.68 M/s`, total `341.79 ms`) | `2.1 ns/exit` (`478.05 M/s`, total `3.35 ms`) | **101.7x 高速化 (-99.0%)** |
| `SUBMIT_3D 4KiB x32 batch (x100)` | Phase 2-2 (`77e1d85`) | p50 `32.79 us` / p99 `81.25 us` / total `3.41 ms` | p50 `12.38 us` / p99 `21.79 us` / total `1.25 ms` | **p50 2.65x / p99 3.73x / 合計 2.73x** |
| `VirtioFS FUSE_READ 1 MiB x100` | Phase 3-2 (`cb49175`) | p50 `127.79 us` / p99 `466.17 us` / total `17.12 ms` | p50 `24.38 us` / p99 `55.17 us` / total `2.58 ms` | **p50 5.24x / p99 8.45x / 合計 6.64x** |
| `PCIHostBridge mmioWrite slot4` (4T×100k) | Phase 3-1 (`eb5046c`) | `102.5 ns/op` (`9.75 Mops/s`, total `41.01 ms`) | `94.6 ns/op` (`10.57 Mops/s`, total `37.83 ms`) | **+8.4% (-7.7%)**（※ロック競合支配） |
| `real virgl scanoutTexture(2D) x1000` | 回帰確認 | p50 `0.00 us` / p99 `0.04 us` / total `0.02 ms` | p50 `0.00 us` / p99 `0.04 us` / total `0.02 ms` | 回帰なし |
| `dataAbortLock 4x2us MMIO wait` | 参考値（未変更） | p50 `0.04 us` / p99 `150.17 us` / max `5460.12 us` | p50 `0.04 us` / p99 `131.54 us` / max `2638.38 us` | 参考値（保留中） |

※ 参考: 並列実行（`--no-parallel` なし、`9a8028f` 3 試行中央値）では `SET_SCANOUT_BLOB` が `9.58 / 10.12 us`、`FramePump` が `8.08 us`、`SUBMIT_3D` が `21.04 us` と悪化して見えたが、`--no-parallel` 分離実行により完全に並列ベンチマーク同士の P-core 競合ノイズであったと確認された。

※ Phase 2-1（`fe60108`: vCPU への `QOS_CLASS_USER_INITIATED`、`GPU3DWorker` への `.userInteractive`、`NVMeWorkerPool` への `.userInitiated`、`ProcessInfo.beginActivity([.userInitiated, .latencyCritical])`）はユニットテスト（`c0059f9`）で実スレッドの `qos_class_self()` を検証済み。

### 2. NVMe コマンド処理・完了書き出しのヒープ確保除去（`0c2c5aa` → `a1cd67c`, 分離 3 試行中央値）

| ベンチマーク項目 | 指標 | ベースライン (`0c2c5aa`) | 最適化後 (`a1cd67c`) | 変化 |
| :--- | :--- | ---: | ---: | ---: |
| `NVMe 4KiB inline read x2000` | p50 | `1.21 us` (1.21 / 1.21 / 1.21) | `1.00 us` (1.00 / 1.00 / 1.04) | **-17.4% (1.21x)** |
| `NVMe 4KiB inline read x2000` | p95 | `1.50 us` | `1.29 us` | **-14.0%** |
| `NVMe 4KiB inline read x2000` | total | `2.53 ms` | `2.11 ms` | **-16.6%** |
| `NVMe 4KiB x32 batch (4w, x100)` | p50 | `99.12 us` (99.12 / 73.21 / 114.04) | `60.75 us` (60.75 / 52.21 / 75.54) | **-38.7% (1.63x)** |
| `NVMe 4KiB x32 batch (4w, x100)` | p95 | `158.62 us` | `82.08 us` | **-48.2%** |
| `NVMe 4KiB x32 batch (4w, x100)` | total | `10.34 ms` | `6.16 ms` | **-40.4%** |

4 ワーカー並列実行時の方が改善幅が大きい（-40.4%）のは、毎コマンド 3 回の配列確保・解放に伴うグローバルアロケータ競合も併せて解消されたため。

### 3. `-Xswiftc -cross-module-optimization` 単一変数比較（`a1cd67c`, 交互 3 ラウンド分離中央値）

#### ビルド時間・バイナリサイズ（`--product secant` クリーンビルド）

| 指標 | CMO なし | CMO あり | 差分 |
| :--- | ---: | ---: | ---: |
| `time -p` real | `31.17 s` (SwiftPM `30.37 s`) | `35.20 s` (SwiftPM `34.57 s`) | **`+4.03 s` (+12.9%)** |
| `time -p` user | `43.19 s` | `46.75 s` | `+3.56 s` (+8.2%) |
| バイナリサイズ (`secant`) | `7,482,488 B` | `7,519,416 B` | `+36,928 B` (+0.49%) |
| 新規コンパイラ警告 | 0 | 0 | 変化なし |

#### 実行時ベンチマーク（交互 3 ラウンド中央値）

| ベンチマーク項目 | 指標 | CMO なし中央値 | CMO あり中央値 | 変化 |
| :--- | :--- | ---: | ---: | ---: |
| `SET_SCANOUT_BLOB same-res x500` | p50 | `4.33 us` | `4.21 us` | `-2.8%`（誤差内） |
| `SET_SCANOUT_BLOB 3-buf swapchain x600` | p50 | `4.12 us` | `4.25 us` | `+3.2%`（誤差内） |
| `SUBMIT_3D 4KiB x32 batch (x100)` | p50 | `12.62 us` | `12.21 us` | `-3.3%`（誤差内） |
| `PCIHostBridge mmioWrite slot4` | ns/op | `86.2 ns/op` (167.5/86.2/81.7) | `154.0 ns/op` (191.9/154.0/87.3) | bimodal ばらつき大（改善なし） |
| `VirtioFS FUSE_READ 1 MiB x100` | p50 | `27.00 us` | `26.62 us` | `-1.4%`（誤差内） |
| `NVMe 4KiB inline read x2000` | p50 | `1.04 us` | `1.08 us` | `+3.9%`（誤差内） |
| `NVMe 4KiB x32 batch (4w, x100)` | p50 | `66.00 us` | `62.83 us` | `-4.8%`（誤差内） |
| `FramePump FLUSH->present (500 frames)` | p50 | `2.75 us` | `2.75 us` | `0.0%` |
| `FramePump no-drawable tick 1080p x30` | p50 | `0.12 us` | `0.12 us` | `0.0%` |
| `Control+MMIOStats(off) 4 vCPUs` | ns/exit | `2.5 ns/exit` (`404.22 M/s`) | `2.1 ns/exit` (`481.01 M/s`) | `-0.4 ns/exit` (-16.0%) |
| `Control+MMIOStats(off) 8 vCPUs` | ns/exit | `2.1 ns/exit` (`487.72 M/s`) | `2.0 ns/exit` (`502.62 M/s`) | `-0.1 ns/exit` (-4.8%) |

### 4. 全 Debug テストスイート最終回帰確認（`a1cd67c`）

- コマンド: `SECANT_TEST_GPU_DEPS="$PWD/build/Intersect Desktop.app/Contents/Resources/gpu-deps" swift test`
- 結果: 終了コード `0`、Swift Testing 2,615 テスト（277 スイート）通過・失敗 0 件（19.87 秒、`INTERSECT_WINDOWS_ISO` 未設定時の条件付き 1 件スキップ含む）。

## 結論

### 採用確定（すべて `main` へ TDD コミット済み・回帰なし）
- **Phase 1-1** (`9d74ae1`): `SET_SCANOUT_BLOB` 走査出力テクスチャーハンドルキャッシュ（LRU 最大 8 件）→ 3.4〜3.7 倍高速化・解放 599→0。
- **Phase 1-2a/b** (`c39ffbe`, `26b7076`): `FramePump` 同解像度配送省略＋drawable 一時枯渇時スキップ（`.skipped`）→ FLUSH 駆動を維持しつつ 4.1 倍高速化・2.5 ms スパイク完全消滅。
- **Phase 1-3** (`f4ed5d6`): `Control` / `MMIOStatistics`（無効時）のロックフリー化＋VM exit 冗長処理削減・PCIe MMIO 先頭判定 → 4 vCPU で 51 倍・8 vCPU で 102 倍高速化。
- **Phase 2-1** (`fe60108`): vCPU (`USER_INITIATED`)・`GPU3DWorker` (`.userInteractive`)・`NVMeWorkerPool` (`.userInitiated`) の QoS 設定と `ProcessInfo.beginActivity` による App Nap 抑止。
- **Phase 2-2** (`77e1d85`): VirtIO-GPU 3D ホットパスの `.filter` 配列確保除去・`SUBMIT_3D` 単一コピー化・`GPU3DWorker` の不要 `broadcast` 削減 → `SUBMIT_3D` 2.65 倍（p99 3.73 倍）高速化。
- **Phase 3-1** (`eb5046c`): `PCIHostBridge` の有効 BAR フラットキャッシュ＋`OSAllocatedUnfairLock` → +8.4% 改善（4 スレッド競合下ではロック自体が支配的だが悪化なく維持）。
- **Phase 3-2** (`cb49175`): `VirtioFS` の `FUSE_READ` / `FUSE_WRITE` ゲスト RAM 直接 `pread` / `pwrite` ゼロコピー化 → 5.24 倍（p99 8.45 倍・合計 6.64 倍）高速化。
- **Phase 3-3** (`9a8028f`, `a1cd67c`): `NVMeController` の `backingFileCalls` Atomic 化＋`SubmissionEntry` 固定長値型化・完了エントリ直接書き出し → 単体 -17.4%、4 ワーカー並列バッチ -38.7%（total -40.4%）。

### 棄却済み / 見送り（根拠を記録し、再調査しない）
- **棄却済み — 項目 1 の `DisplayLink` 駆動変更**: FLUSH 駆動（取り込み待ち 9→1 ms）と逆行し表示遅延が平均半フレーム〜1 フレーム悪化するため不採用。FLUSH 駆動のまま `.skipped` と配送間引きで問題を解決済み。
- **棄却済み — 項目 6-3 `USBTablet.bInterval` 短縮**: `Sources/SecantCore/XHCIController.swift`（L125, 203, 212, 1273, 1352, 2622）は `EndpointState.interval` を保持するのみでポーリング間隔を強制しておらず、`dataReady` で即時 TRB 完了する（`ux-input-latency.md` でも HID 遅延 0.01 ms）。短縮しても効果ゼロのため棄却。
- **棄却済み — 項目 4-4 `VirtioPCI.swift` の `apply(effects)` ロック外移動**: `Sources/SecantCore/VirtioPCI.swift:1048-1058` に明記されている通り、割り込みライン状態変更と `interruptHandler` 配信の順序逆転を防ぐため意図的にロック内で実行している。ロック外へ移すと `Tests/SecantCoreTests/VirtioPCITests.swift:1271-1309` の並行割り込み順序テストが失敗するため棄却。
- **見送り（不採用）— 項目 6-4 `-Xswiftc -cross-module-optimization`**: クリーンビルド時間が +12.9% 増加する一方、主要ホットパスは `SecantCore` 内に閉じており標準 WMO が効いているため大半のベンチマークが誤差範囲（±5%）に留まった（`Control+MMIOStats` 4 vCPU で -0.4 ns/exit のみ）。現時点ではビルドスクリプトへ導入しない。

### 保留中
- **項目 4-3 `dataAbortLock` の RW ロック化**: 5 箇所（`Exceptions.swift:47`, `SecantMachineLifecycle.swift:295`, `SecantMachineBuild.swift:850, 895, 948`）で取得されている。実 VM 計測でフレーム時間 p99 への競合影響を確認し、全デバイスのロック／再入監査一覧を作成してから着手する。

## 次の一手 / 未検証事項

1. **実 Windows ゲスト（窓あり・複数 vCPU・並行 I/O）での検証**: `vmm_research/external/` の `win-e0` を戻した環境で、`--trace-latency`（入力→表示遅延の非回帰確認）、vCPU QoS の `USER_INITIATED` vs `USER_INTERACTIVE` 比較、および `dataAbortLock` 競合の実測を行う。
2. **未着手の中長期候補**: `NVMe` の `MDTS` 拡大（512 KiB → 1〜2 MiB）、`VirtioGPU` の `VIRTIO_F_EVENT_IDX` 対応、フルスクリーンクワッド描画による `framebufferOnly = true` 有効化、DXMT シェーダーキャッシュ／Venus 実ゲーム計測。
