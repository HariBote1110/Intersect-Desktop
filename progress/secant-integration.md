# Secant Engine の本体への統合

## Decision（2026-11-28、ユーザー決定）

- **動かし方**: 折衷案。Secant をライブラリにし、1 台目の VM はアプリのプロセスの中で動かす。2 台目からは、アプリ自身を補助モードで起動した別プロセスで、同じライブラリを動かす。
  - 理由: Hypervisor.framework は 1 プロセスにつき VM 1 台（`hv_vm_create` は "Creates a VM instance for the current process"）。
- **置き場所**: `vmm_research/tools/vmm` の Sources/Tests を、テストごと本体の Package.swift に移す。研究ノートと実験用スクリプトは `vmm_research` に残す。
- **既定のバックエンド**: QEMU のまま。PLAN.md §3 の切り替え基準 2・3・6 が未達なので、`backend: intersect` を指定した VM だけが Secant で動く。
- **作業者**: Haiku が主体。Sonnet / Opus はごく稀に、理由を伝えてから使う。
- **最低 OS**: パッケージ全体を macOS 15 に上げる（Secant は macOS 15 の GIC API を使う）。
- **権限**: アプリの entitlements に `com.apple.security.hypervisor` を足す。

## 段階

| 段階 | 内容 | 終わりの条件 |
|---|---|---|
| S0 | Secant を本体へ移す。モジュール名は `VMMCore`→`SecantCore`、実行ファイルは `secant`。動作は変えない | 本体の `swift test` が全件通る。`secant` で Windows が起動する |
| S1 | `SecantMachineConfiguration` を作り、CLI 固有の項目（window、control FIFO、screenshot、trace 系）と分ける | 同上 |
| S2 | 定数とヘルパー（約 900 行）を、動作を変えずにライブラリへ移す | 同上 |
| S3 | `fail()` と `exit` を、`SecantMachineError` を投げる形にする | 起動時のエラーが throw で返る（テストあり） |
| S4 | 共有の変数（`control`、boot mode、stateRound、varsFlashMapping、trace 系など）を `SecantMachine` のプロパティへ移す | 共有の可変状態がなくなる |
| S5 | vCPU のスレッドと例外の処理（約 850 行）を `extension SecantMachine` に移す | 同上 |
| S6 | セットアップ（main() の 1962-2909）を、段階ごとの build 関数に分ける | 同上 |
| S7 | `start()` と `stop()` に分ける。`start` はすぐ戻り、`stop` は何度呼んでもよく、最後に必ず `hv_vm_destroy` を呼ぶ。`exit` は CLI だけに残す | 同じプロセスで start→stop→start ができる（実機で確かめる） |
| S8 | シグナル、端末、標準入力、FIFO を CLI へ移す。ログを注入できるようにする | ライブラリにプロセス全体の副作用がない |
| S9 | 表示（DisplayWindow）とクリップボードを、ライブラリの外の表示モジュールへ移す。ライブラリが受け取るのは、画面の取り出し元・キーボード・タブレット・コンソールの受け渡しだけ。`DispatchQueue.main.sync` もやめる | アプリがメインスレッドから start してもデッドロックしない |
| I1 | `IntersectSecant`: VM 定義とバンドルから `SecantMachineConfiguration` を組み立てる。バンドルの準備（ファームウェアの複製、vars、raw ディスク）も行う | 単体テスト |
| I2 | IntersectRuntime の `.intersect` を Secant につなぐ。CLI の `intersect start` もつなぐ | `backend: intersect` の VM が CLI で起動する |
| I3 | アプリの窓に画面と入力を出す | GUI で起動・停止できる |
| I4 | 2 台目からの補助プロセス | 2 台を同時に動かせる |

## Constraints / Gotchas

- `DispatchQueue.main.sync` は `SecantMachine` と `SecantDisplay` に無い。CLI の `main.swift`（窓を開く処理）に 1 か所だけ残る。CLI の boot は背景スレッドで動くため。アプリはメインスレッドから `DisplayWindowController.open` を直接呼ぶ（S9）。
- `hv_vm_destroy` は、正常に終わるときの 1 か所でしか呼んでいない。そのすぐ後に `exit` するので、いまは同じプロセスで VM を作り直したことがない。作り直せるかは、S7 で実機で確かめる。
- vCPU の ID は `hv_vcpu_destroy` の後も消えずに残る（S7 で消す）。
- ClipboardBridge は、呼び出し側が保持し、`stop()` で止める（S9 で直した）。手放せば解放される（タイマーとコンソールの受信口は weak 参照）。
- 本体のテストの数と Secant のテストの数（移す時点で 1279 件）は、S0 で合計が合うかを確かめる。

## S4 の実施メモ

- `SecantMachine`（`Sources/SecantMachine/SecantMachine.swift`）へ移したもの: `control`、`mmioStatistics`、`dataAbortLock`、`screenshot`、boot mode 系（`firmwareBootMode` など）、`stateRound` と state dump 系、`varsFlashMapping`、`xhciTraceBase` と `xhciTraceEnabled`、`lastDMATraceAddress`。同期の方式と型は変えていない。
- `Control`、`VCpuPhase`、`ParkOutcome` はライブラリへ移した（`package` アクセス）。
- 大域に残したもの: `pendingScreenshot` と `pendingStateDump`。SIGUSR1/2 のハンドラは C の関数ポインタで、インスタンスを捕まえられないため。S8 で整理する。`signalReceived`、`savedTermios`、`termiosIsRaw`、`signalHandlerInstalled` も S8 まで残す。
- ライブラリ側の停止要求の読み取りは `externalStopRequested()` 経由にした。値は CLI が `stopRequestedByHost` に入れる。S8 でこの差し込み口を使う。

