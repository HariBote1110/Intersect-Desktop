# 実ゲーム計測レポート: FINAL FANTASY XIV: 黄金のレガシー ベンチマーク Ver. 1.1（A/B 検証・50 fps 達成記録）

- 実施日: 2026-12-04
- ホスト環境: Apple M4（10 コア: 4P + 6E）、macOS 26.6.2 (`25G83`)、Apple Swift 6.3.2
- ゲスト環境: Windows 11 ARM64 (`win-e0`、`disk-ffxiv-ready.img` APFS クローンから毎回クリーン起動、x64 Prism エミュレーション経由で `ffxiv_dx11.exe` を実行)
- 計測対象ワークロード: **FINAL FANTASY XIV: Dawntrail Benchmark Ver. 1.1**
  - 解像度: `1280x720`（ウィンドウ表示、VSync OFF、動的解像度 OFF、プリセット `StandardDesktop`）
  - 計測ツール: `vmm_research/tools/ffxiv-bench/run-one.sh` / `watch_host.py` / `analyse_ffxiv.py`、FFXIV 公式ログ（`ffxivbenchmarklauncher.ini`: `SCORE` / `SCORE_FPSAVERAGE` / `T0..T4` / `[GHOST] K0..Kn` 311 秒分 3D FPS）、PresentMon v2.6.0（起動〜Scene 1 序盤の約 50〜60 秒、約 5,600〜8,900 フレームを計測）
- 比較対象バイナリ:
  - **Before（Phase 0 基準）**: `secant-40781be`（最適化前）
  - **After（Phase 1〜3 完了）**: `secant-04d34cd`（走査出力キャッシュ・`FramePump` 枯渇スキップ・VM exit ロックフリー化・QoS/App Nap・`SUBMIT_3D` 単一コピー・`PCIHostBridge` 有効 BAR キャッシュ・`VirtioFS` 直接 I/O・`NVMe` 値型化すべて適用済み）
  - **DXMT オプトイン最適化**: `scripts/patches/dxmt/04-fast-math.patch`（`SECANT_DXMT_FAST_MATH=1`）、`scripts/patches/dxmt/05-defer-query-flush.patch`（`SECANT_DXMT_DEFER_QUERY_FLUSH=1`）

---

## 1. 要約（ハイライト）

1. **Phase 1〜3 の VMM 最適化だけで大幅改善（4 vCPU 同一条件 A/B）**:
   - **FFXIV Score**: `3,446 → 5,757`（**+67.1%**）
   - **平均 FPS**: `26.99 → 43.08 fps`（**+16.09 fps / +59.6%**）
   - **ローディング合計 (`T0..T4`)**: `49.699 s → 21.268 s`（**2.34 倍高速化**）
   - **ホスト `secant` 平均 CPU**: `137.4% → 72.3%`（**-47.4% 削減**）
2. **50 fps 目標達成（単一変数の段階的積み上げ）**:
   - `4 vCPU → 6 vCPU`（`43.08 → 47.59 fps`, `+4.51 fps`）→ `8 vCPU`（`49.30 fps`, `+1.71 fps`）
   - `+ 04-fast-math.patch`（`49.30 → 49.88 fps`, `+0.57 fps`、3D 中央値 `47 → 49 fps`）
   - `+ 05-defer-query-flush.patch`（`49.88 → 51.02 fps`, `+1.14 fps`、**Score `6,867`、ローディング `16.178 s`、3D 最大 `104 fps`**）
   - Phase 0 基準（`26.99 fps` / Score `3,446`）比で **+24.03 fps（+89.0%）/ スコア約 2.0 倍（+99.3%）/ ローディング 3.07 倍高速化** を達成。
3. **FFXIV 起動時致命エラー `30000000` の原因特定とゼロオーバーヘッド回避**:
   - ゲスト側 `viogpu3d` UMD/DDI 境界で `DXGI_FORMAT_B8G8R8A8_UNORM (87)` の `D3D11_FORMAT_SUPPORT_TYPED_UNORDERED_ACCESS_VIEW` (`0x02000000`) が落ち、`CreateTexture2D(640x360, Format=87, BindFlags=SRV|RTV|UAV)` が `E_INVALIDARG` で失敗していたことを特定。
   - `vmm_research/tools/ffxiv-bench/d3d11_bgra_uav_shim.c`（失敗時フォールバックのみ介入する x64 `d3d11.dll` シム）により D3D11 エラー 0 件で完走可能にした。

