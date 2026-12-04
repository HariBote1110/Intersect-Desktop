# ゲームパフォーマンス最適化・改善計画（実コードベース調査）

作成日: 2026-12-04  
調査対象コミット: `3689246`（`main`）  
主な対象コード:
- `Sources/SecantDisplay/MetalScanoutPresenter.swift`
- `Sources/SecantDisplay/DisplayWindow.swift`
- `Sources/SecantCore/VirtioGPU.swift`
- `Sources/SecantCore/VirtioGPU3D.swift`
- `Sources/SecantVirgl/VirglRendererBackend.swift`
- `Sources/CVirglShim/vshim.c`
- `Sources/SecantMachine/SecantMachineLifecycle.swift`
- `Sources/SecantMachine/SecantMachineBuild.swift`
- `Sources/SecantMachine/VCPU.swift`
- `Sources/SecantMachine/Exceptions.swift`
- `Sources/SecantMachine/Control.swift`
- `Sources/SecantMachine/MMIOStatistics.swift`
- `Sources/SecantCore/PCI.swift`
- `Sources/SecantCore/VirtioPCI.swift`
- `Sources/SecantCore/VirtQueue.swift`
- `Sources/SecantCore/NVMe.swift`
- `Sources/SecantCore/NVMeWorkerPool.swift`
- `Sources/SecantCore/VirtioFS.swift`
- `Sources/SecantCore/VirtioBlock.swift`
- `Sources/SecantCore/USBTablet.swift`
- `Sources/IntersectApp/SecantHelperMode.swift`
- `Package.swift` / `scripts/build-secant.sh` / `scripts/build-gpu-deps.sh`

---

## 全体像と前提

従来の `gpu-3d-optimization-plan.md`（2026-11-30）で挙がっていた項目のうち、以下はすでに実装・検証済みである。

- `FenceLatency` の固定長対数ヒストグラム化（`VirtioGPU3D.swift`）
- `SUBMIT_3D` のスクラッチ領域再利用・24 バイト値型 `ReplyHeader`・Metal リードバック用 `MTLBuffer` 再利用・走査出力の矩形コピー（E3 フェーズ 1）
- `CAMetalLayer` による 3D 走査出力テクスチャのゼロコピー提示・`kqueue` 1 本待機と起床合体・`SUBMIT_3D` / `TRANSFER_*_3D` のロック外実行（E3 フェーズ 2）
- DXMT の `USER_INTERACTIVE` QoS・Neptune のイベントハンドルプール・リングバックオフ上限（E3 フェーズ 3）
- KosmicKrisp のホストポインター取り込みメモリ OPTIMAL 画像クラッシュ修正による Venus `vkprobe` 完走（`3689246`）

一方で、D3D11 ベンチマーク単体（窓なし・カーソル不動・単発負荷）ではなく、**ウィンドウ表示・マルチ vCPU・高頻度アセット読み込み・入力・通信が同時に動く実際のゲームプレイ**の観点で現行コード全体を精査したところ、表示パイプライン・GPU ハンドル管理・スレッドスケジューリング・VMM ホットパス・ストレージ I/O に明確なボトルネックが残っている。

### レビューの反映（2026-12-04）

主な指摘はソースで裏付けを取った（項目 1 の CPU フォールバック、項目 2 のハンドル再生成、項目 3 の QoS 未設定、項目 4 の `dataAbortLock` と `MMIOStatistics`）。そのうえで、次の点を計画に反映した。

- **目標は d3d11bench の数字ではない。** 3D GPU の性能目標は 2026-12-02 に「QEMU と同等」と決めており、`gpu-3d-e3-phase3-profile.md` では d3d11bench の上限が VMM の外（fill は GPU のシェーダー実行、present は Metal への送信）にあると分かっている。この計画が狙うのは、**窓を表示したまま・複数の vCPU で・I/O が同時に走る実際のゲームでの、フレーム時間のばらつき（p99・最大）とスタッター**とする。
- **測る前の土台がない。** 本書の「ボトルネック」の多くはコードを読んで推したものである。そこでフェーズ 0 として、計測環境と基準値を先に用意する（後述のロードマップ）。各項目は着手前に `<基準値>` と `<目標>` を書き、効果が測れないものは取り下げる。
- **入力から表示までの遅れを悪化させない。** 2026-11-29 に RESOURCE_FLUSH を合図にした取り込み（取り込み待ち 9 → 1 ms）を main に入れている。表示経路の変更はすべて `--trace-latency`（`ux-input-latency.md`）で遅れが増えないことを確認する。

---

## 優先度マトリクス

