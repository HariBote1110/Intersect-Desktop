# 一括転送の TD で Short Packet のあとの Event Data を正しく報告し、Windows の USBSTOR を開始させた

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、main と同じ内容）
観測日: 2026-11-19 / コードは**修正した**（`XHCIController.swift` と `XHCIControllerTests.swift`。コミットは依頼側）
前回ノート: `v4f-usbstor.md`（原因の診断と修正案）、`v4f-xhciwin.md`、`v4f-pmu.md`（ISO の起動手順と Enter の送り方）

## 1. 目的

`v4f-usbstor.md` §6 の修正案を実装する。Windows は CSW を
「Normal TRB（512 バイト、CH=1、ISP=1）+ Event Data TRB（IOC=1）」の TD で読み、
13 バイトしか返らないので Short Packet になる。従来はその直後に `resetDescriptor()` で
TD の累計を消していたため、末尾の Event Data が **Success / EDTLA 0** を返し、
直前の Short Packet / 残り 499 と矛盾していた。Windows はこれを「TD 未完了」と見て
Reset Device を繰り返し、USBSTOR がコード 10 で止まっていた。

xHCI 1.2 §4.10.1.1・§4.11.5.2 のとおり、**Short Packet が起きたら同じ TD の残りを飛ばして
最後の Event Data TRB まで進み、そこで ED=1・EDTLA=TD の累計・完了コード Short Packet を出す**。
Short Packet の TRB 自身は ISP か IOC があるときだけ報告する（これは従来どおり）。
累計は Event Data を報告し終えてから消す。Event Data が無い TD（edk2・Linux）は今までどおり。

## 2. 環境

