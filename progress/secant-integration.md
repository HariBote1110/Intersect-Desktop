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

- `main.swift` の `DispatchQueue.main.sync`（窓を開く処理）は、アプリがメインスレッドから呼ぶとデッドロックする（S9 で外す）。
- `hv_vm_destroy` は、正常に終わるときの 1 か所でしか呼んでいない。そのすぐ後に `exit` するので、いまは同じプロセスで VM を作り直したことがない。作り直せるかは、S7 で実機で確かめる。
- vCPU の ID は `hv_vcpu_destroy` の後も消えずに残る（S7 で消す）。
- ClipboardBridge は、作ったものを保持していない。循環参照があるので、たまたま生き続けている。止める手段もない（S9 で直す）。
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