## S5 の実施メモ

- ライブラリ（`Sources/SecantMachine/`）へ移したもの: vCPU のスレッド（`VCPU.swift`）、例外・データアボート・MMIO の振り分け・sysreg のトラップ・WFI（`Exceptions.swift`）、HVC と PSCI（`PSCIHandling.swift`）、warm reset（`WarmReset.swift`、`BootImages` を含む）、`Devices`（`Devices.swift`）、レジスタの読み書きと state dump（`VCPURegisters.swift`、`StateDump.swift`）、MMIO 統計の表示（`MMIOReport.swift`）、fw_cfg の trace（`FwCfgTrace.swift`）、vars ファイルを開く関数（`VariableStoreFile.swift`）、`check`・`xhciBARAddress`（`HypervisorSupport.swift`）、`exitOnThreadError`（`ThreadError.swift`、`SecantMachine` のメソッドになった）。すべて `package` アクセス。
- 差し込み口: 移したコードは `pendingScreenshot` と `pendingStateDump` を読まないので、新しい差し込みは作らなかった。読むのは CLI の `boot`（`Sources/secant/main.swift` の orchestrate ループ）だけ。
- 新しい差し込み口は 1 つだけ: `SecantMachine.restoreHostTerminal`。`exitOnThreadError` は端末を戻す必要があり、端末の状態は CLI の大域にあるため。CLI の `boot` が `restoreTerminal` を入れる。
- `Devices` と `BootImages` は、`package` にしても memberwise の初期化子が `internal` のままになるため、初期化子を明示した（引数の名前と順序は同じ）。
- 残った `main.swift`: 引数の解析と usage、端末、スレッドのヘルパー、CLI の大域（`pendingScreenshot` ほか）、`boot` と `main`、シグナル、標準入力、control FIFO、エントリポイント。

## S6 の実施メモ

- `SecantMachine.build(diagnostics:)`（`Sources/SecantMachine/SecantMachineBuild.swift`）が、CLI の boot にあったセットアップを、この順に行う: 設定の検査・フラグと大域設定・アドレス配置の検査、カーネルかファームウェアの読み込み、ディスク、GIC の形（geometry）、MSI フレーム、メモリ配置、`hv_vm_create`・GIC・RAM、カーネル・initrd・DTB の書き込み、フラッシュ、PL011・PCI ホストブリッジ・GuestMemory・ブート用フレームバッファ、fw_cfg（ACPI・SMBIOS・ramfb）、NVMe、xHCI と USB 機器、virtio（blk・gpu・console・fs）、`Devices` の組み立て。段階ごとに private 関数が 1 つずつあり、`build` がその順に呼ぶ。
- 段階の後で使う値は `SecantMachine` のプロパティにした（`SecantMachine.swift` の「Set-up results」と「Set-up intermediates」）。スレッドの起動・オーケストレーション・後始末は CLI に残し、それらのプロパティを読む。
- CLI の診断オプションは `SecantDiagnostics`（`Sources/SecantMachine/SecantDiagnostics.swift`）にまとめた: `traceFwCfg`、`traceMMIOStats`、`screenshotPath`、`stateDumpDirectory`。セットアップが CLI の Options から読むものは、これ以外にない。
- `ClipboardBridge` は CLI に残した。`build` は `clipboardConsole`（virtio-console の back end）を公開し、CLI が `build` の後で bridge を作る。スレッドの起動より前。
- `validate()` は 2 回呼ぶ。CLI は、従来どおり終了コードと出力を変えないよう、`boot` の先頭で `exitWithConfigurationError` 付きで呼ぶ。`build` も `throws` の形で呼ぶ（ライブラリの呼び出し元が検査を忘れないため）。
- 残った注意: bridge が作られるのは `build` が戻った後になる。`VMM_CLIPBOARD_PASTEBOARD` を設定したときだけ出る `[clip] using the private pasteboard` の行が、`[v4f] virtio-fs` の行より後に出る。それ以外の出力は変わらない。

## S7 の実施メモ