| 優先度 | 領域 | 主な対象ファイル | 期待効果 | 難易度 / リスク |
| :--- | :--- | :--- | :--- | :--- |
| **前提 (P0)** | 窓あり・複数 vCPU の計測環境と基準値（フェーズ 0） | 計測スクリプト・`--trace-latency` | 以降の全項目の採否と順位を決める | 低 / 低 |
| **最優先 (P0)** | 実画面表示の CPU フォールバック誤爆防止（FLUSH 駆動は維持） | `MetalScanoutPresenter.swift`, `DisplayWindow.swift` | 実ゲーム時のスタッター解消、ホスト CPU/GPU 負荷の大幅削減 | 中 / 低 |
| **最優先 (P0)** | `SET_SCANOUT_BLOB` の Metal テクスチャハンドルキャッシュ | `VirtioGPU3D.swift`, `VirglRendererBackend.swift` | 毎フレームのハンドル生成・破棄をゼロ化しフレームタイム安定化 | 低 / 低 |
| **最優先 (P0)** | vCPU / GPU / NVMe の QoS 設定と App Nap 抑止 | `SecantMachineLifecycle.swift`, `VirtioGPU3D.swift`, `NVMeWorkerPool.swift`, `SecantHelperMode.swift` | Apple Silicon P-core 配置の安定化、バックグラウンド低下防止 | 低 / 低 |
| **高 (P1)** | VMM ホットパスの毎 Exit 負荷削減（ロック競合の解消は計測で競合が見えてから） | `Exceptions.swift`, `VCPU.swift`, `Control.swift`, `MMIOStatistics.swift`, `PCI.swift`, `VirtioPCI.swift` | マルチ vCPU 稼働時のスケーリング向上、MMIO 遅延削減 | 中 / 中 |
| **高 (P1)** | VirtIO-GPU 3D ホットパスの残存コピー・ヒープ確保削減 | `VirglRendererBackend.swift`, `VirtioGPU3D.swift`, `VirtQueue.swift` | GPU スレッドの CPU 消費と GC/ARC 負荷を削減 | 低〜中 / 低 |
| **中 (P2)** | ストレージ I/O（NVMe / VirtIO-FS）・入力・ビルド最適化 | `NVMe.swift`, `VirtioFS.swift`, `USBTablet.swift`, `Package.swift` | ゲームロード・テクスチャストリーミング高速化、入力応答改善 | 中 / 低〜中 |
| **中〜長期 (P3)** | シェーダ実行（DXMT fast-math / キャッシュ）と Venus 最適化 | `scripts/build-gpu-deps.sh`, `scripts/patches/` | `fill` 系 GPU 律速の底上げ、Vulkan / DXVK ゲーム実用化 | 高 / 中 |

---

## 1. 実画面表示パイプラインの CPU フォールバック誤爆の解消（P0）

> **レビュー反映:** 当初案の「`CVDisplayLink` / `CADisplayLink` 駆動への変更」は採らない。2026-11-29 に入れた FLUSH 駆動の取り込み（取り込み待ち 9 → 1 ms）と逆向きで、表示までの遅れが平均で半フレーム、最悪で 1 フレーム戻るため。問題の中心（`nextDrawable()` 失敗時の CPU コピー、毎フレームのメインスレッド通知）は、FLUSH 駆動のままで解ける。DisplayLink は、`--trace-latency` で遅れが増えないと示せた場合に限って再検討する。

### 現状のボトルネック
1. **`RESOURCE_FLUSH` 駆動で `nextDrawable()` を叩き、枯渇時に CPU 全画面コピーへ誤爆する**
   - `DisplayWindow.swift`（`FramePump.requestCapture` / `presentTextureIfChanged`, L116-227）はゲストの `RESOURCE_FLUSH` を受けるたびに `MetalScanoutPresenter.present()` を呼び出す。
   - `MetalScanoutPresenter.swift`（L25-35, L88-91）の `CAMetalLayer` は `displaySyncEnabled`（macOS 既定 `true`）・`maximumDrawableCount = 3`・`allowsNextDrawableTimeout = true` の設定となっている。
   - ゲームがディスプレイのリフレッシュレートを超える FPS でフラッシュした場合や、ウィンドウが最小化・別スペース・背面に隠れた場合、`nextDrawable()` が最大 1 秒ブロックした上で `nil` を返す。
   - すると `presentTexture` が `false` を返し、`FramePump` は `.fallback` へ落ちて `VirtioGPU.captureScanout` → `copyScanoutOnGPUThread`（`worker.runAndWait` で **GPU スレッドを同期停止**）→ `readBlobScanout` 全画面 CPU コピー → `BGRXFrame` 全行 `memcmp`/`memcpy` が誤爆する。