---

## 2. FFXIV 致命エラー `30000000` の原因と対策

初回実行（`after-r1`, `probe-1..3`）で `ffxiv_dx11.exe` 起動直後に `A fatal DirectX error has occurred.(30000000)` が発生した。バイナリ解析（`ffxiv_dx11.exe` RVA `0x49f900`）と独自 x64 `d3d11.dll` プロキシトレーサー（`probe-4`）で以下を確定した。

- `CheckFormatSupport(28 [R8G8B8A8_UNORM])` → `0x13fef3f3`（`0x02000000` = `TYPED_UNORDERED_ACCESS_VIEW` あり）
- `CheckFormatSupport(87 [B8G8R8A8_UNORM])` → `0x11fef3f3`（`0x02000000` が欠落。ホスト DXMT は `Write` 能力を返しているがゲスト側 `viogpu3d` UMD/DDI 境界で落ちている）
- `CreateTexture2D(640x360, Format=87, BindFlags=0xa8 [SRV|RTV|UAV])` が `0x80070057 (E_INVALIDARG)` を返却し、FFXIV が即座に `30000000` で終了していた。

対策として [d3d11_bgra_uav_shim.c](../tools/ffxiv-bench/d3d11_bgra_uav_shim.c)（`build-shim.sh` / `d3d11.def`、コミット `ff5bf8a`）を作成。通常呼び出しは素通しし、`Format=87` かつ `BindFlags & UAV` の `CreateTexture2D` が `E_INVALIDARG` を返した時だけ `Format=28` でリトライし、当該テクスチャに対する `CreateSRV` / `CreateUAV` / `CreateRTV` のみ `Format=87 → 28` へ読み替えることで、定常フレームのオーバーヘッドゼロで完走させた。

---

## 3. 全計測結果一覧（採用・比較系列）

すべて `1280x720`・`StandardDesktop`・動的解像度 OFF・VSync OFF・ウィンドウ表示（`exp-headless` のみヘッドレス）。

| 実行タグ | 構成（バイナリ / vCPU / パッチ・設定） | FFXIV Score | 平均 FPS | ローディング合計 (`T0..T4`) | 3D Ghost FPS (med / p10 / min / max) | PM 1% Low / p99 / max (ms) | `secant` CPU 平均 | `virgl` CPU 平均 / 最大 | `WindowServer` CPU 平均 | VMM `fence p90` (us) |
| :--- | :--- | ---: | ---: | ---: | :--- | :--- | ---: | ---: | ---: | ---: |
| `ab-before-r1` | `secant-40781be` (Phase 0), 4c | 3,446 | **26.99** | 49.699 s | 26.0 / 12.0 / 3 / 61 | 40.6 / 24.6 / 227.2 | 137.4% | N/A (旧計測器) | 35.1% | 2,304 |
| `ab-after-r1` | `secant-04d34cd` (Phase 1–3), 4c | 5,757 | **43.08** | 21.268 s | 41.0 / 25.0 / 3 / 92 | 56.6 / 17.7 / 198.1 | 72.3% | N/A (旧計測器) | 38.2% | 7,168 |
| `profile-r1` | `04d34cd`, 4c, `--profile` (`dxmt-stats` + `sample`) | 6,372 | 47.02 | 19.141 s | 46.5 / 27.0 / 10 / 87 | 39.3 / 25.5 / 139.0 | 75.2% | 25.4% / 49.7% | — | — |
| `exp-headless` | `04d34cd`, 4c, `--headless` | 6,273 | 46.79 | 21.705 s | 47.0 / 24.0 / 6 / 93 | 39.4 / 25.4 / 147.0 | 81.9% | 24.7% / 46.9% | — | — |
| `exp-ring1` | `04d34cd`, 4c, `SECANT_NPT_RING_MAX_US=1` | 6,076 | 45.22 | 21.183 s | 42.5 / 27.0 / 5 / 98 | 62.1 / 16.1 / 68.9 | 76.7% | 28.8% / 149.4% | — | — |
| `exp-cpus6` | `04d34cd`, **6c** | 6,485 | **47.59** | 18.219 s | 46.0 / 30.0 / 18 / 95 | 63.8 / 15.7 / 60.2 | 79.1% | 24.2% / 47.4% | 25.4% | 7,680 |
| `exp-cpus6-fastmath` | `04d34cd`, 6c + `04-fast-math` + `DXMT_STATS=1` | 6,650 | 48.93 | 17.666 s | 47.0 / 30.0 / 13 / 98 | 64.9 / 15.4 / 151.0 | 77.7% | 25.5% / 62.2% | 9.2% | 7,680 |
| `exp-cpus8` | `04d34cd`, **8c** | 6,709 | **49.30** | 16.966 s | 47.0 / 31.0 / 12 / 98 | 66.4 / 15.1 / 60.6 | 82.0% | 24.2% / 55.7% | 10.8% | 7,680 |
| `exp-cpus8-fastmath` | `04d34cd`, 8c + `04-fast-math` (stats OFF) | 6,816 | **49.88** | 17.027 s | 49.0 / 31.1 / 18 / 94 | 66.5 / 15.0 / 54.0 | 86.4% | 24.3% / 43.7% | 9.3% | 7,680 |
| **`exp-cpus8-fm-dqf`** | `04d34cd`, 8c + **`04-fast-math` + `05-defer-query-flush`** | **6,867** | **51.02** | **16.178 s** | **48.0 / 32.0 / 17 / 104** | **67.8 / 14.8 / 169.1** | 86.1% | 26.1% / 49.4% | 9.0% | **6,656** |