- VMM: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <既存 64 GiB> --usb-cdrom <ISO> --usb-input --screenshot <png>`
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （**読み取り専用**で開いた。ログに `4246045 sectors of 2048 bytes, read-only`。
  コピー・移動・変更はしていない）
- ゲスト: Windows 11 Client ARM64 26100.9457 の Setup（WinPE）
- 標準入力は FIFO。起動直後から 0.5 秒ごとに `\r` を 60 秒。`SIGUSR1` で段階ごとに撮影。
- 一時トレース（`VMM_TRACE_BULKED`）は観測後に**全部外した**（§7）。
- 停止は自分が起こした PID への `SIGTERM`（3 秒後に `SIGKILL`）。`pkill -f` / `pgrep -f` は不使用。

## 3. 変更

### 3.1 `Sources/VMMCore/XHCIController.swift`

- `finishDescriptorLocked` に `closingEventData: Bool = false` を足した。
  - **Event Data TRB 自身からの呼び出し**（`processEndpointLocked` の `case eventData`）は
    `closingEventData: true` で呼ぶ。これは必ず TD を閉じる。
  - それ以外の場所（Normal TRB の末尾、短パケット、OUT の末尾）から呼ばれ、かつ
    **`endpoint.descriptorShort` が立ち、次に歩く TRB が Event Data** のときは、
    `resetDescriptor()` をせずに return する（累計・`reportedInDescriptor` を残す）。
    これで Event Data が `reportEventDataLocked` で
    **EDTLA = `descriptorTransferred`（13）・完了コード Short Packet** を報告し、
    そのあと `finishDescriptorLocked(closingEventData: true)` が累計を消す。
- 追加した `nextTRBIsEventDataLocked` は `walker.peek` で次の TRB の型だけを見る。
- **Short Packet のあと残りの Normal TRB を飛ばす**動きは既存の
  `if trb.chain { skipChainedTailLocked(...) }` が担う（`chain` の連なりを
  短パケットで打ち切る）。Event Data は `normal` ではないので、この関数は
  Event Data の手前で止まり、Event Data がそのまま歩かれる。
- 制御 TD（`processControlLocked`）は**一行も変えていない**。制御 TD は
  `reportEventDataLocked(cumulative: true)` を使い、TD の最後に自分で
  `resetDescriptor()` する既存経路のまま。
- Short Packet の TRB 自身の residual（499）と、Event Data の EDTLA（13）は
  別々の欄なので、両方出るのが仕様どおり。**499 の側は変えていない。**

### 3.2 `Tests/VMMCoreTests/XHCIControllerTests.swift`

`@Suite("xHCI transfer events per TRB")` に 5 件を足した（既存の `bulkInSetup` /
`XHCITRB.normal` / `eventData` の書き方に合わせた）。

| テスト | 内容 |
| --- | --- |
| `A short packet before an Event Data TRB still closes the TD with its totals` | 依頼 1a。Normal(512, CH, ISP) + Event Data(IOC) に 13 バイト。イベントは 2 つ（Short Packet/499 → Event Data/ED=1/EDTLA 13/Short Packet）。`isEventData && Success` が**存在しない**こと |
| `A full Event Data TD reports Success with the whole transfer as its EDTLA` | 依頼 1b。512 バイト全部。Event Data だけが Success/EDTLA 512 |
| `A short packet skips the chained tail and reports at the Event Data TRB` | 依頼 1c。Normal 2 つ（CH）の 1 つ目で 1 バイト。2 つ目は IOC 付きでも飛ばされ、Event Data は EDTLA 1/Short Packet |
| `A bulk TD without an Event Data TRB completes at its last TRB as before` | 依頼 1d。edk2/Linux の形。各 TRB が自分の residual（499, 0）で報告 |
| `After the Event Data TRB of a short TD the next TD starts at the next TRB` | 依頼 1e。次の TD が Event Data の次の TRB から歩かれる |

既存テストの期待値は**一つも変えていない**（`swift test` 854 件が全部通る）。

## 4. 手順と結果

### 4.1 Red（先に失敗を確認した）

実装前の状態で新しいテストだけを走らせた。3 件が失敗（依頼 1a・1c・1e）。
依頼 1b・1d は元の実装でも通る（Event Data の前に累計を消していない経路）ので、
回帰を固定するテストとして置いた。

```
✘ "A short packet before an Event Data TRB still closes the TD with its totals"
    Expectation failed: (events[1].completionCode → 1) == (XHCICompletionCode.shortPacket → 13)
    Expectation failed: (events[1].transferLength → 0) == 13
✘ "A short packet skips the chained tail and reports at the Event Data TRB"
    Expectation failed: (events[1].completionCode → 1) == (XHCICompletionCode.shortPacket → 13)
✘ "After the Event Data TRB of a short TD the next TD starts at the next TRB"
    Expectation failed: (events[1].transferLength → 0) == 13