2. **画面に映らないフレームまで毎フレーム GPU Blit ＋ メインスレッド `CATransaction`**
   - 60 Hz / 120 Hz モニタでゲームがそれ以上の FPS を出した場合でも、フラッシュごとに Metal コマンドバッファを生成して Blit するため、ホスト GPU 帯域と WindowServer 合成負荷を浪費する。
   - さらに `FramePump`（L225）は提示成功のたびに `deliver(.texture(width:height:))` で `DispatchQueue.main.async` を発行し、`DisplayView.presentTexture`（L503-520）がサイズもレイヤー可視状態も変わっていないのに毎回 `CATransaction` と `presentCursor()` をメインスレッドで実行している。
3. **`CAMetalLayer` プロパティの毎フレーム再代入と `framebufferOnly = false`**
   - `MetalScanoutPresenter.swift`（L83-86）はバックグラウンドスレッド（`secant.display.capture`）から毎フレーム `framebufferOnly`・`isOpaque`・`maximumDrawableCount`・`allowsNextDrawableTimeout` を再設定している。
   - Blit コピー先にするため `framebufferOnly = false` としているが、Apple Silicon GPU（TBDR）のロスレスフレームバッファ圧縮が効かなくなる。

### 最適化案（採用理由を含む）
1. **合図は `RESOURCE_FLUSH` のまま維持する（不採用案: DisplayLink 駆動）**
   - `FramePump.requestCapture` は、キューが走る前の複数の要求をすでに 1 回にまとめている。高 FPS 時の Blit の無駄は、この合体と下記 2 の「飛ばす」で抑える。
   - それでも Blit や `nextDrawable()` の待ちが計測で目立つ場合に限り、「FLUSH で即提示、ただし前回の提示から一定時間内なら最新だけを残して次へ回す」方式を、`--trace-latency` で遅れを確かめながら検討する。
2. **`nextDrawable() == nil` 時は CPU フォールバックせずフレームをスキップする**
   - テクスチャ形式非対応など恒久的な理由と、`nextDrawable()` タイムアウト／ウィンドウ非表示などの一時的な理由を戻り値（例: `.presented` / `.skipped` / `.unsupported`）で分離する。
   - これにより、ウィンドウ非表示時や負荷スパイク時に GPU スレッドを同期停止させて CPU リードバックへ落ちる事故を防ぐ。
3. **メインスレッド通知の間引き**
   - すでに `deliveredTexture == true` かつ `(width, height)` が前回と同一であれば、メインスレッドへの `deliver(.texture(...))` を省略する（カーソルは独立した `cursorOverlay` リレーで更新される）。
4. **（段階 2）フルスクリーンクワッド描画への移行**
   - `MTLBlitCommandEncoder.copy` を最小限のレンダーパス（フルスクリーントライアングル 1 枚）に置き換えることで `layer.framebufferOnly = true` を有効化でき、リサイズ時のスケーリング品質・GPU メモリ帯域効率も向上する。

### 検証方法
- 単体テスト: `nextDrawable()` 失敗時に `.fallback`（`captureSource`）へ落ちないこと、同一サイズ連続テクスチャ提示でメインスレッド通知が 1 回だけであることを検証。
- 実機計測: ウィンドウ表示ありで `d3d11bench`（`present` / `tris` / `fill`）および実ゲームを動かし、ホスト `secant`・`WindowServer` の CPU/GPU 占有率と最小化時の FPS 低下を比較する。
- 遅れの回帰確認: `--trace-latency` で、入力 → 窓の遅れが 11-29 の値から増えていないことを確認する。

---

## 2. `SET_SCANOUT_BLOB` の Metal テクスチャハンドル毎フレーム再生成の解消（P0）

### 現状のボトルネック
- プロファイル結果（`gpu-3d-e3-phase3-profile.md` L83）の通り、D3D11/DXGI のスワップチェーンは **毎フレーム** `SET_SCANOUT_BLOB` を発行する（計測では `SET_SCANOUT_BLOB` 11,969 回 / `RESOURCE_FLUSH` 12,010 回）。
- しかし `VirtioGPU3D.swift`（`publishScanoutTexture`, L1213-1239）は、**前回と同じ `resourceID` かつ同じ `layout` であっても早期リターンせず毎回 `backend.scanoutTexture(resourceID:layout:)` を呼び出している**。
- `VirglRendererBackend.swift`（`scanoutTexture`, L453-465）は呼び出しのたびに既存ハンドルを `vshim_release_scanout_texture` で破棄し、`vshim_scanout_texture`（`virgl_renderer_create_handle_for_scanout`）で **毎フレーム Metal テクスチャハンドルを新規生成している**。
- さらにダブル／トリプルバッファリングで `resourceID` が A → B → C → A と交互に切り替わる場合も、`VirtioGPU3D` が直前の 1 枚しか保持せず切り替え時に必ず `releaseScanoutTexture` を呼ぶため、スワップチェーンのフレームごとに生成と破棄が繰り返される（`vshim.c` L170 には既に 16 スロットのテーブルがある）。