- API（`Sources/SecantMachine/SecantMachineLifecycle.swift`）: `start()` は vCPU のスレッドと、実行を受け持つスレッドを起動してすぐ戻る。`stop()` は何度呼んでもよく、どのスレッドからでもよく、待たない。`waitUntilStopped()` は後始末が終わるまで待ち、終了コードを返す（何度呼んでも同じ値）。`isRunning` と `runFailure` も公開。`build` → `start` は一度きり。停止した機械は作り直さず、新しい `SecantMachine` を作る。
- 状態: `idle` → `build` 成功で `built` → `start` で `running` → 後始末の終わりで `stopped`。`build` 前の `start` は throw。`stop` が `built` の段階で来たら、その場で `releaseResources` を行う。`idle` や `built` で `waitUntilStopped` を呼ぶと 0 がすぐ返る。
- ホストとの差し込み口（すべて `public var`、`start` より前に設定）: `stopRequestedByHost`、`takeScreenshotRequest`、`takeStateDumpRequest`、`onStopBegun`（端末の復元を行う。旧 `restoreHostTerminal` の代わり）、`onVCPUsStopped`（表示のゲートを閉じる）。`startThread` は CLI と共有するため `public`。
- 後始末の順序: ①`requestExit` と vCPU の kick → ② `onStopBegun` → ③ vCPU スレッドの join → ④ `clearVCpuIDs` → ⑤ `onVCPUsStopped` → ⑥ 最後のスクリーンショット → ⑦ `releaseResources`（nvme と cdrom の fd、USB ネットワーク、`hv_vm_destroy`、RAM と firmware の munmap、disk の fd、vars の fsync と close）→ ⑧ 要約の表示 → ⑨ 終了コードの公開。
- `build` が途中で失敗した場合も `releaseResources` を行う。`hv_vm_create` に成功していれば `hv_vm_destroy` まで行うので、同じプロセスで次の機械を作れる。
- スレッドの失敗（`exitOnThreadError` の置き換え）: 最初の 1 件だけを記録して `ERROR: …` を出し、終了コード 1 で停止する。後始末は通常どおり行う。
- CLI（`Sources/secant/main.swift`）: 検査 → build → ClipboardBridge → 端末の raw 化とシグナル → `start()` → stdin と FIFO のスレッドを起動 → 窓 → `waitUntilStopped()` → stdin と FIFO のスレッドを join → 端末の復元 → 信号があれば 128+信号、なければ終了コード。

### 出力の順序の変更（S6 までとの違い）

1. 窓の `[ui] --window: display window open` の行は、vCPU のスレッドが動き出した後に出る（以前は起動の前）。
2. スレッドの失敗のとき、以前は `ERROR` を出してすぐ終了していた（要約・最後のスクリーンショット・`hv_vm_destroy` はなし）。今は後始末が続き、`[v2] stopped after …` を含む要約が `ERROR` の後に出る。終了コードは 1 のまま。
3. スレッドの失敗と信号が重なったとき、以前は 1 で終了していた。今は信号を優先し、128+信号で終了する。
4. stdin と FIFO のスレッドは、要約を出した後で join される（以前は最後のスクリーンショットの前）。どちらも 100 ms 以内に抜けるので、出力は変わらない想定。
5. 端末の復元は、停止が始まった位置（vCPU の kick の直後、join の前）のまま。

### 残った注意

- `stop()` と vCPU スレッドの `hv_vcpu_destroy` が重なると、解放済みの vCPU ID に `hv_vcpus_exit` が当たることがある。HVF はエラーを返すだけで、結果は無視している。
- `stop()` と `build()` を同時に呼ばない（呼び出し側の責任）。
- ClipboardBridge は CLI が持ったままなので、機械の停止では解放されない（S9 で直す）。
- 同じプロセスでの 2 台目は、実機で確かめる必要がある（下記）。テストは Hypervisor を使わない部分だけ。

### 実機での確認

- 作ったもの: `.build/release/secant-restart-check`（`scripts/build-secant.sh` と同じ手順で署名）。
- 実行: VM が他にないときだけ、次を手で実行する。
  `.build/release/secant-restart-check --kernel <Image> --initrd <initramfs> [--seconds N]`
  512 MiB・vCPU 1 の Linux を、各回 N 秒（既定 5 秒）動かして止め、`round 1: exit=…` と `round 2: exit=…` を出す。両方が起動・停止できたときだけ 0 で終わる。

### S7 の実機確認（2026-11-28）

- `secant-restart-check --kernel alpine-3.24.4-netboot/Image --initrd initramfs-virt --seconds 8` を実機で実行した。同じプロセスで 2 回とも Linux 6.18.60 が `/init` まで起動し、8.00 s で止まった（`round 1: exit=0`、`round 2: exit=0`、終了コード 0）。`hv_vm_destroy` の後に `hv_vm_create` し直せることを確かめた。

## S8 の実施メモ

- API（`Sources/SecantMachine/SecantLog.swift`）: `SecantLogStream`（`.standardOutput` と `.standardError`）と `SecantLogSink`（`write` のクロージャ）。`SecantLogSink.standard` は既定の出力先で、`.discard` は何も書かない。`SecantMachine.logSink` は既定で `.standard`。`build` より前に設定する。
- `.standard` の標準出力は `print` と同じ stdio の stream へ `fwrite` で書く（flush はしない）。標準エラーは従来どおり `FileHandle.standardError.write`。そのため CLI の出力は、バイト単位でも両方の順序でも変わらない。
- 機械の中の入口: `log`（改行を付ける、`print` と同じ）と `logError`（テキストをそのまま書く）。`SecantMachine` の外の型（`ScreenshotRequest`、`VariableStore`、`VarsFlashMapping`、`openVariableStore`）は、機械が渡す sink を受け取る。大域の可変状態は作らない。
- 逃げるクロージャ（`PL011` や `CFIFlash` の `onWarning` など）の中の呼び出しは `self.` を明示する。
- 確認: S7 のバイナリと次の 7 通りを比べた（stdout・stderr・終了コードを別々に）。`--help`、引数なし、`--kernel a --firmware b`、存在しない firmware と vars、`Package.swift` を kernel とする場合、`Package.swift` を firmware とし vars にディレクトリを渡す場合、ヘッダ付きの kernel で initrd がない場合。すべて一致した。後の 2 つは `hv_vm_create` まで進むものがあるが、ゲストは起動していない。
- 残った出力（ライブラリの外）: SecantCore に 5 箇所（`VirtioFS.swift` 2、`USBTablet.swift` 3）。SecantNAT は 0。SecantCore の分は S9 以降で sink に通す。
- 残った環境変数の読み取り（副作用ではないので残す）: `SecantMachineBuild.swift` の 2 箇所（`VMM_FLASH_DIRECT_MAP`、`VMM_TRACE_XHCI`）。
- 注意: `.discard` にしても、`build` の失敗の値と `runFailure` は記録される。消えるのは出力だけ。
- 注意: sink への書き込みは vCPU のスレッドからも呼ばれる。`.standard` は stdio の lock で守られている（`print` と同じ）。ホストが自分の sink を使うときは、スレッドで安全にすること。