✘ Test run with 13 tests in 1 suite failed after 0.010 seconds with 6 issues.
```

（`completionCode → 1` = Success、`transferLength → 0` = EDTLA 0。前回ノートの
ログ `[te] … code=1 len/res=0 ed=1` と同じ症状がテストで再現した。）

### 4.2 Green

```
✔ Test run with 854 tests in 57 suites passed after 0.891 seconds.
```

### 4.3 Windows で確認（トレース付き、`v4f-bulked-tr.log` / `v4f-bulked.log`）

一時トレース（`[te]` は Transfer Event、`[in]` はデバイスが返したバイト数、
`[cmd] resetDevice`）を当てて 2 回走らせた。CSW 読みの TD は次のように変わった。

変更前（`v4f-usbstor.md` §4.4 の 57363〜57364）:

```
[te] slot=3 dci=3 code=13 len/res=499          ← Short Packet / 残り 499（正しい）
[te] slot=3 dci=3 code=1  len/res=0  ed=1      ← ★矛盾: Success / EDTLA 0
[ep] configureEndpoint slot=3 add=[] drop=[2, 3]
[cmd] type=17 name=resetDevice slot=3          ← Reset Device（計 12 回）
```

変更後（`v4f-bulked.log`）:

```
[te] slot=3 dci=3 code=13 len/res=13 ed=1      ← Event Data: EDTLA 13 / Short Packet
[te] slot=3 dci=2 code=1  len/res=31 ed=1      ← 次の CBW（31 バイト）
[in] dci=3 count=13 len=512                    ← 次の CSW 読み（13 / 512）
[te] slot=3 dci=3 code=13 len/res=13 ed=1
```

トレース 1 本（`v4f-bulked-tr.log`）の集計:

| 項目 | 値 |
| --- | --- |
| `resetDevice` | **0 回**（変更前は 1 本あたり 12 回） |
| `code=13` の `[te]` | 35 件。**すべて `ed=1`**（Event Data 由来）で、`len/res=13`（CSW 読み 4 件）と `len/res=8`（GET_MAX_LUN 1 件） |
| TRB 由来（`ed=1` なし）の `code=13` | **0 件**（ISP を立てていないので、Short Packet の TRB 自身は黙る） |
| SCSI INQUIRY の後 | CSW 読み → 次の CBW が続き、Reset Device も Configure Endpoint(drop) も出ない |

本番（`v4f-bulked.log`、15 分、トレース付き）でも `resetDevice` は **1 回だけ**
（57291 の Data Buffer Error の直後）。`code=17`（Stall）は 0 件。`code=2` は 1 件。

### 4.4 Windows がどこまで進んだか（画像は Kimi の読み取りのみを根拠にする）

本番（`v4f-bulked-main.sh`、15 分、`v4f-bulked-N.png`）:

| 画像 | Kimi の答えの要点 |
| --- | --- |
| `v4f-bulked-1.png` | 真っ黒（文字なし） |
| `v4f-bulked-2.png` | `TianoCore Open Platform Firmware Development`（ロゴ） |
| `v4f-bulked-3.png` | `Press any key to boot from CD or DVD.` |
| `v4f-bulked-4.png` | `Windows 11 セットアップ` / `ハードウェアを表示するにはドライバーをインストールしてください` / `コンピューターに必要なデバイス ドライバーがありません。…`（ドライバー選択ダイアログ） |
| `v4f-bulked-20.png` | 同じダイアログ（文言は `メディア ドライバー`）。**15 分間ここで止まった** |
| `v4f-bulked-21.png` | Shift+F10 で `管理者: X:\windows\system32\cmd.exe`（`X:\sources>`）が開いた |
| `v4f-bulked-22.png` | `pnputil /enum-devices /problem` の結果。**問題のあるデバイスは `ROOT\KDNIC\0000`（0x12）と `ACPI\ARMH0011\0`（0x1C）の 2 つだけ。USBSTOR は出ない** |
| `v4f-bulked-23.png` | 真っ黒（この直後に `PSCI SYSTEM_RESET` → warm reset #1。UEFI が再走） |
| `v4f-bulked-24.png` | `TianoCore … Start boot option`（再走した UEFI） |

追加の確認（`v4f-bulked-probe.sh`、`v4f-bulked-probe-N.png`）。ドライバーのダイアログで
止まったまま Shift+F10 を開き、読み取り専用のコマンドだけを打った:

| 画像 | Kimi の答えの要点 |
| --- | --- |
| `v4f-bulked-probe-3.png` | `fsutil fsinfo drives` → **`ドライブ: D:\ X:\`**（変更前は `X:\` だけだった） |
| `v4f-bulked-probe-4.png` | `fsutil fsinfo drivetype D:` → **`D: - CD-ROM ドライブ`** |
| `v4f-bulked-probe-5.png` | `dir D:\sources` → ボリュームラベル `CCOOMA_A64FRE_JA-JP_DV9`、シリアル `B56B-877C`。`D:\ のディレクトリ` に `ファイルが見つかりません` |
| `v4f-bulked-probe-6.png` | `pnputil /enum-devices /class CDROM` → `USBSTOR\CdRom&Ven_INTERSEC&Prod_VMM_CDROM&Rev_1.0\6&83385b73&0`、`INTERSEC VMM CDROM USB Device`、クラス `CDROM`、**状態 `開始`**、ドライバー `cdrom.inf` |

読み取れること:

- **USBSTOR はコード 10 を出さなくなり、CD-ROM クラスのデバイスとして「開始」した。**
  ドライブレター `D:` が付き、`fsutil fsinfo drivetype` が CD-ROM と答える。
  前回（`v4f-usbstor.md` §4.1）は「USBSTOR コード 10・CDROM クラス 0 件・ドライブは X: だけ」
  だったので、ここは**改善**。
- ただし `dir D:\sources` は「ファイルが見つかりません」で、ISO の中身が見えていない
  （ボリュームラベルとシリアルは読めているので、ファイルシステムの識別までは届いている）。
- Setup の GUI は 15 分間ドライバー選択ダイアログのまま。言語選択にも
  「今すぐインストール」にも進んでいない。**インストールは開始していない**
  （「次へ」「今すぐインストール」は一度も押していない）。
- `pnputil /enum-devices /problem` に USBSTOR が無いので、前回の停止点
  （USBSTOR の起動失敗）は解消した。残っているのは
  `ROOT\KDNIC\0000` と `ACPI\ARMH0011\0` で、どちらもこの VMM の ACPI に
  ノードはあるがドライバーが無いもの（前回ノートと同じ、USB とは別件）。

### 4.5 1 回目の実行で出た BSOD について（事実だけ）

最初の実行（`v4f-bulked-run.sh`、修正後・トレースなし）は 22 s に
`SYSTEM_THREAD_EXCEPTION_NOT_HANDLED (0x7E)` で落ちた
（`v4f-bulked-2.png`、Kimi の読み取り。`v4f-bulked.log` 64 行目に
`PSCI SYSTEM_RESET` → `warm reset #1`）。同じスクリプトの 2 回目以降は
22〜24 s にダイアログまで進み、BSOD は出ていない（`v4f-bulked-run2.out`、
`v4f-bulked-main.out`、`v4f-bulked-probe.out`）。**再現しなかったので原因は特定していない。**
前回のノートでも warm reset は実行ごとに 0〜1 回と揺れていた（`v4f-usbstor.md` §3）。