### 最適化案
- まず `scanoutTextureResource == resourceID && scanoutTextureLayout == layout && scanoutTexturePublished` の場合は早期リターンする。
- さらに `VirtioGPU3D`（または `VirglRendererBackend`）に `(resourceID, layout)` → `MTLTexture` ハンドルの小規模キャッシュ（上限 4〜8 エントリ、`vshim.c` の 16 スロット上限以内）を持たせ、スワップチェーン切り替え時はハンドルを破棄せず使い回す。
- 解放は `RESOURCE_UNREF`・`reset()`・キャッシュ上限超過（LRU 退避）・同一 `resourceID` のレイアウト変更時のみ行う。

### 検証方法
- 単体テスト: `SET_SCANOUT_BLOB` を同一リソース連続、および 2〜3 リソース交互に 100 回送った際、モック `GPU3DBackend.scanoutTexture` の呼び出し回数がリソース数（1〜3 回）に収まり、`RESOURCE_UNREF` / `reset` で確実に `releaseScanoutTexture` されることを検証。
- 実機計測: `d3d11bench` の `present` / `tris` で GPU スレッド CPU 時間とフレームタイムの p90/max を比較する。

---

## 3. vCPU・GPU・NVMe スレッドの QoS 設定とヘルパープロセスの App Nap 抑止（P0）

### 現状のボトルネック
- プロジェクト全体を確認したところ、QoS が設定されているのは DXMT（`02-qos.patch`：`QOS_CLASS_USER_INTERACTIVE`）と `SecantNetwork`（`.userInitiated`）のみで、**VM の中核を担うスレッド群がすべてデフォルト QoS のまま**になっている。
  - vCPU スレッド群: `SecantMachineLifecycle.swift`（`startThread`, L31-44）が `pthread_create(&thread, nil, ...)` でデフォルト属性のまま生成。
  - GPU 3D スレッド: `VirtioGPU3D.swift`（`GPU3DWorker.start`, L368-375）が `Thread` をデフォルト QoS で起動。
  - NVMe I/O ワーカー: `NVMeWorkerPool.swift`（L23-33）が `Thread` をデフォルト QoS で起動。
- さらにアプリ本体（`IntersectApp`）から起動する Secant ヘルパープロセスは `SecantHelperMode.swift`（L27）で `app.setActivationPolicy(.accessory)` を設定しており、`ProcessInfo.processInfo.beginActivity(...)` による App Nap・タイマー統合・バックグラウンドスロットリングの抑止も行っていない。
- Apple Silicon（P-core + E-core 混載）では、QoS 未設定スレッドや `.accessory` プロセスは負荷時・他アプリフォーカス時に E-core へ追いやられやすく、フレームレートの急落や大きなばらつきを招く。

### 最適化案
- `startThread`（または vCPU 起動専用ヘルパ）で `pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0)`（またはスレッド入口で `pthread_set_qos_class_self_np`）を設定する。
  - **レビュー反映:** vCPU は最大 16 本ある。全部を `USER_INTERACTIVE` にすると、ホストの UI スレッド・`secant.display.capture`・DXMT（`USER_INTERACTIVE`）と取り合うおそれがあるため、`USER_INITIATED` から始め、`USER_INTERACTIVE` との比較を計測で決める。
- `GPU3DWorker` のスレッドに `.userInteractive`、`NVMeWorkerPool` のワーカースレッドに `.userInitiated` を設定する。
- VM 実行中（`SecantMachine.start()`〜停止、または `SecantHelperMode`）に `ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Running virtual machine")` を保持し、停止時に `endActivity` する。

### 検証方法
- 単体テスト: スレッド起動後に `qos_class_self()` が期待値になっていることを検証。
- 実機計測: ホスト負荷あり／ウィンドウ非アクティブ状態での `d3d11bench`・ゲーム実行時のフレームレート安定性と `sample` / Instruments 上のコア配置を確認する。

---

## 4. VMM ホットパスのロック競合解消と毎 VM Exit 負荷の削減（P1）

### 現状のボトルネック
1. **グローバル `dataAbortLock` による全 vCPU・全デバイス MMIO の完全直列化**
   - `Exceptions.swift`（L44-50）がすべての Data Abort を単一の `dataAbortLock` で囲んでいる（コメントにも「performance can come later」と明記）。
   - さらに `SecantMachineBuild.swift`（L848-852, L893-897, L946-950）では USB-NCM 受信・USB CD-ROM・xHCI リトライもバックグラウンドスレッドから `dataAbortLock` を取得している。
   - 結果として、マルチ vCPU ゲーム実行時に GPU 通知・NVMe・マウス入力・ネットワーク受信・VirtIO-FS がすべて 1 つのミューテックスで直列ブロックされる。