## S9 の実施メモ

- 新しいターゲット `SecantDisplay`（`Sources/SecantDisplay`、テストは `Tests/SecantDisplayTests`）。依存は SecantCore と SecantMachine（決定どおり。SecantDisplay の中では SecantMachine の型を使っていない）。`secant` は SecantDisplay に依存する。
- 移したもの（`git mv`）: `DisplayWindow.swift`（FrameImage・FramePump・DisplayView は内部のまま）と `ClipboardBridge.swift`。
- CLI に残したもの: `runDisplayApplication`（NSApplication の実行は CLI の処理）は `Sources/secant/DisplayApplication.swift` に戻した。

### SecantDisplay の公開 API

- `DisplayFrameGate`: `public init(ramFB:gpu:bootFramebuffer:isPaused:)`、`capture(into:)`、`close()`。`close()` の後の `capture` は nil。ゲストの RAM を解放する前に `close()` を呼ぶ。
- `DisplayWindowController`（`@MainActor`）: `open(captureSource:keyboard:tablet:onStop:) -> DisplayWindowController`（`@discardableResult`）、`close()`、`windowTitle(width:height:)`。`close()` は入力を解放し、フレームのポンプを止め、窓を閉じる。`onStop` は呼ばない（ユーザーが窓を閉じたときだけ `onStop` が呼ばれる）。
- `ClipboardBridge`: `public init(console:environment:)`、`stop()`（冪等）、`pasteboardVariable`。呼び出し側が保持する。

### アプリがメインスレッドから使う形

- 窓を開くのも閉じるのもメインスレッドで行う（`@MainActor`）。`DispatchQueue.main.sync` は使わない。
- `open` はすぐ戻る。フレームは `captureSource` が背景のキャプチャキューから取る。`DisplayFrameGate` は `open` より前に作る。
- 機械を止めるときは、`onVCPUsStopped` で `gate.close()`、その後で窓の `close()`。

### クリップボードの所有

- CLI は `let clipboard = clipboardConsole.map { ClipboardBridge(console: $0) }` で保持し、`waitUntilStopped()` の直後に `clipboard?.stop()` を呼ぶ。出力は変わらない。
- 循環参照を解消した: タイマーの handler と `console.onReceive` は weak 参照。`deinit` でタイマーを止める。`stop()` は `queue.sync` で `isStopped` を立て、以後の読み取り・書き込み・出力を止める。

### テスト

- Red（`5e1f6c4`）: テストはコンパイルで失敗する（型が無い）。
- Green（`86a625e`）: 移動、公開、`stop()`、循環参照の解消。タイマーの handler を強参照に戻すと「手放すと解放される」テストが失敗することを確かめた（確認のため一時的に戻して、元に戻した）。
- CLI の所有（`6ce3b4a`）。
- テストは 6 件（`DisplayFrameGateTests` 2、`DisplayWindowTitleTests` 2、`ClipboardBridgeTests` 2）。全体は 1853 件（S8 の 1847 + 6）。

### 出力の比較（S8 のバイナリ `.build/release/secant` と）

- 6 通り（`--help`、引数なし、`--kernel a --firmware b`、存在しない firmware と vars、`--kernel Package.swift`、`--firmware Package.swift --vars <ディレクトリ>`）で stdout・stderr・終了コードが一致した。
- 窓は開いていない。ゲストも起動していない。

### 注意

- `DisplayFrameGate` の「capture が nil」のテストは、ソースが無い場合だけを確かめる。実際のソース（RamFB など）を使うテストは、ゲストのメモリが要るので書いていない。
- `--window` の実機確認はまだ（アプリの I3 で行う）。
- SecantDisplay の出力（`print`）はそのまま。アプリに出すときは、ログの注入（S8 の `SecantLogSink`）をこの層にも通す。今は CLI の出力を変えないことを優先した。

## I1 の実施メモ

- 新しいターゲット `IntersectSecant`（`Sources/IntersectSecant`、テストは `Tests/IntersectSecantTests`）。依存は IntersectCore と SecantMachine。IntersectRuntime・CLI・App にはまだつながない（I2）。
- API: `SecantBundlePreparer.prepare(bundle:tools:)`（`SecantToolPaths(firmware:)`）、`SecantLaunchPlanner.makePlan(bundle:options:) -> SecantLaunchPlan`（`configuration` と `warnings`）、`SecantLaunchOptions`（`installMedia`、`graphics`、`displaySize`、`clipboard`）、`SecantGraphics`（`ramfb` / `virtioGPU`）、`SecantBackendError`。
- 準備: `<bundle>/secant/` を作り、`SECANT_EFI.fd` を一度だけ複製する。既にあるコピーは、元の入力が変わっても更新しない（VM が入れたときのファームウェアを保つ）。`efi-vars.fd` は作らない（Secant が初回起動で作る）。ただし、ディレクトリやリンクがあれば `invalidBundleItem`。