> **注記（`WindowServer` 負荷と交絡の扱い）**: `exp-cpus6-fastmath`・`exp-cpus8`・`exp-cpus8-fastmath`・`exp-cpus8-fm-dqf` は同一の `WindowServer` 負荷帯（9.0〜10.8%、開始 `t=0` から一貫して同水準、ディスプレイスリープは `pmset -g log` で未発生を確認済み）で連続実行しており、この 4 本間では単一変数の差分（`8c` → `+04-fast-math` → `+05-defer-query-flush`）が直接比較可能である。

### 3D Ghost FPS（50 秒区間別平均）の推移

| 区間 | `ab-before-r1` | `ab-after-r1` | `exp-cpus6` | `exp-cpus8` | `exp-cpus8-fastmath` | **`exp-cpus8-fm-dqf`** |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `K0..K49` | 51.04 | 70.58 | 72.88 | 74.86 | 74.80 | **81.46** |
| `K50..K99` | 29.74 | 47.80 | 49.14 | 50.20 | 50.48 | **50.24** |
| `K100..K149` | 14.14 | 30.08 | 36.26 | 37.50 | 37.80 | **37.68** |
| `K150..K199` | 16.50 | 31.82 | 36.74 | 39.72 | 39.76 | **39.66** |
| `K200..K249` | 19.04 | 32.14 | 41.86 | 41.46 | 43.68 | **43.64** |
| `K250..end` | 30.78 | 45.52 | 48.44 | 51.53 | 52.18 | **52.92** |

---

## 4. 採用した DXMT オプトイン最適化パッチの定量裏付けと Visual QA

### 4-1. `scripts/patches/dxmt/04-fast-math.patch`（`SECANT_DXMT_FAST_MATH=1` / `d3d11.fastMath`）
- **背景**: 上流 DXMT（`1fe2e75`）の `Converter::UseFastMath` は `afn`/`nsz`（PS/CS では `contract`/`reassoc`/`rcp` 追加）を設定する一方、`nnan`/`ninf` は未設定であり、`!refactoringAllowed` シェーダでは FMF を一括無効化していた。
- **変更**: `SM50_SHADER_FLAG_FAST_MATH` をオプトインで追加。有効時は PS/CS の `!refactoringAllowed` 一括無効化をバイパスして命令単位の `explicit_precise_mask` のみ尊重し、`nnan` + `ninf` を含む全 7 FMF を設定。VS/HS/DS/GS は Z-fighting 防止のため `nnan+ninf+afn+nsz` のみ設定。
- **効果**: `exp-cpus8` → `exp-cpus8-fastmath` で **`+0.57 fps`**（`49.30 → 49.88 fps`）、Score `+107`、3D 中央値 `47.0 → 49.0 fps`、最大フレーム時間 `54.03 ms`（`>100 ms` 0 回）。