2. **1 回の VM Exit あたり 4〜5 回のミューテックス取得と重複システムコール**
   - `VCPU.swift`（L205, L208）: 毎 Exit で `control.shouldExit` と `control.isResetRequested` が単一の `Control.mutex` を取得。
   - `Exceptions.swift`（L42, L286, L337）: `control.countDataAbort(index)` 等が毎 Exit で `Control.mutex` を取得。
   - `MMIOStatistics.swift`（L23-30）: `--trace-mmio-stats` が **無効の時でも毎回 `Mutex` を取得**してから `guard enabled else { return }` を判定している。
   - `VCPU.swift`（L231, L241）と `Exceptions.swift`（L67）: 1 回の Data Abort ごとに `hv_vcpu_get_reg(vcpu, HV_REG_PC)` を **2 回** 呼び出しており、エラーやダンプ時しか使わない `exitReasonName(exit.reason)` も毎 Exit で評価している。
3. **MMIO ディスパッチ順と `PCIHostBridge.findBAR` の線形走査**
   - `Exceptions.swift`（L110-264）ではゲーム中ほぼ全てを占める PCIe MMIO が、PL011・PL031・fw_cfg・GED・TPM・MSI frame・CFI Flash・Code Flash の 8 個の分岐の最後に配置されている。
   - `PCI.swift`（L374-423, L466-480）の `findBAR` は毎 MMIO で `PCIHostBridge.lock` を取り、ほとんどが `nil` の 32 スロット × 6 BAR を二重ループで線形走査している。
4. **`VirtioPCIDevice` がロック保持のまま GIC 割り込みを送信**
   - `VirtioPCI.swift`（L543, L583, L925）は `lock.unlock()` の前に `apply(effects)`（`hv_gic_send_msi` / `raiseSPI`）を呼んでおり、GPU スレッドの完了割り込みと vCPU の通知 MMIO が相互にロック待ちを起こしやすい。

### 最適化案
1. **ロックレス化と vCPU ローカルカウンタ化（低リスク・即効）**
   - `Control.shouldExit` / `isResetRequested` を Swift 標準の `Synchronization.Atomic<Bool>`（macOS 15+）へ置き換える。
   - 各 vCPU の Exit カウンタ（`dataAborts` 等）は vCPU スレッドのローカル変数で加算し、終了時・状態ダンプ時のみ `Control` へ反映する。
   - `MMIOStatistics.enabled` をロックレス判定（起動時確定のフラグ）にし、無効時のロック取得を完全除去する。
   - `VCPU.swift` で重複していた `HV_REG_PC` 読み出しを廃止し、`exit.reason` は raw 値のまま保持して終了／ダンプ時だけ文字列化する。
2. **PCIe MMIO ディスパッチ高速化**
   - `accessDevice` で PCIe MMIO ウィンドウ判定を先頭へ移動する。
   - `PCIHostBridge` に「現在有効な BAR（5〜6 個）」のフラットなキャッシュ配列を持たせ、BAR 設定変更／リセット時のみ再構築する。
3. **`dataAbortLock` の RW ロック化（デバイス並列化）— 計測で競合が見えてから着手**
   - **レビュー反映:** 「主要デバイスは独自ロックを持つ」という前提は未確認である。`dataAbortLock` は 13 か所で使われ、USB-NCM 受信・USB CD-ROM・xHCI リトライがバックグラウンドから取得している。着手の条件は、(a) フェーズ 0 の計測で `dataAbortLock` の待ちがフレーム時間の p99 に効いていると示せること、(b) 事前に全デバイスのロックと再入の有無を洗い出した一覧を作ること、の両方とする。
   - `dataAbortLock` の本来の主目的は「ウォームリセット時にデバイス群を安全に初期化すること」と「個別ロックを持たない一部レガシーデバイスの保護」である。
   - 主要デバイス（`PCIHostBridge`・`VirtioPCIDevice`・`VirtioGPU`・`NVMeController`・`XHCIController`・`VirtioFS`）はすでに独自ロックを持つため、`dataAbortLock` を `pthread_rwlock_t`（通常 MMIO は読み取り共有ロック、ウォームリセット時のみ書き込み排他ロック）へ移行すれば、マルチ vCPU 間の MMIO 競合を根本解消できる（非スレッドセーフなレガシーデバイスには必要に応じて個別ロックを付与）。

### 検証方法
- 単体テスト: 複数スレッドから同時 MMIO・`shouldExit`・ウォームリセットを実行する並行ストレス試験。
- 実機計測: マルチ vCPU（4〜8 vCPU）環境での MMIO 高頻度ワークロード（3D ゲーム＋NVMe 読み込み＋ネットワーク通信同時実行）の CPU 時間とフレームタイム p99 を比較する。

---

## 5. VirtIO-GPU 3D ホットパスの残存コピー・ヒープ確保・通知の削減（P1）

