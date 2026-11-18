# V4f 計画: Windows 11 ARM64 (build 26300) Setup 起動までの残りの障害

日付: 2026-11-18。本書は `v4-research-windows.md` / `v4-research-windows-platform.md` /
`v4-research-xhci-pmu.md` / `progress/research-windows-network.md` の後続調査の計画書であり、
それらが確定した事項は再調査せず前提として使う。本文の英語識別子は綴りを維持する。

対象 ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
(絶対に変更しない。VMM は `main.swift:2246` 付近で `O_RDONLY` で開く)。

---

## 目的

- Windows 11 ARM64 (ja-jp, build 26300) の Setup 最初の画面(言語選択)まで到達するために
  残っているブロッカーを、「コード変更ゼロで乗り越えるもの(0-code)」と
  「小さなコード変更で乗り越えるもの(low-code)」に分けて列挙する。
- 各項目に出典と確度を付ける。
- 優先順位つきの作業計画に落とし込み、末尾の `## FINAL REPORT` に集約する。

前提条件:

- ISO は読み込み専用で開き、一切変更しない(Rufus 等による ISO 再構築は禁止)。
- ハードウェア要件の回避は自動化できる手段に限る。残る候補はキーボード注入
  (stdin → USB キーボード、実装済み)か、2つ目の USB 大容量記憶装置
  (autounattend.xml を FAT32 に入れて接続)のどちらか。
- ファームウェア(aavmf `QEMU_EFI.fd`)はそのまま使う。edk2 の再ビルド・
  追加バイナリの入手はしない。

現状(コードで本日確認したもの):

- IORT / PPTT / DBG2 は `ACPI.swift:286/316/350` に**実装済み**である。
  `v4-research-windows-platform.md` §1a–1c の「まだ出していない」という記述は
  本日時点で古い(同ノートは提案時点の状態を記録したもの)。項番 2 の確認作業は
  この食い違いを解消するために行ったもので、**完了**として扱う。
- `--usb-cdrom` で ISO を USB CD-ROM(PDT 5、2048 バイトセクタ)として見せる経路は
  Linux で実績済み。edk2 の USB CD-ROM 列挙の修正は別計画
  (`scratchpad/x-edk2usb.md`)で進行中。
- warm reset は `v4e-warm-reset.md` の設計どおり実装済み(`WarmResetTests.swift` あり)。
- PMUVer=0(`main.swift:2665-2678`)と MPIDR_EL1 = 0x8000_0000|i
  (`main.swift:2661-2662`)は vCPU ごとに設定済み。
- stdin → USB キーボード経路は実装済み(`readStandardInput`、`main.swift:2546` 以降)。
  ただし修飾キー付きの chord は `TerminalKeyDecoder` が意図的に落としている(下記)。
- USB 大容量記憶装置の接続オプションは `--usb-cdrom` しかない。FDD/
  hid 以外の大容量記憶(autounattend 用の FAT32 ディスク)を1つ追加する
  オプションは低コストで足せる見込み(`USBMassStorageBOT` は media を
  汎用に扱っている)。

---

## 画面

### 何が問題か

Windows のブート環境は「1024×768 かつ 32bpp」または「800×600 かつ 24bpp」の
GOP モードを要求し、要件を満たすモードが無い場合はテキストモード + 英語へ
フォールバックする(Microsoft "UEFI Requirements: Boot time"、UEFI プラグフェスト資料、
HLK GOP テスト: 第一モードは 1024×768・32bpp・リニアフレームバッファ・
`PixelBlueGreenRedReserved8BitPerColor`)。Basic Display Driver は ExitBootServices 後に
GOP のリニアフレームバッファをそのまま継承して使うため、Windows 側で後からモードを
変えることはできない。

一方、edk2 の `QemuRamfbDxe`(Alpine aavmf `aavmf-0.0.202605` に QEMU_EFI.fd として
収録、3 MiB、2026-05-28 ビルド)は:

- モード表は 640×480 / 800×600 / 1024×768 の3つだけ
  (`OvmfPkg/QemuRamfbDxe/QemuRamfb.c` の `mQemuRamfbModeInfo[]`)。
- ピクセル形式は全モードで `PixelBlueGreenRedReserved8BitPerColor`(32bpp BGRA)、
  `PixelsPerScanLine == HorizontalResolution`。