### 定義・オプションから SecantMachineConfiguration への写像

| 入力 | 設定の項目 | 備考 |
|---|---|---|
| バンドル | `firmwarePath` = `secant/SECANT_EFI.fd`、`varsPath` = `secant/efi-vars.fd` | 無ければ `notPrepared` |
| `memoryMiB` | `memoryMiB`（UInt64） | |
| `cpuCount` | `cpuCount` | |
| `disks`（1 件） | `nvmePath`（`diskURL(for:)`）、`nvmeReadOnly` = `readOnly` | 相対パスはバンドル内 |
| `installMedia`（0〜1） | `usbCDROMPath` | |
| 常に | `usbInput` = true | |
| `network` nat | `usbNet` = true | |
| `graphics` virtioGPU | `virtioGPUSize` = `displaySize`、`gpuBootFramebuffer` = true | |
| `graphics` ramfb | なし | |
| `displaySize` | `displaySize` | ramfb の枠になる |
| `clipboard` | `clipboard` | |
| `sharedFolders`（0〜1） | `sharePath` = `hostPath`、`shareReadOnly` = `readOnly` | tag が `share` 以外なら警告 |
| `serialConsole` | なし | Secant に無いので警告 |

### 参照 VM の CLI フラグと設定の項目（`Sources/secant/main.swift`）

| CLI フラグ | 設定の項目 |
|---|---|
| `--firmware` | `firmwarePath` |
| `--vars` | `varsPath` |
| `--nvme` / `--nvme-readonly` | `nvmePath` / `nvmeReadOnly` |
| `--usb-input` | `usbInput` |
| `--usb-net` | `usbNet` |
| `--virtio-gpu [WxH]` | `virtioGPUSize`（裸の指定は 1920x1080） |
| `--gpu-boot-framebuffer` | `gpuBootFramebuffer` |
| `--display-size WxH` | `displaySize`（virtio-gpu とは独立。ramfb の枠） |
| `--cpus` / `--memory-mib` | `cpuCount` / `memoryMiB` |
| `--clipboard` | `clipboard`（追加の指定は不要） |
| `--share` / `--share-readonly` | `sharePath` / `shareReadOnly` |

- 注意: 作業依頼の参照コマンドは `--memory 8192` だが、そのフラグは無い（`unknown argument` で終了する）。正しくは `--memory-mib`。

### 制限

- ディスクは 1 件、インストールメディアは 1 件、共有フォルダーは 1 件まで。
- TPM は無い（警告を常に出す）。Linux ゲストは未対応（`unsupportedGuest`）。
- 共有フォルダーの `hostPath` は、相対パスでもそのまま渡す（I2 で扱いを決める）。`--display-size` と `--virtio-gpu` の範囲検査は CLI のパーサにあり、このプランナーには無い（I2 で扱いを決める）。

## I2 の実施メモ

- Red（`aae25e8`）: 起動準備、ファームウェアの探索、`SecantVMSession`（偽の機械）、`intersect start` の Secant 経路、アプリの利用不可のテストを先に書いた。
- Green（`2e05a61`）: 全件 1908 件が通る（I1 までの 1883 件に 25 件追加）。旧「intersect バックエンドは利用不可」のテストは削除した。

### API

- `VMLaunchPlan`（`.qemu(QEMULaunchPlan)` / `.secant(SecantLaunchPlan)`）。`VMLaunchPreparation.plan` はこの型になった。
- `VMLauncher.prepare` の `.intersect` 経路: ファームウェアを探す → `SecantBundlePreparer.prepare` → `SecantLaunchPlanner.makePlan` → `.secant(plan)`。`SecantBackendError` は `wrongBackend` と `unsupportedGuest` だけを `.unavailable`（終了コード 69）、他は `.failed`（終了コード 1）へ写す。
- 要求の写像: `graphics` は `.ramfb` → `.ramfb`、`.virtioGPU` → `.virtioGPU`。`installMedia` と `clipboard` はそのまま。表示サイズは既定の 1920x1080。
- `SecantVMSession`（`Sources/IntersectRuntime/SecantVMSession.swift`）: 内部の `SecantMachineControllable`（`build(logSink:)`、`start`、`stop`、`waitUntilStopped`）を介して機械を動かす。テストでは偽の機械を使う。
  - 状態: `starting` → （`build` と `start` が成功）→ `running` → 機械が自分で終わると `exited(コード)`。`stop()` は `stopped` にし、その後の終了では上書きしない。`build` か `start` が失敗すると `failed(文言)` にして、`VMLaunchError.failed` を投げる。
  - 電源オフ要求: `VMLaunchError.unavailable("Secant has no power button yet; shut Windows down from inside, or stop the VM")` を投げ、状態は変えない。Secant には ACPI の電源ボタンが無いため、ゲストが自分で止めるか、`stop()` で止める。
  - ログ: `<bundle>/secant/secant.log` に、標準出力と標準エラーの両方を追記する。ファイルは `build` より前に作る（`build` が失敗してもできる）。
  - 診断: `SecantDiagnostics()`（トレースなし、スクリーンショットとダンプのパスなし）。