### 現状のボトルネック
1. **`submit3D` の二重コピー**
   - `VirtioGPU3D.swift`（L737, L1022-1025）は `VirtioGPU.requestScratch`（GPU スレッド専有の mutable `[UInt8]`）へコマンドを読み込んだ後、`UnsafeRawBufferPointer` として `VirglRendererBackend.submit3D` へ渡している。
   - 受け手の `VirglRendererBackend.swift`（L334-344）は C API（`virgl_renderer_submit_cmd`）が非 const `void *` を取るため、`submitScratch` へ **もう一度全コマンドをコピー**している。
2. **毎コマンドの `[VirtQueueBuffer]` 配列ヒープ確保（計 3 回）**
   - `VirtQueue.walkChain`（`VirtQueue.swift` L149）で `buffers` を新規確保し、`VirtioGPU3D.swift` の `serveControl`（L736）と `complete`（L822）でそれぞれ `.filter { !$0.deviceWritable }` / `.filter { $0.deviceWritable }` を呼ぶことでさらに 2 回ヒープ確保している。
3. **`GPU3DWorker` の毎待機コスト**
   - `pendingFenceDescriptors()`（`VirtioGPU3D.swift` L697-705）が待機ごとに `contexts`・`watchedDescriptors`・戻り値配列の 3 配列を新規確保し、`waitForDescriptors`（L511-536）が毎回全 fd に `EV_ADD` を発行して `registered = list.filter { $0 >= 0 }` で再確保している。
   - `GPU3DWorker.run()`（L625）が `drain()` の待機者がいなくても毎ループ `condition.broadcast()` を発行している。
4. **`VIRTIO_F_EVENT_IDX` / `VIRTIO_F_RING_INDIRECT_DESC` 未対応**
   - `VirtQueue.swift`（L137, L170）で未対応のため、高頻度サブミット時の不要な Doorbell（MMIO VM Exit）および MSI-X 割り込みを抑制できない。また大量のページを跨ぐ `RESOURCE_ATTACH_BACKING` 等がキュー深度（256）を圧迫しやすい。

### 最適化案
- `GPU3DBackend.submit3D` が `UnsafeMutableRawBufferPointer` を受け取れるようにし、`requestScratch` のスライスを直接 `vshim_submit_cmd` へ渡して 2 回目のコピーを無くす（さらに単一ディスクリプタ時は `requestScratch` 経由のコピー自体を省けるか検証）。
- `readBytes` / `copyOut` が `chain.buffers` を直接イテレートして `where !buffer.deviceWritable` / `where buffer.deviceWritable` で絞り込むようにし、`.filter` による毎コマンド 2 回の配列確保を削除する。
- `GPU3DWorker` に `drainWaiters` カウンタを追加し、待機者がいる時のみ `condition.broadcast()` する。またコンテキスト作成／破棄時に fence fd をキャッシュし、再利用バッファで配列確保を抑える。
- `VirtioPCIDevice` / `VirtQueue` に `VIRTIO_F_EVENT_IDX`（および必要に応じて `VIRTIO_F_RING_INDIRECT_DESC`）を実装し、高頻度キューの VM Exit 数と割り込み数を削減する。

### 検証方法
- Instruments（Allocations / Time Profiler）で `secant.virtio-gpu.3d` の 1 フレームあたりヒープ確保回数と CPU 占有を比較。
- `VIRTIO_F_EVENT_IDX` 導入後は `control.summary()` の `data aborts` 数と割り込み数の削減幅を確認する。

---

## 6. ストレージ I/O・ゲーム入力・ビルド設定の最適化（P2）

### 6-1. NVMe（仮想ディスクからのロード・テクスチャストリーミング）
- **対象**: `Sources/SecantCore/NVMe.swift`（L38, L725-738, L1227, L1453-1457）
- **現状の課題**:
  - `countBackingFileCall()`（L1453-1457）がテスト用カウンタのために全 8 I/O ワーカーから毎 `preadv`/`pwritev` で `backingFileCallLock`（`NSLock`）を取り合っている。
  - `readSubmissionEntryLocked`（L726, L736）で `words` と `commandWords`、`completeLocked`（L1227）で 16 バイト `entry` と、毎コマンド 3 回の配列ヒープ確保がある。
  - `maximumDataTransfer`（`MDTS = 7`）が 512 KiB 上限のため、ゲームの大きな連続アセット読み込みが 512 KiB 単位で分割される。
- **最適化案**:
  - `backingFileCalls` を `Atomic<Int>` 化（またはテスト注入時のみカウント）。
  - `SubmissionEntry` の `commandWords` を固定 6 フィールド値型にし、完了エントリはスタック上の 16 バイト値（タプル／構造体）から直接ゲストメモリへ書き込む。
  - `MDTS` を 8（1 MiB）または 9（2 MiB）へ引き上げ（`zeroBlock` はチャンク書き出しを維持してメモリ消費を増やさない）。