### 4.6 回帰

| 実行 | 結果 |
| --- | --- |
| edk2 だけ（ISO なし、1024 MiB、45 s） | `BdsDxe: No bootable option or device was found.` → `BdsDxe: Press any key to enter the Boot Manager Menu.` まで**前回どおり**（`v4f-bulked-edk2.log` / `v4f-bulked-edk2-shot.png`） |
| Linux（`run.sh --cpus 2 --memory-mib 2048 --usb-cdrom <ISO> --usb-input`、`usb-storage` を modprobe） | `usb 1-3: Product: Intersect USB CD-ROM` → `usb-storage 1-3:1.0: USB Mass Storage device detected` → `scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM 1.0 PQ: 0 ANSI: 0` まで**前回どおり**（`v4f-bulked-linux.log`） |

どちらも終了後 `pgrep -x vmm` は 0 件。edk2 と Linux は Event Data TRB を使わないので、
新しい分岐（`descriptorShort && 次が Event Data`）を踏まない。

## 5. 結論

- **依頼の修正は入り、テストで固定した。** 一括転送の TD で Short Packet が起きたとき、
  xHC は残りの Normal TRB を飛ばして末尾の Event Data TRB まで進み、
  そこで **ED=1・EDTLA = TD の累計・完了コード Short Packet** を報告する。
  TD の累計は Event Data を報告し終えてから消す。Short Packet の TRB 自身は
  ISP か IOC があるときだけ報告する（残り 499 はそのまま）。