- ファームウェアの探索（`VMLauncher.secantToolPaths`）: `INTERSECT_SECANT_FIRMWARE`（空なら無視）、アプリのリソース内の `SECANT_EFI.fd`、実行ファイルのあるフォルダーの `SECANT_EFI.fd` の順。最初に存在したものを使う。無ければ「the Secant firmware is missing; set INTERSECT_SECANT_FIRMWARE to SECANT_EFI.fd」（終了コード 69）。
- CLI: `VMRunnerFactory.makeRunner` は `(VMBundle, VMLaunchPlan)` を受ける。Secant は `SecantRunner`（`SecantVMSession` を包み、`waitUntilFinished` は `.exited(n)` か `.stopped` を返す）。
  - 1 回目の Ctrl-C: 「Secant has no power button yet; press Ctrl-C again to stop the VM (Windows is not shut down cleanly)」を標準エラーに出す。2 回目で停止する。
  - 非 0 の終了: 「Secant exited with status N; see <bundle>/secant/secant.log」。
- アプリ: `VMSessionFactory.live` は `.secant` のとき「Secant VMs cannot be started from the app yet」を返す（窓は I3）。

### 署名とエンタイトルメント

- `Packaging/Intersect.entitlements` に `com.apple.security.hypervisor` を追加（`virtualization` は残す）。
- `scripts/build-intersect.sh [swift build の引数]`: `intersect` を release でビルドし、`Packaging/secant.entitlements` で署名して、バイナリのパスを表示する。ファームウェアは複製しない。`--scratch-path` を渡せる。

### 確認（2026-11-28）

- `scripts/build-intersect.sh --scratch-path <scratchpad>/build-i2` は成功。署名後の `codesign -d` で hypervisor のエンタイトルメントを確認。
- `intersect --help` は終了コード 0。`intersect start`（名前なし）は 64。存在しない VM は 1（`no VM named 'nope'`）。
- backend `intersect` の VM（`win-secant`）を作り、ファームウェアが無い状態で `start` すると、機械を作る前に 69 で止まることを確認（ファームウェアを環境変数で指定しても存在しなければ同じ）。VM は起動していない。

### 残った注意

- ファームウェアが実在する状態での `intersect start` は、実機の Hypervisor を使うので、ここでは確かめていない。
- `secant` の `--window` と同じ表示は、I2 では作らない（I3）。
- 共有フォルダーの `hostPath` は、相対パスをそのまま渡す。CLI のパーサにある `--display-size` と `--virtio-gpu` の範囲検査は、プランナーには無い。

### 使い方（Secant の VM を CLI で起動する手順）

1. 既存の raw ディスク（例: `/path/to/system.img`）を用意する。VM 定義の `disks[0].path` には、その絶対パスを書く（コピーしたくない場合）。
2. 定義ファイルの例:

```json
{
  "schemaVersion": 2,
  "name": "win-secant",
  "guest": "windows-arm",
  "backend": "intersect",
  "cpuCount": 4,
  "memoryMiB": 8192,
  "disks": [{ "path": "/path/to/system.img", "sizeGiB": 64 }],
  "network": { "mode": "nat" }
}
```

3. `scripts/build-intersect.sh` で署名済みの `intersect` を作る。
4. `intersect create win-secant.json`、続けて `INTERSECT_SECANT_FIRMWARE=/path/to/SECANT_EFI.fd intersect start win-secant`。

### I2 の実機確認（2026-11-28）

- `win-desktop-base-nvme.img` の `cp -c` 複製を、ディスク 1 台の `backend: intersect` の VM として `intersect create` で登録し、`INTERSECT_SECANT_FIRMWARE=vmm_research/firmware/SECANT_EFI.fd intersect start i2win` で起動した（cpu 4、8 GiB、NAT）。
  - vars は新しく作られた。UEFI は NVMe の Boot0002 から Windows を起動し、4 つの vCPU が PSCI CPU_ON で動いた。Windows の HID ドライバーが tablet の resolution multiplier を設定した（wheel=120 pan=120）。
  - 90 秒後に Ctrl-C を 2 回送った。1 回目は電源ボタンがない旨の案内、2 回目で停止した。`[v2] stopped after 91.24 s`、終了コード 0。
- 気づいた点: UEFI と PL011 のシリアル出力は `secant.log` ではなく、`intersect` の標準出力に出る（PL011 の出力先は SecantCore 側にあり、S8 の sink を通らない）。
- まだないもの: 正しく電源を切る手段（ACPI の電源ボタン）。いまは Windows の中からシャットダウンするしかない。

## I3 の実施メモ

### 配線

- `SecantMachineDisplay`（`Sources/SecantDisplay/SecantMachineDisplay.swift`）: 機械を build した後、start の前に作る。CLI の `--window` と同じ（フレームゲート、クリップボード、`onVCPUsStopped` の連鎖）。`showWindow(title:)` と `closeWindow()` は主スレッド、`detach()` は冪等。
- `SecantSessionDisplay`（IntersectRuntime の公開プロトコル）: `attach(_:)` と `detach()`。`SecantVMSession` は build の後、start の前に `attach`。停止（`stop()` でもゲストの終了でも）で `waitUntilStopped` の後に `detach`。開始に失敗したときも `detach`（一度だけ）。
- アプリ: `AppSecantDisplay` が背景スレッドで `attach` し、窓の操作は `DispatchQueue.main.async` で `SecantDisplayRegistry`（主スレッド）へ渡す。`main.sync` は使わない。
- 表示ボタン: `intersect` の VM が動いているとき「Show Display」。閉じた窓は同じ表示を開き直す。