### 6-2. VirtIO-FS（共有フォルダ上のゲーム実行・読み込み）
- **対象**: `Sources/SecantCore/VirtioFS.swift`（L232-255, L910-956）
- **現状の課題**:
  - すべての FUSE I/O が vCPU スレッド上で `dataAbortLock` を保持したまま同期実行されるため、共有フォルダからの読み込み中に他 vCPU の MMIO まで停止する。
  - `readFile`（L918-923）で最大 1 MiB の `buffer` を確保して `pread` した直後に `Array(buffer[0..<count])` で全データ再コピーし、`writeFile`（L938）でも `Array(body[...])` で再コピーしている。
- **最適化案**:
  - `readFile` / `writeFile` でゲストメモリの書き込み／読み込み先バッファへ直接 `preadv` / `pwritev` するゼロコピー経路を導入する。
  - 必要に応じて `NVMeWorkerPool` と同様の専用 I/O スレッドプールへオフロードし、vCPU ブロックを解消する。

### 6-3. ゲーム操作入力（USBTablet / xHCI）
- **対象**: `Sources/SecantCore/USBTablet.swift`（L29, L173）, `Sources/SecantDisplay/DisplayWindow.swift`（L564-611）
- **現状の課題**:
  - 割り込みエンドポイントの `bInterval` が `0x08`（8 ms = 125 Hz）固定となっている。
  - 絶対座標タブレットのみのため、FPS / TPS 等でマウスを中央固定して視点回転するゲームではウィンドウ端でカメラが止まる制約がある。
- **最適化案**:
  - **レビュー反映:** `bInterval` の短縮は効果が出ない見込みが高い。模擬 xHCI は入力が来た時点で待ち中の TRB を完了させる作りで、`interval` を守っていない可能性が高い。`ux-input-latency.md` の計測でも VMM 内の遅れは 1 ms 未満、残りの約 38 ms はゲストの描画待ちだった。まず「xHCI が endpoint の interval を守っているか」を確認し、守っていなければ本項は取り下げる。
  - 相対マウス HID デバイス＋macOS ポインタロック（`CGAssociateMouseAndMouseCursorPosition`）は性能改善ではなく**別機能**として扱い、本計画から切り離す（FPS / TPS で視点が止まる制約の解消）。

### 6-4. ビルド・コンパイラ最適化
- **対象**: `Package.swift`, `scripts/build-secant.sh`, `scripts/make-app.sh`
- **現状の課題**:
  - `SecantMachine`（vCPU / 例外ハンドラ）と `SecantCore`（`GuestMemory`・`PCIHostBridge`・`VirtQueue`・`VirtioGPU`）が別モジュールに分かれており、通常の `swift build -c release` ではモジュール境界を跨ぐ高頻度呼び出し（`memory.read32` や `barWrite` 等）がインライン化されない。
- **最適化案**:
  - リリースビルドへ `-Xswiftc -cross-module-optimization` の適用、またはホットパス関数への `@inlinable` 付与を計測付きで導入する。

---

## 7. シェーダ実行・Vulkan (Venus) 経路の中長期最適化（P3）

- **DXMT シェーダ実行の底上げ（`fill` 律速対策）**:
  - `gpu-3d-e3-phase3-dxmt.md`（L98）で未着手となっている、オプトインの fast-math 上書き（精度差に留意）や、Metal パイプライン／シェーダキャッシュの永続化（ゲーム中のシェーダコンパイルスタッター軽減）を検討する。
- **Venus / KosmicKrisp 経路のプロファイルと堅牢化**:
  - `3689246` で KosmicKrisp の OPTIMAL 画像クラッシュが解消し、ゲストから Venus `vkprobe` が完走する段階に到達した。
  - 今後は実 Vulkan / DXVK ゲームワークロードで Venus のリング・フェンス・メモリマッピングのボトルネックを計測するとともに、`gpu-3d-e3-venus-probe.md`（L233）に残っている「描画ワーカー異常終了時にゲストのフェンス待ちが無期限ハングする問題」への検知・エラー返却を組み込む。

---

## 推奨する実行ロードマップ（レビュー反映後）

0. **フェーズ 0（計測の土台）** — **完了（ホスト Release ベンチマーク `40781be`/`0c2c5aa` ＋ 実ゲーム FFXIV ハーネス `1af1f98`/`ff5bf8a`/`0a3a256`/`36fafc0`）**
   - 窓あり・複数 vCPU（4〜8）・NVMe I/O を伴う実ゲーム計測環境（FFXIV: 黄金のレガシー ベンチマーク Ver. 1.1、`vmm_research/tools/ffxiv-bench/`）を整備し、Before/After A/B 計測を完了（4 vCPU で `26.99 → 43.08 fps`、Score `3,446 → 5,757`、ロード `49.70 → 21.27 s`）。