- **Windows の USBSTOR は開始した。** コード 10 は消え、
  `pnputil /enum-devices /class CDROM` が `USBSTOR\CdRom&Ven_INTERSEC…` を
  「状態 開始 / cdrom.inf」と返し、`fsutil fsinfo drives` が `D:` を、
  `drivetype D:` が `CD-ROM ドライブ` を返す。Reset Device の連打も消えた
  （トレース 1 本で 12 回 → 0 回）。
- **ただし Setup の画面はまだドライバー選択ダイアログ。** `dir D:\sources` が
  「ファイルが見つかりません」なので、ISO の中身（`sources\install.wim`）が
  まだ読めていない。USBSTOR の起動失敗という停止点は越えたが、
  ファイルシステムの読み取りで次の壁がある。

## 6. 次の一手

1. **`D:` のファイルシステムを読めない理由を追う。** ボリュームラベルとシリアルは
   読めているのに `dir` が空なので、ISO 9660 のディレクトリ走査（READ(10) の
   LBA・長さ）か、FAT のルート探索で落ちている可能性が高い。
   `VMM_TRACE_*` で SCSI の READ(10) の LBA と length を取り、
   「USBSTOR が最初に読んだ LBA」と「ISO の PVD / ルートディレクトリの LBA」を比べる。
2. `[in] dci=3 count=36 len=0`（`code=2` Data Buffer Error、57290 行）が 1 件ある。
   TRB のバッファアドレスが 0 の TD なので、ゲスト側の組み方の可能性が高い。
   再現するなら `parameter` をログに出して切り分ける。
3. ドライバー選択ダイアログの「参照」から `D:\sources` を選べるようになれば、
   言語選択まで進む見込み。まず 1 を片付けるのが早い。

## 7. 成果物

- コード: `Sources/VMMCore/XHCIController.swift`（`finishDescriptorLocked` と
  `closingEventData`、`nextTRBIsEventDataLocked`）、
  `Tests/VMMCoreTests/XHCIControllerTests.swift`（新規 5 件、既存の期待値は変更なし）
- この文書: `scratchpad/v4f-bulked-draft.md`
- ログ: `v4f-bulked.log`（本番 15 分、トレース付き）、`v4f-bulked-tr.log`（トレースのみ 4 分）、
  `v4f-bulked-edk2.log`、`v4f-bulked-linux.log`、`v4f-bulked-probe.log`、`v4f-bulked-probe2.log`
- 画像: `v4f-bulked-{1..58}.png`（本番）、`v4f-bulked-probe-{1..6}.png`（D: の確認）、
  `v4f-bulked-probe2-{1..4}.png`、`v4f-bulked-edk2-shot.png`
- 実行スクリプト: `v4f-bulked-main.sh`（本番）、`v4f-bulked-run.sh`、`v4f-bulked-trace.sh`、
  `v4f-bulked-probe.sh`、`v4f-bulked-probe2.sh`、`v4f-bulked-regress.sh`
- 一時トレース（`VMM_TRACE_BULKED`、`bulkedTrace`、`[te]` / `[in]` / `[cmd]` の出力）は
  **最後に全部外した**。`git diff` に `TEMPORARY` の行は残っていない（grep 0 件）。

## 完了報告

### 変えたファイル

| ファイル | 変更 |
| --- | --- |
| `Sources/VMMCore/XHCIController.swift` | +24 −1。`finishDescriptorLocked` に `closingEventData` を足し、`descriptorShort` かつ次が Event Data のときは `resetDescriptor()` を Event Data の報告後まで遅らせる。`nextTRBIsEventDataLocked` を追加。Event Data の `case` からは `closingEventData: true` で呼ぶ |
| `Tests/VMMCoreTests/XHCIControllerTests.swift` | +195。`@Suite("xHCI transfer events per TRB")` に 5 件（依頼 1a〜1e）。既存テストの期待値の変更は**なし** |