### 判断

- 窓を閉じても VM は止まらない。`onStop` は窓の参照を忘れるだけ。
- `DisplayWindowController.open` の `installsMenu: false`。CLI の既定（メニューを置き換える）は変えない。アプリでは Cmd+Q と Cmd+W は窓に効かない。停止は「Force Stop」か Shut Down を使う。
- Secant の VM は一度に 1 台（I4 まで）。2 台目の開始は「Only one Secant VM can run at a time for now.」で拒否する。
- I2 の制限（アプリの prepare が `secant/` を作ってから拒否する）は、拒否をやめたので解消した。
- ファームウェア: `scripts/make-app.sh` が `vmm_research/firmware/` の `SECANT_EFI.fd`、`LICENSES.md`、`licenses/` を `Contents/Resources` に複製する。スクリプトは実行していない（構文の確認だけ）。

### 未確認（親が実機で確かめる）

- 窓が開き、ゲストの画面が出る。キーボードとマウスが効く。クリップボードが往復する。
- 窓を閉じて「Show Display」で開き直せる。VM は止まらない。
- Force Stop で窓が閉じる。ゲストが自分で終わったとき窓が閉じる。
- Shut Down は Secant の案内（電源ボタンなし）をエラーとして出す。これは仕様どおり。
- 署名済みのアプリで Hypervisor が使えること（I2 の `intersect` と同じエンタイトルメント）。

### テスト

- Red（`1c835c0`、`eaedf23`）: 表示の順序（attach は build の後・start の前、detach は停止後・ゲスト終了後、ビルド失敗では attach しない、開始失敗では detach、表示なし）、アプリの開始・二重起動の拒否・showDisplay・ファクトリー。
- Green（`4f019b4`、`4b3ecf0`、`f8a4ce7`、`770f336`）: 全件 1918 件が通る（I2 までの 1908 件に 10 件追加）。
- `SecantMachineDisplay` と窓は単体テストしない（Hypervisor の機械と AppKit が要るため）。

### I3 の実機確認（2026-11-28）

- `scripts/make-app.sh` で作った `build/Intersect.app`（Resources に SECANT_EFI.fd、署名に hypervisor と virtualization）で、VM 置き場の `win-user`（backend intersect、viogpudo 入り 1920x1080）を Start した。ファームウェアは Resources から見つかった。
- Windows のカーネルまで進み、4 つの vCPU がすべて動いた。表示の窓が開き、ユーザーが画面・キーボード・マウス・窓を閉じてから「Show Display」で開き直す動きを確かめた（問題なし）。

## 電源ボタン（Generic Event Device）

### 仕組み

- QEMU virt の Generic Event Device（`hw/acpi/generic_event_device.c`）と同じ形にした。ゲストの ACPI に `GED_`（_HID "ACPI0013"、_UID "GED"）と `PWRB`（_HID "PNP0C0C"、_UID 0）を置く。
- `GED_` の `_EVT` は ESEL を読んで、ビット 1（値 2）が立っていれば `Notify(PWRB, 0x80)` を出す。Windows はこれを電源ボタンの押下として受け取り、自分でシャットダウンを始める。
- ホストは `SecantMachine.requestPowerButton()` で ESEL のビット 1 を立て、SPI を true にしてから false にする（エッジ）。
- ACPI モードだけに付く。`--no-acpi` とカーネル直起動（DT）には付かない。

### 番号と配置

- SPI 7（INTID 39）。既存の割り当ては UART が SPI 1、PL031 が SPI 2、INTx が SPI 3〜6（INTID 35〜38）、MSI が INTID 80〜143。SPI 7 は最も若い空き番号。起動時に HVF の SPI 範囲に入るかを確かめる。
- MMIO は 0x0908_0000、4 KiB。UART（0x0900_0000）、PL031（0x0901_0000）、fw_cfg（0x0902_0000）と重ならない。QEMU と同じ番地。
- 割り込みの記述子はエッジ（フラグ 0x03）。既存の COM0 などのレベル割り込み（0x01）は変えていない。

### ESEL の意味

- 4 バイト読みは保留中のイベントビットを返し、同時に 0 に戻す（read-to-clear）。
- 8 バイト読み（オフセット 0）も同じく保留ビットを返して消す（ゼロ拡張）。QWordAcc の Field を使うゲストに備えた二重の防御。
- 書き込みは無視する。他のオフセットや他の幅は 0 を返し、ビットには触れない。
- ESEL の Field の FieldFlags は DWordAcc（0x03）。ACPI 6.5 の AccessType は DWordAcc が 3、QWordAcc が 4 である。0x04 と書くと QWordAcc になる（過去に一度書き誤った）。
- `requestPowerDown` は、前の押下が未読のままなら割り込みを送り直さず false を返す。

### 入口

- `SecantMachine.requestPowerButton()`。走行中でなければ throw し、ACPI がなければ throw する。
- アプリの「Shut Down」（`SecantVMSession.requestPowerOff`）。電源ボタンを押して `.stopping` にする。
- `intersect start` の 1 回目の Ctrl-C。QEMU と同じ「requesting shutdown; press Ctrl-C again to force」を出す。
- `secant` の制御 FIFO の `power` 行。`[ctl] power button` を出す。