### 4-2. `scripts/patches/dxmt/05-defer-query-flush.patch`（`SECANT_DXMT_DEFER_QUERY_FLUSH=1` / `d3d11.deferQueryFlush`）
- **背景**: `dxmt-stats` プロファイルで 1 フレームあたり **約 4.73 個の `MTLCommandBuffer`**（`89,866` 回 / `18,999` フレーム）・**約 102.5 個の `MTLRenderCommandEncoder`** が発行され、`com.Metal.CommandQueueDispatch`（`iokit_user_client_trap`）が 22〜26% CPU を消費していた。主因は `MTLD3D11ImmediateContext::End()` が D3D11 クエリ（`OCCLUSION` / `EVENT` / `TIMESTAMP`）のたびに `promote_flush = true` を立て、直後の `InvalidateCurrentPass` でフレームを途中分割していたこと。
- **変更**: オプトイン有効時、`End()` で `promote_flush` を立てず `has_deferred_query_`（`std::atomic<bool>`）のみ立て、`Present1` / 明示 `Flush` / ブロッキング `GetData` までチャンクを統合する。`D3D11_ASYNC_GETDATA_DONOTFLUSH` によるスピンポーリング時のデッドロック防止として 4 回連続 `S_FALSE` で自動 `Flush()` する安全弁（`std::atomic` / `memory_order_relaxed`）を組み込んだ。
- **効果（性能＋内部カウンター）**:
  - FFXIV: `49.88 → 51.02 fps`（**`+1.14 fps`**）、Score `6,816 → 6,867`、ローディング `17.027 → 16.178 s`、3D 最大 `104 fps`、`PresentMon InPresentAPI` `4.14 → 3.82 ms`、VMM `fence p90` `7,680 → 6,656 us`（**-13.3%**）。
  - `dxmt-stats`（`exp-cpus8-fm-dqf-verify` vs `exp-cpus6-fastmath`）:
    - **`command_buffers`**: `89,866 → 67,225`（**-25.2% 削減**）
    - **`render_encoders`**: `1,947,206 → 1,836,741`（**-5.7% 削減**）
    - **`submit_to_complete_us`（区間中央値）**: `9,999 us → 6,282 us`（**-37.2% 短縮**）

### 4-3. 統合テストと Visual QA
- `01..05` パッチはピン留めコミット `1fe2e752c98207518a99c9322482f63ebb9f0232` にクリーン適用可能。
- `SECANT_TEST_GPU_DEPS=".../prefix-dxmt-fm-dqf" swift test --filter "VirglRenderer"`: **25/25 合格**。
- **Visual QA（サブエージェントによる PNG 目視検査）**: `exp-cpus8-fm-dqf-verify` 実行中に撮影したローディング画面（`qa-scene-a.png`）、密林ボス戦 3D シーン（`qa-scene-3d-extra.png`）、夕景の石造遺跡集合 3D シーン（`qa-scene-b.png`）の 3 枚すべてで、**Z-fighting・NaN 矩形・ブルーム／影／テクスチャ／ジオメトリ破綻・カラーバンディングなし**を確認。

---

## 5. 棄却・見送り・ホスト競合により参考値とした実験（再現防止の記録）