制御 TD（`processControlLocked`）は変更していない。

### Red の出力（1〜3 行）

```
✘ "A short packet before an Event Data TRB still closes the TD with its totals"
    Expectation failed: (events[1].completionCode → 1) == (XHCICompletionCode.shortPacket → 13)
    Expectation failed: (events[1].transferLength → 0) == 13
```

### swift test の最終行

```
✔ Test run with 854 tests in 57 suites passed after 0.911 seconds.
```

### Windows がどこまで進んだか

- 22〜24 s: `Windows 11 セットアップ` の**ドライバー選択ダイアログ**
  （「ハードウェアを表示するにはドライバーをインストールしてください」/
  「必要なデバイス ドライバーがありません」）。**15 分間ここで止まった。**
  言語選択にも「今すぐインストール」にも進んでいない。インストールは開始していない。
- Shift+F10 で cmd が開いた（`v4f-bulked-21.png`）。
  `pnputil /enum-devices /problem` は `ROOT\KDNIC\0000`（0x12）と
  `ACPI\ARMH0011\0`（0x1C）の 2 件だけで、**USBSTOR はもう出ない**（`-22.png`）。
- 追加プローブ（`v4f-bulked-probe.sh`）:
  `fsutil fsinfo drives` → **`ドライブ: D:\ X:\`**、
  `fsutil fsinfo drivetype D:` → **`D: - CD-ROM ドライブ`**、
  `pnputil /enum-devices /class CDROM` → **`USBSTOR\CdRom&Ven_INTERSEC&Prod_VMM_CDROM&Rev_1.0\6&83385b73&0`、
  状態 `開始`、`cdrom.inf`**。
  ただし `dir D:\sources` は「ファイルが見つかりません」（ボリュームラベル
  `CCOOMA_A64FRE_JA-JP_DV9` とシリアル `B56B-877C` は読めている）。
- xHCI のログ: CSW 読みは `code=13 len/res=13 ed=1` になり、`Success/EDTLA 0` は
  **0 件**。`resetDevice` はトレース 1 本で **12 回 → 0 回**（本番 15 分では 1 回、
  Data Buffer Error の直後のみ）。
- 1 回目だけ 22 s に `SYSTEM_THREAD_EXCEPTION_NOT_HANDLED (0x7E)` で落ちたが、
  以降 4 回は再現していない（原因は未特定）。

### 回帰

- edk2（ISO なし、45 s）: `BdsDxe: No bootable option or device was found.` →
  `Press any key to enter the Boot Manager Menu.` まで前回どおり。
- Linux（`run.sh`、`usb-storage` modprobe）: `usb-storage 1-3:1.0: USB Mass Storage device detected`
  → `scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM 1.0 PQ: 0 ANSI: 0` まで前回どおり。
- どちらも `pgrep -x vmm` は 0 件。

### git diff --stat

```
 .../tools/vmm/Sources/VMMCore/XHCIController.swift |  25 ++-
 .../tools/vmm/Tests/VMMCoreTests/XHCIControllerTests.swift | 195 +++++++++++++++++++++
 2 files changed, 219 insertions(+), 1 deletion(-)
```

一時トレースの残骸は 0 件（`grep -rn "TEMPORARY\|bulkedTrace\|VMM_TRACE_BULKED" Sources/ Tests/` が 0）。
`git status --short` は既存の `?? ../../external` のみ。

### pgrep -x vmm

**0 件。**

## 追記（レビュー後）

- Kimi のレビューで、Short Packet の後に残りの TRB を飛ばす処理が Link TRB で止まる点を指摘された。TD はセグメントを跨いでよい（§4.11.1）ので、Link を通常どおり踏み越えて Event Data まで進むように直し、テスト（Normal | Link | Event Data）を足した。全 855 件が通る。
- 1 回目の起動だけ 22 s で BSOD 0x7E が出た。以降 4 回は再現せず、原因は未特定。