1. **フェーズ 1（即効・低リスク）** — **全項目完了・実測確認済み**
   - ✅ 項目 2（`SET_SCANOUT_BLOB` のハンドルキャッシュ、`9d74ae1`: p50 3.4〜3.7x、解放 599→0）
   - ✅ 項目 1 のうち「`nextDrawable()` 失敗時は飛ばす（`.skipped`）」と「同一サイズ時のメインスレッド通知の省略」（`c39ffbe`, `26b7076`: p50 4.15x、2.5 ms スパイク完全消滅。FLUSH 駆動は維持）
   - ✅ 項目 4 前半の安いもの（`f4ed5d6`: `MMIOStatistics` 無効時ロック除去・`Control` の `Atomic` 化・重複 `HV_REG_PC` 読み出し除去・PCIe MMIO 先頭判定 → 4 vCPU 51x / 8 vCPU 102x）
2. **フェーズ 2（計測で値を選ぶもの）** — **全項目完了・実 VM 比較済み**
   - ✅ 項目 3（`fe60108`: QoS と App Nap 抑止。実ゲーム比較で vCPU `USER_INTERACTIVE` は `-5.63 fps` 悪化を確認し、`QOS_CLASS_USER_INITIATED` 維持を確定）
   - ✅ 項目 5（`77e1d85`: `submit3D` 単一コピー化・`.filter` 配列確保除去・`GPU3DWorker` 整備 → `SUBMIT_3D` p50 2.65x / p99 3.73x）
3. **フェーズ 3（計測で効果が見えたものだけ）** — **主要項目完了・実ゲーム 51.02 fps 達成**
   - ✅ 項目 4 後半のうち `PCIHostBridge` 有効 BAR キャッシュ（`eb5046c`: +8.4%）
   - ⏸️ 項目 4 後半の `dataAbortLock` RW ロック化（保留: 実ゲーム計測で `secant` VMM オーバーヘッドは 3% 未満と判明、優先度低）
   - ❌ 項目 4-4 `VirtioPCI.apply(effects)` ロック外移動（**棄却**: 割り込みライン通知順序の保証に必須であり既存テスト `VirtioPCITests.swift:1271-1309` が失敗するため）
   - ✅ 項目 6-1 NVMe ロック・確保削減（`9a8028f`, `a1cd67c`: `backingFileCalls` Atomic 化＋`SubmissionEntry` 値型化・完了エントリ直接書き出し → 単体 -17.4%、4 ワーカー並列 -38.7%）。`MDTS` 拡大は未着手
   - ✅ 項目 6-2 `VirtioFS` 直接 I/O ゼロコピー化（`cb49175`: p50 5.24x / p99 8.45x / 合計 6.64x）
   - ❌ 項目 6-3 `USBTablet.bInterval` 短縮（**棄却**: `XHCIController` が `EndpointState.interval` を強制しておらず効果ゼロと確定）
   - ❌ 項目 6-4 `-Xswiftc -cross-module-optimization`（**見送り**: クリーンビルド時間 +12.9% に対し大半のベンチマークが ±5% の誤差範囲）
   - ✅ 項目 7 の DXMT → Metal 最適化（`04-fast-math.patch`・`05-defer-query-flush.patch` v2・`06-constexpr-guid.patch`・`07-empty-signal-defer.patch`・`08-clear-merge-arraylen.patch`: `51.02 fps` 達成後さらに前面表示 A/B で `06` +2.54 fps・`05v2` +2.36 fps・`07` 空 CB 18.9k 削減 [総 CB -52%]・`08` +1.01 fps、Visual QA 正常。共有 SQLite シェーダキャッシュ・`virglrenderer` lookup cache・`05v3` 閾値 256 は棄却／見送り）
   - ✅ 項目 1 段階 2（`MetalScanoutPresenter` の `framebufferOnly = true` ＋ `displaySyncEnabled = false` ＋ 3 頂点フルスクリーントライアングル描画、`8bab235`/`3878d42`: 実ゲーム A/B で `+0.85 fps`、`3D min 8 → 14 fps`、`FrameTime max -52.1%`、`WindowServer` CPU -17.4%、`secant` CPU -9.0 pt、CPU フォールバック 0 件）
   - ⏳ 残余項目: 項目 5 の `VIRTIO_F_EVENT_IDX` 対応・Venus / DXVK 実ゲーム計測
- 計画外（別機能）: 相対マウス HID ＋ポインタロック

> 実測結果の全一覧・環境・採否根拠は [game-performance-benchmarks-2026-12-04.md](game-performance-benchmarks-2026-12-04.md)、実ゲーム計測は [game-performance-ffxiv-2026-12-04.md](game-performance-ffxiv-2026-12-04.md)、設計判断は [progress/game-performance-optimisation.md](../../progress/game-performance-optimisation.md) を参照。