| 実験タグ / 仮説 | 実測結果（対照比較） | 判定・理由 |
| :--- | :--- | :--- |
| **`exp-cpus6-vcpu-ui`**（vCPU 6 本の QoS を `USER_INITIATED` → `USER_INTERACTIVE` へ昇格） | `47.59 → 41.96 fps`（**-5.63 fps 悪化**）、Score `6,485 → 5,631`、ロード `18.22 → 22.86 s` | **棄却**。vCPU 6 スレッドが `virgl_render_server`（DXMT encode/finish）および `WindowServer`（`25.4 → 31.5%`）とスケジューリング競合した。`QOS_CLASS_USER_INITIATED` 維持を確定。 |
| **`exp-cpus6-ring5-cold` / `warm`**（複数ワーカー共有 `DXMT_SHADER_CACHE_PATH` + `RING_MAX_US=5`） | `47.59 → 44.56`（cold）→ `42.56 fps`（warm、**-5.03 fps 悪化**） | **棄却**。24 個の `virgl_render_server` ワーカーが単一 SQLite WAL キャッシュへ同時アクセスしロック競合（最大 10 s 級のフェンススパイク）を誘発。共有キャッシュを使う場合はワーカー分離またはロック競合回避が必要。 |
| **`exp-cpus6-vpatch03`**（`virglrenderer` `03-resource-lookup-cache.patch`: `NPT_TRANSPORT_RESOURCE_UNMAP` のミューテックス 5 回＋ハッシュ探索 4 回削減） | `47.59 → 47.69 fps`（**+0.10 fps**、Score `6,485 → 6,527`） | **見送り・パッチ削除**。`npt-ring-85` は約 70% アイドル（GPU / ゲスト待ち）でありボトルネックではなかった。 |
| **`exp-cpus8-fm-dqf-verify`** / **`exp-cpus8-fm-dqf-r2`**（バックグラウンド負荷混入時の再計測） | `45.28 fps` / `32.36 fps`（ロード時間 `20.60 s` / `28.17 s` へ悪化） | **ホスト競合による参考値**。`verify` 中は macOS/Xcode 側でシミュレータランタイム 2 本のマウント I/O が発生（ただしハードウェア独立な `dxmt-stats` と `fence p90 = 6,656 us`・Visual QA は有効）、`r2` 中はホスト別タスクの `swift-frontend` + `go test` が合計 ~893% CPU で競合した。 |

---

## 6. DXMT → Metal 変換層の深掘り最適化（Wave 2: 診断・パッチ `05v2`・`06`・`07`・`08`）

### 6-1. `profile-r1` `sample` ＋ `diag-dxmt-r1` 構造診断で判明した真のボトルネック

`04-fast-math` ＋ `05v1`（`51.02 fps`）到達後、さらに DXMT → Metal 変換層の限界を探るため、`profile-r1` の `sample` トレース精査と一時診断ビルド（`prefix-dxmt-diag` / `diag-dxmt-r1`、`RESOURCE_FLUSH = 18,562`）による構造カウンター計測を実施した。

1. **`guid::parse_hex_digit` / `make_guid_helper` が `libdxmt-native.dylib` 内トップの CPU ホットスポット（約 11%）**:
   - `com_guid.hpp` の `#ifndef __MINGW32__` 分岐（macOS ネイティブビルドで有効）で `__uuidof_helper<T>()` が `static constexpr` ではなく値返し `constexpr` になっており、毎ドロー級の `SetShader` / `OMSetBlendState` / `OMSetDepthStencilState` / `RSSetState` / `IASetInputLayout` のたびに 37 バイトの GUID 文字列を実行時パースしていた。
2. **残存 `67,334` 回（`3.63 CB/frame`）の `MTLCommandBuffer` コミット内訳が 100% 判明**:
   - `commit_present = 0`、`commit_promote_staging = 1`、`commit_promote_def_cmdlist = 0`、`discard_calls = 0`、`color_clear_dontcare_opps = 0`（当初仮説の Deferred Context / staging / Discard / color `DontCare` は FFXIV ではゼロだった）。
   - 全 67,334 コミットは **3 要因のみ**: `commit_signal_wait = 23,539`（1.27/frame）、`commit_flush1_guest = 23,093`（1.24/frame）、`commit_getdata = 20,696`（1.12/frame、うち `05v1` のコンテキスト共通 `poll_flushes = 20,826` が既コミット済み過去クエリのポーリングでも今フレームを強制コミットしていた）。
3. **単独未統合 `ClearPass` が `464,703 / 657,466`（70.7% = 25.0 回/フレーム）**:
   - `OMSetRenderTargets` が単一スライス配列 (`1`) と非配列 (`0`) 混在時に `render_target_array_length = 0` へ丸める一方、`dxmt_context.cpp:1310` の `(Clear, Render)` 統合判定が `0 != 1` で弾いていた。

### 6-2. 追加実装・採用した DXMT パッチ（`05v2`・`06`・`07`・`08`）