- `InitializeQemuRamfb` は `SetMode(1)` つまり **800×600** で起動する
  (本日 edk2 master の `QemuRamfb.c` 全文を再取得して確認)。
- 加えて、ArmVirt(aavmf)の既定 PCD は `OvmfPkg/Include/Dsc/OvmfDisplayPcds.dsc.inc`
  により **1280×800**(`PcdVideoHorizontalResolution|1280`,
  `PcdVideoVerticalResolution|800`)である。`GraphicsConsoleDxe` の
  `GraphicsConsoleControllerDriverStart`(MdeModulePkg
  `Universal/Console/GraphicsConsoleDxe/GraphicsConsole.c`)は,
  1. PCD の 1280×800 を `CheckModeSupported` で探す → ramfb には無いので失敗
  2. **800×600 へのフォールバックを試す**(ソースコメント: "if not supporting
     current mode, try 800x600 which is required by UEFI/EFI spec")→ ramfb は
     800×600 を持つのでここで設定される
  いう経路でも 800×600 に落ち着く。つまり現状の構成では、どちらの経路を
  通っても 800×600 で固定されてしまう。

### 対処(0-code、コード変更なし)

**OVMF Platform Configuration の HII フォームで 1024×768 を選び、UEFI 変数に
永続化する。** aavmf の `QEMU_EFI.fd` には `QemuRamfbDxe` と `OvmfPkg/PlatformDxe`
(HII フォーム "OVMF Platform Configuration"、文字列 "Preferred Resolution at Next
Boot" 等)の両方が収録されている(本日 FVMAIN を LZMA 展開して文字列を確認済み。
また edk2 master `ArmVirtPkg/ArmVirtQemu.dsc` に
`OvmfPkg/QemuRamfbDxe/QemuRamfbDxe.inf` と `OvmfPkg/PlatformDxe/Platform.inf` が
並記されていることも確認済み)。

手順:

1. キーボード注入経路(`--usb-input`、stdin → USB HID)で edk2 の Boot Manager /
   Device Manager を操作し、Device Manager → OVMF Platform Configuration →
   "Preferred Resolution at Next Boot" で 1024×768 を選択、Commit Changes and Exit。
2. PlatformDxe は選択を `PlatformConfig` UEFI 変数に保存する
   (`OvmfPkg/PlatformDxe/Platform.c` の `FormStateToPlatformConfig` →
   `PlatformConfigSave`)。
3. 次回ブートで PlatformDxe の `ExecutePlatformConfig` が保存値を
   `PcdVideoHorizontalResolution` / `PcdVideoVerticalResolution`(動的 PCD)に設定し、
   GraphicsConsoleDxe が 1024×768 の GOP モード(ramfb の Mode 2)を見つけて
   `SetMode(2)` する。
4. UEFI 変数は `--vars` ファイルに永続化される(`main.swift` の `--vars` は
   既存ファイルを再利用する)ので、設定は1回でよい。

注意点:

- edk2 の HII フォーム操作はテキストモードの UI なので、GOP の切り替え自体は
  この操作の後で効く。edk2 のローカルテキスト(日本語フォント無し)の表示は
  1024×768 に切り替わった後も英語のままで問題ない。
- この対処はキーボード操作だけで完結し、ISO もファームウェアも VMM コードも
  変えない。

### VMM のコードで対象になり得るファイル(今は変更不要)

- `tools/vmm/Sources/VMMCore/RamFB.swift`(ramfb モデル、XR24 32bpp、
  1024×768 のフレームバッファはすでに晴れで対応済み)
- `tools/vmm/Sources/vmm/main.swift`(`--screenshot` で PNG を保存できるので、
  フォーム操作の結果確認に使う)
- もし将来 ramfb 側で 1280×800 等のモードを足すことになった場合のみ RamFB.swift
  と `ACPI.swift` の display 関連(CLID/GOP 記述)が変わる。本計画では扱わない。

出典と確度:

- 出典: edk2 master `OvmfPkg/QemuRamfbDxe/QemuRamfb.c`(全文再取得)、
  `OvmfPkg/PlatformDxe/Platform.c`(全文取得、`ExecutePlatformConfig` が動的 PCD
  を設定する経路を確認)、`MdeModulePkg/Universal/Console/GraphicsConsoleDxe/GraphicsConsole.c`
  (全文取得、1280×800 PCD → 800×600 フォールバックの経路を確認)、
  `OvmfPkg/Include/Dsc/OvmfDisplayPcds.dsc.inc`(ArmVirt 既定 1280×800 を確認)、
  `ArmVirtPkg/ArmVirtQemu.dsc`(QemuRamfbDxe + PlatformDxe の 収録を確認)、
  aavmf 0.0.202605 の QEMU_EFI.fd の FVMAIN 解析(手元実施)。
- 確度: **高**。ドライバのモード表・デフォルト・PCD フォールバック経路・
  PlatformDxe の収録と永続化経路はすべて一次資料(edk2 master)またはバイナリ解析で
  確認済み。残る不確実性は「aavmf ビルドで HII フォームが実際に表示され保存されるか」
  の実機確認のみ(文字列は確認済みだがフォームの動作は未検証)。

---

## ハードウェア要件の回避

### 何が問題か

Windows 11 の Setup は TPM 2.0 / Secure Boot / RAM 4 GiB / CPU / 記憶容量 の検査で
通常ブロックされる。VMM は TPM も Secure Boot も持たない。RAM は 4 GiB 化で
RAM 検査要件(4 GiB)を満たす見込みだが、TPM/SecureBoot 検査は回避が必須。

### LabConfig レジストリ回避(主案)

Setup の windowsPE 段階で `HKLM\SYSTEM\Setup\LabConfig` に以下の DWORD 値を書くと
各検査が迂回される:

| 値                   | 回避する検査   |
|----------------------|----------------|
| BypassTPMCheck       | TPM 2.0        |
| BypassSecureBootCheck| Secure Boot     |
| BypassRAMCheck       | RAM 容量        |
| BypassCPUCheck       | CPU             |
| BypassStorageCheck   | 記憶容量        |

- 出典: コミュニティ実績多数(Rufus の実装も同キーを書く)。Microsoft 公式文書は
  存在しない(**UNVERIFIED** として扱う)。25H2 系では「全キーが必要」という報告、
  cwfrazier(2026-05)の「TPM ゲートが windowsPE autounattend パスの前に発火する」
  という報告がある。逆に言えば autounattend.xml をメディアに置く方法は
  時系列的に間に合わない可能性があり、**キーボード注入が第一候補**の根拠になる。
- 確度: **高**(26100/26200 系での動作報告)。26300 個別の検証はこれから。

### 入力経路の現状と keyboard-injection 実測(第一候補)

Shift+F10 の入力可否が鍵。現状の実装(`main.swift` / `USBKeymap.swift`):

- stdin の生バイトは `readStandardInput`(`main.swift:2546`)が poll で読み、
  `TerminalKeyDecoder` で1キーずつ USB HID に変換する(`USBKeymap.swift:143` `feed`)。
- F1–F4 は `ESC O P/Q/R/S`、F5–F12 は `ESC [ n ~` 形式で受理
  (`USBKeymap.swift:235-242`)。F10 は `ESC [ 21 ~`。
- `pressOnKeyboard`(`main.swift:2607`)は `key.shift == true` のキー(大文字記号等)
  は Shift(leftShift=0xE1)を押してから離す合成を既に行う。つまり
  **Key 構造が shift フラグを持つ合成は実装済み**。
- ただし `TerminalKeyDecoder` は**修飾キー付き chord(ESC [ 1;2P のような
  「~;修飾」パラメータ)を意図的に落とす**(`USBKeymap.swift:211-215` のコメント:
  "Parameters with modifiers … are dropped whole")。多くのターミナルは
  Shift+F10 を `ESC [ 21;2~` として送るので、**素の F10 は入力できるが
  Shift+F10 はそのままでは入力できない**。
- 対処:
  1. まず**素の F10** を送って効くか実測する(Setup の一部画面では F10 単体で
     同様の働きをする場面があるかは実際の画面次第)。
  2. 効かない場合は `key(forControlSequence:)`(`USBKeymap.swift:205`)の失敗を
     拡張し、`21;2` パラメータ(Shift+F10)を `Key(usage: f1+9, shift: true)` に
     拡張する(修飾付きパラメータを `Key.shift` に落とす、low-code)。
     `USBKeymapTests.swift` に chord のテストを追加すれば既存の TDD サイクル
     (Red → Green → Refactor)で進められる。
  3. cmd が開いたら `reg add "HKLM\SYSTEM\Setup\LabConfig" /v BypassTPMCheck /t REG_DWORD /d 1 /f`
     等5行を1文字ずつ改行で送る。`pressOnKeyboard` は文字ごとに Shift を
     合成するので、ASCII の手入力相当はそのまま動くはず。
     cmd のキーマップ(US 配列)を想定し、コマンドは ASCII 限定とする
     (JIS 配列の記号の違いが出ないように)。

### 2つ目の USB 大容量記憶(autounattend.xml)は第二候補

- FAT32 イメージに `autounattend.xml` を置き、USB 大容量記憶として接続する。
  VMM 側は `--usb-cdrom` と同じ `USBMassStorageBOT` を流用でき、low-code で
  `--usb-storage <img>` オプションを足せる見込み(`main.swift` オプション解析
  + `USBMassStorageBOT(media:)` の2か所)。
- ただし autounattend の windowsPE パスで LabConfig を書くには
  `RunSynchronousCommand`(reg add そのもの)か `Microsoft-Windows-Setup` の
  コンポーネントで実現する必要があり、xml に прямъに LabConfig ブランチを
  書く形式は公式化されていない(コミュニティ形式)。さらに 25H2+ では TPM ゲートが
  windowsPE パスより先に発火するという報告(cwfrazier 2026-05)があり、
  検出のタイミング次第では効かないリスクがある。**あくまで第二候補**。
- 確度: 中(実装は低コスト、効果は時系列リスクあり)。

### `setup.exe /product server`

26100/26200 系では機能しており、Canary 27686+ でブロックされた報告に対し
26300 は 27686 未満なので機能する可能性がある。ただし Setup 画面ではなく
ISO 内の `setup.exe` を UEFI シェル/ファイルマネージャー操作で実行する必要が
あり、本 VMM(シェルなし aavmf)では現実的でない。記録のみ。
- 確度: 中。

**結論**: 回避は「キーボード注入で LabConfig を書く」が主案。そのための
Shift+F10 合成が現状の `USBKeymap.swift` では chord 送り出しに対応していない
可能性が高いので、まず素の F10 と `ESC [ 21;2~` の実測を行い、必要なら
`key(forControlSequence:)` の拡張(low-code、テスト追加)を行う。

---

## CPU の ID レジスタ

### 何が問題か

Windows 11 24H2 以降(26100+、従って 26300 も)は ARMv8.1 の LSE atomics
(`ID_AA64ISAR0_EL1.Atomic` bits [23:20]、FEAT_LSE、"From Armv8.1, the value 0b0000
is not permitted")をハード要件とするという解析・報告がある。ARMv8.0 止まりの
CPU では 26100+ が起動せず、最後に動いたのは ~25163 というコミュニティ分析。
Apple Silicon は M1 で ARMv8.4 系、M4 ではそれ以上であり、`ID_AA64ISAR0_EL1.Atomic`
は非ゼロで公開される。HVF は ID レジスタ値を実装のまま pass-through する設計
(後述の例外を除く)なので、ゲストはホスト相当の値を見る。したがって **LSE は
何もしなくても満たされる**。

### 前提として確認済みの VMM 側の対応(実装済み、追加不要)

1. **PMUVer=0**: `main.swift:2665-2678`。`ID_AA64DFR0_EL1.PMUVer` (bits [11:8]) を
   0 にクリアして告知。`v4-research-xhci-pmu.md` の決定どおり、EL2 は無効のまま
   PMU レジスタアクセスは VMM へのトラップで RAZ/WI 処理。
2. **MPIDR_EL1 = 0x8000_0000|i**: `main.swift:2661-2662`。MADT の GICC エントリと
   一貫する(`vCpuIndex(forMPIDR:)`、`main.swift:2945`)。

### 残る検討事項

3. **vCPU 間一貫性と P-core pinning**: `CTR_EL0`(キャッシュ特性)・`MIDR_EL1` 等は
   HVF の `hv_vcpu_set_sys_reg` で設定できない項目であり、ホストのコア値が
   そのまま見える。Apple Silicon の P-core と E-core ではこれらが異なる値を
   持つ可能性があり、スケジューラーが vCPU スレッドをコア間で移動すると
   vCPU 間の ID 値に不整合が生じる理論上のリスクがある。Windows カーネルは
   per-CPU の ID 値が一致することを仮定する。予防措置として vCPU スレッドを
   P-core に固定する pthread affinity(`pthread_threadid_np` + `thread_policy_set` の
   `THREAD_AFFINITY_POLICY` に Apple Silicon の QoS ふうの形、または QoS クラス
   `qos_class_set_qos_class` で userInteractive に上げる)が low-code で可能
   (`main.swift` vCPU スレッド起動部)。`v4-research-xhci-pmu.md` も
   「`CTR_EL0` は設定できないので vCPU を P コアに寄せる」と同じ結論を記録済み。
   - 出典: `v4-research-xhci-pmu.md` §採る判断、Apple Developer 文書
     (thread policy/QoS)、Arm ARM の MIDR_EL1/CTR_EL0 の per-core 定義。
   - 確度: **中**(必要性は予防的。Apple Silicon の P/E 間で CTR_EL0 が同一かは
     UNVERIFIED、Windows が不一致で BUGCHECK するかも UNVERIFIED)。
4. **HVF で設定できない ID レジスタ**: `ID_AA64ISAR2_EL1` / `ID_AA64PFR2_EL1` は
   HVF の sysreg 列挙に無く、ホスト値がそのまま見える(`v4-research-xhci-pmu.md`
   の確認どおり)。Apple Silicon の値は Windows 11 24H2+ の必須 features を
   満たしている(同ノートの分析)。追加対応なし。
5. **26300 で追加された ID 要件**: 新たな ID レジスタ要件が 26300 で加わった
   という報告は見当たらない。ホスト pass-through で問題になる種類のものでは
   ないと推定。
   - 確度: 中(報告が無いことの消極証拠のみ)。

**結論**: ID レジスタは LSE を代表とする必須 features が Apple Silicon の
pass-through で満たされており、VMM 側の追加作業は不要。予防的な P-core
pinning(low-code、`main.swift`)だけ任意項目として残る。

---

## その他の障害

Setup 最初の画面までの経路で残るもの・残らないもの:

1. **edk2 USB CD-ROM 列挙の完成(前提条件)**。`--usb-cdrom` で ISO から
   boot.wim が読めないと Setup 自体が始まらない。Linux では実績済み、edk2 は
   別計画(`scratchpad/x-edk2usb.md`)で進行中。ファイルで言えば VMM 側は
   完成済み(`USBMassStorageBOT` / `SCSICDROM` 関連)、edk2 側の修正待ち。
   - 確度: 高(問題の所在は特定済み)。
2. **IORT / PPTT / DBG2**: `ACPI.swift:286/316/350` に実装済みなことを本日確認
   (`table(signature: "IORT"/"PPTT"/"DBG2")`)。追加対応は不要。
   `v4-research-windows-platform.md` の記述(「まだ出していない」)は古い。
3. **warm reset**: 実装済み(`v4e-warm-reset.md`、`WarmResetTests.swift`)。
   Windows Setup は起動中の warm reset で初回画面に戻る経路があるため必須だが、
   追加対応は不要。`--no-reboot` を付けなければそのまま再初期化される。
4. **TPM なし・Secure Boot なし**: 上記 LabConfig で回避。
5. **ネットワークなし**: Setup 最初の画面までは不要。OOBE・アップデートには
   必要(`progress/research-windows-network.md` の NCM 作業が後段で対応)。
   Setup 到達の障害ではない。
6. **NVMe**: 実装済み。インストール先として機能する。OS 側は Windows 標準
   stornvme を想定しており特別な対応は不要の見込み。
7. **RAM 4 GiB 化**: 要件 4 GiB を満たす見込み。BypassRAMCheck は LabConfig に
   入れておけば保険になる。
8. **キーマップ**: USB HID の usage ID は配列非依存。cmd 内で打つコマンドは
   ASCII 限定にすれば実質問題にならない(**UNVERIFIED**: Windows Setup の cmd が
   既定でどのキーマップをロードするかは未検証)。
9. **BGRT(Boot Graphics Resource Table)**: Windows のブートロゴ表示用の表。
   edk2 master の ArmVirt は `BootGraphicsResourceTableDxe` を AARCH64 の
   Components に持つ(`ArmVirtQemu.dsc` を本日確認)。VMM 側で BGRT を出すかは
   Setup 起動には非必須である(前調査でも非必須扱い)。対応しない。
10. **Setup 監視**: `--screenshot`(`main.swift:838` 付近)と SIGUSR1 で PNG を
    保存できる。初回到達の判定に使う。コード変更なし。

**結論**: 本質的に残るのは「edk2 USB CD-ROM の完成(前提)」のみで、VMM 側の
新規コードは LabConfig 用の Shift+F10 合成(low-code)が唯一の有力候補。

---

## 優先順位つきの作業の一覧

| #  | 作業                                                                                       | 触るファイル                                     | 分類        | 優先度 |
|---:|:-------------------------------------------------------------------------------------------|:-------------------------------------------------|:------------|:------|
| 1  | edk2 USB CD-ROM 列挙の完成を待つ(別計画 `x-edk2usb` の完了が本計画の開始条件)                    | (edk2 側、VMM 側は既に完成)                          | blocking dep | P0 |
| 2  | aavmf の HII フォームで 1024×768 を設定し `--vars` に保存されることを確認(操作は stdin キー注入)    | なし(`--vars` ファイルは VMM が再利用)               | 0-code      | P0 |
| 3  | 素の F10、`ESC [ 21;2~`(Shift+F10)が decoder を通るか実測する                                   | なし(実測)                                         | 確認        | P1 |
| 4  | Shift+F10 chord が落とされる場合、`key(forControlSequence:)` に修飾パラメータの key マッピングを追加 | `USBKeymap.swift` + `USBKeymapTests.swift`        | low-code    | P1 |
| 5  | Shift+F10 → cmd → LabConfig の reg add 5 行を送る注入スクリプトと手順書の作成                       | なし(手順書は `notes/` に追加)                       | 0-code      | P1 |
| 6  | `--screenshot` による Setup 画面監視の運用手順化                                            | なし                                               | 0-code      | P1 |
| 7  | vCPU スレッドの P-core pinning(予防措置)                                                   | `main.swift`(vCPU スレッド起動部)                  | low-code    | P3 |
| 8  | (第二候補)`--usb-storage <img>` オプション追加と autounattend.xml の FAT32 メディア注入      | `main.swift` + `USBBOTTests.swift`               | low-code    | P3 |
| 9  | ID レジスタの一貫性確認(P-core pinning 後に winload まで到達したか否かで判断)                   | なし(確認)                                         | 確認        | P3 |

位置づけの説明:

- P0 の2項目は Setup が起動するための前提(HII による解像度固定は Windows の
  表示要件を満たす唯一の 0-code 手段であり、Shift+F10 実測より先に確定させてよい)。
- P1 は LabConfig 注入の成立を確認する一連の実測・小改修。
- P3 は 26300 の Setup 到達後に効いてくる予防項目。

---

## FINAL REPORT

- P0 — edk2 USB CD-ROM 列挙の完成を待つ/確認する( `scratchpad/x-edk2usb.md` の別計画、edk2 側のファイル)。
- P0 — aavmf の OVMF Platform Configuration HII フォームで "Preferred Resolution at Next Boot" に 1024×768 を設定し、`--vars` ファイルへの永続化を確認する(触るファイルなし、0-code)。
- P1 — 素の F10 と `ESC [ 21;2~`(Shift+F10)が `TerminalKeyDecoder` を通るか実測する(なし、実測のみ)。
- P1 — Shift+F10 が落とされる場合、`key(forControlSequence:)` に修飾パラメータ(21;2 等)を `Key.shift` 付きで通す拡張を TDD で足す( `Sources/VMMCore/USBKeymap.swift` + `Tests/VMMCoreTests/USBKeymapTests.swift`)。
- P1 — LabConfig の reg add 5 行を cmd へ注入する操作手順書を作る(なし、手順書は `notes/` に 1 ファイル)。
- P1 — `--screenshot` + SIGUSR1 で Setup 画面の到達を監視する運用手順を整える(なし、0-code)。
- P3 — vCPU スレッドを P-core に固定する thread affinity を足す( `Sources/vmm/main.swift`)。
- P3 — `--usb-storage <img>` オプションを足し、autounattend.xml 入り FAT32 イメージを第2 USB 大容量記憶として接続できるようにする( `Sources/vmm/main.swift` + `Tests/VMMCoreTests/USBBOTTests.swift`)。
- P3 — P-core pinning 後、winload まで到達するかで ID レジスタ一貫性の要否を判断する(なし、確認のみ)。

ドラフトのパス: `/private/tmp/claude-501/-Users-yuki--claude-spares-spare-N9zsZt/bae4187a-9ff0-4654-ad66-430bce34a018/scratchpad/v4f-windows-setup-plan.md`