### 未確認（親が実機で確かめる）

- Windows がこの GED と PWRB を受け入れて、電源ボタンでシャットダウンするかは、仕様書に記述がないため実機でしか分からない。
- Windows は PSCI SYSTEM_OFF で電源を切るので、_S5 やスリープのレジスタは足していない。
- ウォームリセットで保留中の ESEL ビットは消していない。

### 電源ボタンの実機確認（2026-11-28）

- Windows 11 ARM64（win-user）は GED_（ACPI0013）と PWRB（PNP0C0C）を受け入れ、電源ボタンで正しくシャットダウンした。追加のドライバーは要らない。
  - `secant` の制御 FIFO の `power`: `[v2] power button pressed` の 8 秒後に、Windows が PSCI SYSTEM_OFF を呼んで止まった。
  - アプリの「Shut Down」（SecantVMSession.requestPowerOff）: ユーザーが押し、同じく `power button pressed` → SYSTEM_OFF で止まった（起動から 63 s）。
- 調査の時点では Windows が GED を扱うかは文書で確かめられなかった。実機で確かめたので、ここに記録する。

## I4 の実施メモ（2026-11-28）

- 入口: `Sources/IntersectApp/main.swift` が最初に `--secant-helper` を見る。補助モードは SwiftUI を起動せず、`NSApplication` を accessory にして VM の窓だけを出す（`SecantHelperMode.swift`）。`IntersectApp` の `@main` は外した。
- 行プロトコル: `SecantHelperWire`（`Sources/IntersectRuntime/SecantHelperProtocol.swift`）。補助 → アプリは `state` / `failed` / `warning`、アプリ → 補助は `powerOff` / `stop` / `showDisplay`。解釈できない行は無視する。
- 起動引数: `--secant-helper --root <root> --name <vm>` に、インストールメディアの `--install-media <path>` を並べる。指示の引数に加えた。GUI の「インストールメディアで開始」を 2 台目で黙って落とさないため。
- アプリ側: `HelperVMSession`（`HelperVMSession.swift`）。プロセス起動は `SecantHelperProcessLauncher` の seam で、テストは偽物を使う。停止は要求を送り、30 秒で終わらなければ terminate する。終了時に最終状態が無ければ failed。
- 補助側: `SecantHelperHost`（`SecantHelperHost.swift`）。最終状態（stopped / exited / failed）を書いてから終了する（0 / 0 / 1）。アプリの入力が閉じたときの方針は `SecantHelperEOFPolicy`: 起動中は止める、動作中は電源ボタンを押して 60 秒待ってから止める、停止中は待ってから止める。
- モデル: 同じプロセスで動く Secant VM が 1 台でもあれば補助プロセスで動かす。判定は一覧の状態（`items`）で行う。セッションの状態は開始が非同期で走るまで `.stopped` のままなので使わない。補助のファクトリが無い場合は「The Secant helper process is not available.」を出す。
- 権限: 補助は同じ実行ファイルなので、`com.apple.security.hypervisor` をそのまま持つ。entitlements の変更は無い。
- 一覧の状態と窓: 補助の窓はアプリの `SecantDisplayRegistry` に登録し、`showDisplay` は補助へ `showDisplay` を送る。
- 警告: 補助の準備が出す `warning` は、いまは画面に出さない（`HelperVMSession` が捨てる）。
- テスト: 全件 1998 件が通る。新規は行プロトコル、`HelperVMSession`、`SecantHelperHost`、モデルの振り分けの各テスト。既存の「一度に 1 台」のテストは、振り分けの仕様に置き換えた。

### 未確認（親が実機で確かめる）

- 補助プロセスの窓が accessory の方針で前面に出るか、Dock に出ないか。
- 2 台を同時に動かせるか（Hypervisor の 1 プロセス 1 VM）。補助の VM が実際に起動して Windows が見えるか。
- アプリを終了したときに、補助が入力の EOF で電源ボタンを押し、60 秒後に止まるか。
- 補助の準備が出す警告を、GUI にどう出すか（未対応）。
- `signal(SIGPIPE, SIG_IGN)` を launcher の中で全体に設定している。アプリ全体への影響は確かめていない。

### I4・構成の変更・日本語対応の実機確認（2026-11-28）

- `build/Intersect.app` で、ユーザーが次を確かめた（問題なし）: 画面が日本語で出る、停止中の VM の「編集…」で構成を変えて保存できる、win-user と win-user2（win-user のディスクの cp -c 複製、6 GiB）を続けて起動し、2 台目が補助プロセスで動いて 2 つの窓が同時に動く。
- これで統合の段階 S0〜S9・I1〜I4 はすべて終わった。

### 削除の修正と起動ロゴの実機確認（2026-11-28）

- サイドバーの「削除…」（右クリック）と Delete キーで、win-user2 を削除できた（5b7c54e）。
- 起動ロゴを文字ロゴ（「Intersect / Secant Engine」）にしたファームウェア（sha256 ed43c0aa…）で、win-user の起動画面にそのロゴが出ることをユーザーが確かめた。既存の VM はバンドルの `secant/SECANT_EFI.fd` を手で入れ替えた（古いものは `SECANT_EFI.fd.old`）。vars はそのまま使えた。
- 既存の VM のファームウェアを更新する手段はアプリにまだない（バンドルの複製は初回だけ）。