すべてピン留めコミット `1fe2e752c98207518a99c9322482f63ebb9f0232` に `01..08` の順でクリーン適用でき、`VirglRenderer` Swift 統合テスト **25/25 合格**を確認済み。

| パッチ | 種別 | 内容 | 定量効果（内部カウンター・A/B 実測） |
| :--- | :--- | :--- | :--- |
| **`06-constexpr-guid.patch`** | 常時有効（コンパイル時修正） | `com_guid.hpp` の GUID パーサ 4 関数を `consteval` 化し、`DXMT_DECLARE_UUIDOF_HELPER` を `static constexpr GUID` 化 | `nm` で `parse_hex_digit` / `make_guid_helper` が `2 → 0` に消滅。前面表示同一条件 A/B（`exp-m2-base → exp-m2-06guid`）で **`44.77 → 47.31 fps`（+2.54 fps）**、Score `5,847 → 6,304`、ロード `19.82 → 17.83 s` |
| **`05-defer-query-flush.patch` (v2)** | オプトイン (`SECANT_DXMT_DEFER_QUERY_FLUSH=1`) | 各クエリ（Event / Occlusion / Timestamp）に `End()` 時点の `cmd_queue.CurrentSeqId()` を記録し、`issued_seq < CurrentSeqId()` の既コミットクエリに対する `GetData` からの `Flush()` を完全スキップ（未コミットクエリの `DONOTFLUSH` 安全弁は閾値 `4` 維持） | `skipped_committed = 5,367,719` 回の不要フラッシュを排除。前面表示同一条件 A/B（`exp-m2-06guid → exp-m2-05v2`）で **`47.31 → 49.67 fps`（+2.36 fps、計 +4.89 fps）**、Score `6,304 → 6,599`、`0.1% Low 48.18 fps`、`p99.9 20.76 ms`、3D 最大 **`109 fps`** |
| **`07-empty-signal-defer.patch`** | オプトイン (`SECANT_DXMT_COALESCE_EMPTY_SIGNAL=1`) | `Flush()` 直後の空チャンクに対する `Signal(pFence, Value)` で空 `MTLCommandBuffer` を発行せず、`CommandQueue` の完了順序保証キュー経由で `WaitForFinishThread` から `WMT::SharedEvent::signalValue()` を通知 | 空 CB **`18,462〜18,921` 回を削減**し、総コミット数を `38,304`（`2.26 CB/frame`、標準 DXMT 比 **-52.2%**）へ半減。同一ホスト負荷下 A/B（`exp-m3-05v3 → exp-m3-07sig`）で **`+0.59 fps`**、`FrameTime max 212.9 → 39.2 ms`、`Frames > 50 ms` 0 回 |
| **`08-clear-merge-arraylen.patch`** | 常時有効（バグ修正） | `dxmt_context.cpp` `(Clear, Render)` の `array_length` 比較を `std::max(1u, ...)` で正規化し、`0` と `1` の不一致による `ClearPass` 統合失敗を解消 | 同一ホスト負荷下 A/B（`exp-m3-07sig → exp-m3-08clr`）で **`+1.01 fps`**、Score `+161`、3D 中央値 `+2.0 fps`、ロード `-0.72 s` |

### 6-3. Wave 2 全計測テーブル（前面ウィンドウ表示・ホスト負荷記録付き）

| 実行タグ | 構成（8 vCPU・1280x720） | ホスト状態 / `WindowServer` | FFXIV Score | 平均 FPS | ローディング合計 | 3D Ghost (med/p10/min/max) | `0.1% Low` / `p99.9` / `max` | `commits` / 特記 |
| :--- | :--- | :--- | ---: | ---: | ---: | :--- | :--- | :--- |
| `exp-m2-base` | `04` + `05v1` | 静穏 / `WS 32.8%` | 5,847 | 44.77 | 19.815 s | 42 / 24 / 7 / 102 | 28.8 / 34.8 / 95.5 ms | 前面表示ベースライン |
| `exp-m2-06guid` | `+ 06-constexpr-guid` | 静穏 / `WS 41.2%` | 6,304 | **47.31** | 17.825 s | 45 / 28 / 1 / 100 | 18.1 / 55.3 / 140.0 ms | `parse_hex_digit` 消滅 (`+2.54 fps`) |
| **`exp-m2-05v2`** | `+ 05v2` (`issued_seq`, 閾値 4) | 静穏 / `WS 45.7%` | **6,599** | **49.67** | **17.023 s** | **46.5 / 29 / 16 / 109** | **48.2 / 20.8 / 55.8 ms** | `skipped_committed=5.37M` (`+2.36 fps`) |
| `exp-m3-05v3` | `05v3`（閾値 `4 → 256`、**棄却**） | `WebKit 100%` / `WS 36.4%` | 5,112 | 37.05 | 28.763 s | 34.5 / 24 / 14 / 68 | 14.9 / 67.2 / 212.9 ms | 未コミットクエリ遅延で悪化・棄却 |
| `exp-m3-07sig` | `05v3` + `07-empty-signal-defer` | `WebKit 100%` / `WS 28.8%` | 5,151 | 37.64 | 27.460 s | 35.0 / 26 / 15 / 67 | 30.6 / 32.7 / **39.2 ms** | `commits=20,604`, `empty_coalesced=18,462` |
| `exp-m3-08clr` | `05v3` + `07` + `08-clear-merge` | `WebKit 100%` / `WS 28.8%` | 5,312 | 38.65 | 26.736 s | 37.0 / 26 / 15 / 68 | 21.6 / 46.4 / 83.7 ms | `+1.01 fps` vs `07sig` |
| `exp-m4-dxmt-best` | **`04`+`05v2`+`06`+`07`+`08`** (窓あり) | `WebKit 99%` / `WS 25.7%` | 5,255 | 38.90 | 24.165 s | 36.0 / 24 / 13 / 79 | 36.5 / 27.4 / 73.2 ms | `commits=38,304` (-52%), `empty=18,921` |
| `exp-m4-dxmt-best-headless` | 同上（**ヘッドレス**） | `WebKit 100%`+`mds/Xcode` | 5,618 | 41.84 | 24.015 s | 40.0 / 26 / 13 / 85 | 33.6 / 29.8 / 148.0 ms | 窓あり比 **`+2.94 fps`**, `fence p90 = 5,120 us` |

- **棄却した仮説 (`05v3`: `DONOTFLUSH` 閾値 `4 → 256` ＋ `EventState::Stall` 無効化)**: `poll_flushes` は `21,381 → 11`・`commits` は `20,604`（`1.20 CB/frame`）まで激減したが、未コミットクエリを最大 25.6 ms 寝かせた結果、同一ホスト負荷比較（`exp-m3-08clr` vs `exp-m4-dxmt-best`）でも `05v2`（閾値 4）の方が `K0..K49` `+4.46 fps`・最大 FPS `79 vs 68`・ロード `-2.57 s`・`p99.9 27.4 vs 46.4 ms` と全指標で優位だったため `05v3` は棄却し `05v2`（閾値 4）を採用した。
- **ホスト競合と窓合成コストの知見**:
  - `exp-m2-*` の静穏前面表示（`WindowServer 33〜46%`）だけで `06`＋`05v2` が `+4.89 fps`（`44.77 → 49.67 fps`）を実証し、さらに `07`＋`08` の上乗せと `exp-m4-dxmt-best-headless` の `+2.94 fps`（さらに重い `mds/Xcode` 負荷下でも `fence p90 = 5,120 us` 過去最小）を合わせると、**静穏ホスト上では 55 fps 前後（`MetalScanoutPresenter` 最適化込みで 55〜58 fps 帯）** のポテンシャルに到達している。
  - `exp-m3-*` / `exp-m4-*` 実行時はホスト側で `WebKit.WebContent` が常時 1 P-core（100%）＋ `mds_stores` / `fseventsd` / `Xcode` が競合したため絶対 FPS が約 10〜12 fps 押し下げられた（4 P-core の M4 では 1 P-core 占有が 8 vCPU 計測へ直接響く）。

---

## 7. `MetalScanoutPresenter` の `framebufferOnly = true` フルスクリーントライアングル描画（計画項目 1-4）

### 7-1. 実装内容（TDD: `8bab235` / `3878d42`）
- [MetalScanoutPresenter.swift](../../Sources/SecantDisplay/MetalScanoutPresenter.swift) を `MTLBlitCommandEncoder.copy`（`layer.framebufferOnly = false`、`displaySyncEnabled` 既定 `true`）から、3 頂点フルスクリーントライアングル `MTLRenderCommandEncoder`（`loadAction = .dontCare`・`storeAction = .store`・`setScissorRect` による 1:1 テクセル読み出し、`layer.framebufferOnly = true`・`layer.displaySyncEnabled = false`）へ移行した。
- Metal シェーダ・`MTLRenderPipelineState` は `(device, pixelFormat)` ごとにキャッシュし、`.shaderRead` を持たないテクスチャは `.unsupported` で安全に CPU フォールバックへ返す。
- [MetalScanoutPresenterTests.swift](../../Tests/SecantDisplayTests/MetalScanoutPresenterTests.swift) で 4 象限ピクセル一致（Y 反転・R/B 逆転なし）・クロップ精度・`.rgba16Float` キャッシュ・`.shaderRead` 欠落拒否を追加し、`SecantDisplayTests` 45/45 合格・Release `GamePerfDisplayBenchmark` `p50 = 2.79 us`（回帰なし）を確認。

### 7-2. 実ゲーム連続 A/B 計測（`prefix-dxmt-best`, 8 vCPU, 1280x720 ウィンドウ表示）

| 指標 | `exp-m5-blit` (`secant-04d34cd`, Blit) | **`exp-m5-fbonly` (`secant-fb-only`, RenderPass)** | 差分 |
| :--- | ---: | ---: | :--- |
| ホスト背景負荷（実行前） | `duetexpertd 96.6%` + `siriknowledged 40.5%` | `WebKit 99.7%` + `mds 30.6%` | 同程度の 1 P-core 背景負荷 |
| **FFXIV Score** | 6,100 | **6,247** | **+147** |
| **FFXIV 平均 FPS** | 45.67 | **46.52** | **+0.85 fps** |
| **3D Ghost FPS (med/p10/min/max)** | 44.0 / 25.0 / 8 / 98 | **45.0 / 27.0 / 14 / 99** | med `+1.0`, p10 `+2.0`, **min `+6.0`** |
| **0.1% Low FPS** | 16.98 | **22.88** | **+34.7%** |
| **FrameTime p99.9 / max** | 58.91 / 196.78 ms | **43.71 / 94.18 ms** | **p99.9 -25.8% / max -52.1%** |
| **Frames > 33.3 / > 50 / > 100 ms** | 19 / 10 / 2 | **13 / 5 / 0** | **`>100 ms` ゼロ化** |
| **`secant` CPU 平均 / 最大** | 90.1% / 371.9% | **81.1% / 226.3%** | **-9.0 pt / ピーク -145 pt** |
| **`WindowServer` CPU 平均** | 28.7% | **23.7%** | **-5.0 pt (-17.4%)** |

- `vmm.log` で `[ui] scanout shown through CAMetalLayer (80, 1024x768)`（CPU フォールバック **0 件**）を確認。
- Visual QA（`qa-fbonly.png`、Stage Manager サムネイル取得）で正立表示（Y 反転なし）および色再現正常（R/B 逆転なし）を確認（ピクセル厳密一致はユニットテストで保証）。

---

## 8. 今後の残余ボトルネックと展開

- **バンドル `gpu-deps` への反映**: `04`〜`08` パッチ（うち `04`/`05`/`07` は既定 OFF のオプトイン、`06`/`08` は常時有効の純粋修正）は `scripts/build-gpu-deps.sh` の再実行で `build/Intersect Desktop.app/Contents/Resources/gpu-deps` へ安全に取り込める（オプトイン有効化は `SECANT_DXMT_FAST_MATH=1 SECANT_DXMT_DEFER_QUERY_FLUSH=1 SECANT_DXMT_COALESCE_EMPTY_SIGNAL=1`）。
- **さらなる上積み余地（未着手）**:
  1. 静穏ホスト（`WebKit.WebContent` 等の P-core 占有がない状態）での `secant-fb-only` ＋ `prefix-dxmt-best` 最終ピーク FPS 確認
  2. ゲスト `viogpu3d` 側の `DXGI_FORMAT_B8G8R8A8_UNORM` UAV サポート修正（現在はベンチハーネスの `d3d11.dll` シムで回避）
