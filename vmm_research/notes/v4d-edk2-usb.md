# edk2 (AAVMF) が USB CD-ROM に制御転送を出さない原因 — 実起動による観測

作業ディレクトリ: `vmm_research/tools/vmm`（リポジトリ HEAD `ff320f2` を切り離した worktree）
観測日: 2026-11-18 / コードは無修正（一時的な観測ログのみ、終了時に HEAD へ戻した）

## 1. 目的

`v4d-integration.md` §7 の観測（edk2 が xHCI に制御転送を一度も出さず `BdsDxe: No bootable option
or device was found.` で止まる）を、HEAD の VMM を実際に起動して取り直し、止まっている条件を
xHCI モデル側の file:line と仕様／edk2 の該当コードの根拠つきで特定する。修正はしない。

## 2. 環境

- VMM: HEAD `ff320f2`（`swift build` そのまま、`swift test` 780 tests / 47 suites すべて pass）
- ファームウェア: `external/aavmf-0.0.202605/usr/share/AAVMF/QEMU_EFI.fd`（3 MiB、2026-05-28 ビルド）
- 起動: `./run-firmware.sh <新しい vars.fd> --memory-mib 1024 --usb-cdrom /tmp/v4d-small.iso --usb-input`
  - `VMM_TRACE_XHCI=1`（既存の BAR 全アクセス・トレース）
  - 追加で一時的な観測ログ（`VMM_TRACE_USB=1`）: コマンド TRB の種類、ドアベル（番号・DCI・walker 位置）、
    制御転送の setup 8 バイトと各ステージ TRB の IOC/DIR/長さ、イベントリングへ書いた TRB の
    種類・完了コード・TRB アドレス。**実験が終わったら `git checkout -- ...XHCIController.swift` で
    HEAD に戻した（作業ツリーは HEAD と完全一致、`git diff` 0 行）**
- ゲスト: 3 台（port 1 = USB キーボード、port 2 = タブレット、port 3 = USB CD-ROM）
- ISO: `/tmp/v4d-small.iso`（2982 KiB / 1491 セクタ。PVD はあるが **El Torito ブートカタログが無い**、
  後述）

実行は `run-firmware.sh` 経由のみ（`pgrep -f`/`pkill -f` は不使用）。停止は自分が起こした PID に
`SIGUSR1`（スクリーンショット）→ `SIGTERM`。各回の終了後に `pgrep -x vmm` が空であることを確認。

再現用スクリプト: `scratchpad/edk2-run.sh <名前> <秒数>`

## 3. 手順

1. HEAD のまま 150 秒起動（`VMM_TRACE_XHCI=1` のみ）→ `e1.log` / `e1-edk2.png`
2. 制御転送が出ているかをトレースから数える（`[xhci] W 0x2000/0x2004/0x2008/0x200c` のドアベル）
3. 出ていたので、中身を見るために一時的な `[usb]` ログを足して再起動（`e2`〜`e5`）
4. 原因の仮説を検証するため、**モデルの挙動だけを環境変数で切り替える実験**を 2 段階で行う
   - `VMM_XHCI_SETUP_EVENT=1`: Setup Stage TRB にも Transfer Event を返す（QEMU 同様）
   - 同環境変数で Data Stage TRB にも返す
5. `git checkout -- Sources/VMMCore/XHCIController.swift` で HEAD に戻し、`swift test` を再実行

## 4. 結果

### 4.1 HEAD のままでも制御転送は出ていた（§7 の観測はもう古い）

`e1.log` のドアベル書き込み（16 KiB BAR 内の相対オフセット）:

```
  24 [xhci] W 0x2000 w4 v=0x0     ← DB0（コマンドリング）
   6 [xhci] W 0x2004 w4 v=0x1     ← slot 1 の DCI 1
   6 [xhci] W 0x2008 w4 v=0x1     ← slot 2 の DCI 1
   6 [xhci] W 0x200c w4 v=0x1     ← slot 3 の DCI 1
```

**制御転送（ドアベル DCI 1）は 3 スロット × 6 回出ている。** `v4d-integration.md` §7 の
「制御転送を 1 回も発行しない」は、xHCI の不具合が直る前の観測で、HEAD では再現しない。

にもかかわらず edk2 は列挙を完了できず、`BdsDxe: No bootable option or device was found.` で終わる。

### 4.2 各制御転送は成功しているのに、edk2 が 500 ms 待って諦める

`[usb]` ログを足した `e5.log`（HEAD + ログのみ、実験フラグ無し）:

```
[usb    0.181] cmd type 11 slot 1 at 0x7e950010 param 0x7e94f100 ctrl 0x01002c01
[usb    0.181] event -> ring type 33 code 1 slot 1 ep 0 trb 0x7e950010 residual 0
[usb    0.183] doorbell slot 1 dci 1 walker 0x7e953000 cycle true
[usb    0.183] dci1 slot 1 setup 80 06 0100 0000 0008 setupCycle=true setupIOC=true data[0x7e953010 ioc=true dir=true len=8] status[0x7e953020 ioc=true type=4]
[usb    0.183] event -> ring type 32 code 1 slot 1 ep 1 trb 0x7e953020 residual 0
[usb    0.683] doorbell 0 value 0x00000000
[usb    0.683] cmd type 15 slot 1 at 0x7e950020 param 0x0 ctrl 0x01013c01
[usb    0.683] event -> ring type 33 code 1 slot 1 ep 0 trb 0x7e950020 residual 0
[usb    0.683] doorbell 0 value 0x00000000
[usb    0.683] cmd type 16 slot 1 at 0x7e950030 param 0x7e953031 ctrl 0x01014001
[usb    0.683] event -> ring type 33 code 1 slot 1 ep 0 trb 0x7e950030 residual 0
[usb    0.683] doorbell slot 1 dci 1 walker 0x7e953030 cycle true
[usb    0.684] dci1 slot 1: next TRB unreadable at 0x7e953030 cycle=true halted=false stopped=false raw=[00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00]
[usb    0.784] doorbell slot 1 dci 1 walker 0x7e953030 cycle true
[usb    0.784] dci1 slot 1 setup 80 06 0100 0000 0008 setupCycle=true setupIOC=true data[0x7e953040 ioc=true dir=true len=8] status[0x7e953050 ioc=true type=4]
[usb    0.784] event -> ring type 32 code 1 slot 1 ep 1 trb 0x7e953050 residual 0
[usb    1.284] doorbell 0 value 0x00000000
[usb    1.284] cmd type 15 slot 1 at 0x7e950040 param 0x0 ctrl 0x01013c01
```

読み取れること:

- `GET_DESCRIPTOR(Device, 8)` は **成功**（イベント type 32 = Transfer Event、完了コード 1 = Success）し、
  18 バイトの正しいディスクリプタを返している（`12 01 00 02 00 00 00 40 48 58 04 00 00 01 01 02`）。
- ところが edk2 は **0.183 → 0.683 のちょうど 500 ms 待って** Stop Endpoint（cmd type 15）を出し、
  Set TR Dequeue Pointer（type 16）、ドアベル、そして同じ要求を再試行する。3 回で諦める。
- 500 ms は upstream の `XHC_GENERIC_TIMEOUT`（10 s）ではなく、`UsbBusDxe` 側の
  コントロール転送タイムアウトに一致する。

つまり「制御転送が出ない」のではなく、**出した制御転送の完了を edk2 が受理しない**。

### 4.3 原因: 制御転送で Setup Stage TRB の Transfer Event を返していない

モデルは制御転送 1 回につき **Status Stage の TRB アドレスでしか Transfer Event を返さない**。

`Sources/VMMCore/XHCIController.swift:1453-1454`（HEAD）:

```swift
let reportTRB = statusTRB ?? dataEntries.last?.trb ?? setupTRB
let reportAddress = statusTRB != nil ? statusAddress
    : (dataEntries.last?.address ?? setupAddress)
```

イベントを積むのは `:1471`（`.none, .dataAccepted`）と `:1504`（`.dataIn`）の 1 回だけで、
アドレスは常に上の `reportAddress`（= Status Stage、今回の観測では `0x7e953020`）。

edk2 側は 1 つの URB について **始点 TRB と終点 TRB の両方**のイベントが揃って初めて完了とみなす
（upstream `MdeModulePkg/Bus/Pci/XhciDxe/XhciSched.c`, `XhcCheckUrbResult`）:

```c
  //
  // Only check first and end Trb event address
  //
  if (TRBPtr == CheckedUrb->TrbStart) {
    CheckedUrb->StartDone = TRUE;
  }

  if (TRBPtr == CheckedUrb->TrbEnd) {
    CheckedUrb->EndDone = TRUE;
  }

  if (CheckedUrb->StartDone && CheckedUrb->EndDone) {
    CheckedUrb->Finished = TRUE;
    CheckedUrb->EvtTrb   = (TRB_TEMPLATE *)EvtTrb;
  }
```

`XhcCreateTransferTrb` は制御転送で `SETUP_STAGE`（`TrbStart`）／`DATA_STAGE`／`STATUS_STAGE`
（`TrbEnd`）の 3 つを作り、**Setup にも `IOC = 1` を立てる**:

```c
      TrbStart->TrbCtrSetup.IOC           = 1;
      TrbStart->TrbCtrSetup.IDT           = 1;
      TrbStart->TrbCtrSetup.Type          = TRB_TYPE_SETUP_STAGE;
```

観測したゲストの TRB もこの通り（`setupIOC=true`、`data[.. ioc=true]`、`status[.. type=4]`）。
Status Stage のイベントしか返さないので `EndDone` だけが立ち、`StartDone` が永久に立たない。
結果 `Urb->Finished` が false のまま 500 ms のタイムアウトになり、`XhcTransfer` は
`XhcDequeueTrbFromEndpoint`（Stop Endpoint + Set TR Dequeue Pointer + ドアベル）で後始末して
再試行する。これが 4.2 の 500 ms 周期の正体。

xHCI 1.2 §4.9.1 / §6.4.4（Transfer Event）は「IOC が立っている TRB の完了時にイベントを 1 つ
生成する」であり、TRB ごとに 1 イベントが原則。QEMU の `hw/usb/hcd-xhci.c` `xhci_xfer_report()` も
`trb->control & TRB_TR_IOC` を満たす各 TRB についてイベントを積む（Setup のイベントのあと
`reported = 0` に戻して Status のイベントも出す）。つまり**モデルが IOC を無視して 1 回に
まとめているのが仕様からの逸脱**で、Linux は「終点だけで完了」でも通るが edk2 は通らない。

### 4.4 実験: Setup（および Data）のイベントを返すと edk2 は列挙を完了する

一時フラグ `VMM_XHCI_SETUP_EVENT=1` で、Setup Stage（IOC=1）の TRB アドレスにも Transfer Event を
返しただけの実行（`e6.log`）で、edk2 は一気に列挙を進めた:

```
[usb    0.183] dci1 slot 1 setup 80 06 0100 0000 0008 ... status[0x7e953020 ioc=true type=4]
[usb    0.183] dci1 slot 1 setup 80 06 0100 0000 0012 ... status[0x7e953050 ioc=true type=4]
[usb    0.184] dci1 slot 1 setup 80 06 0200 0000 0008 ...   ← Configuration 8 バイト
[usb    0.184] dci1 slot 1 setup 80 06 0200 0000 0022 ...   ← Configuration 34 バイト
[usb    0.184] dci1 slot 1 setup 80 06 0300 0000 0002 ...   ← String LANGID
[usb    0.184] dci1 slot 1 setup 80 06 0300 0000 0004 ...
[usb    0.184] dci1 slot 1 setup 00 09 0001 0000 0000 ...   ← SET_CONFIGURATION(1)
[usb    0.184] dci1 slot 1 setup 80 08 0000 0000 0001 ...   ← GET_CONFIGURATION
[usb    0.185] dci1 slot 1 setup 21 0b 0000 0000 0000 ...   ← class: GET_MAX_LUN
[usb    0.185] dci1 slot 1 setup 21 09 0200 0000 0001 ...   ← class: BOT reset
```

slot 2（タブレット）・slot 3（CD-ROM）も同様に完全な列挙を行い、**final には BDS が
USB CD-ROM のブートオプションを作る**（`e8.log`）:

```
BdsDxe: failed to load Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0): Not Found
BdsDxe: No bootable option or device was found.
```

これは「edk2 が CD-ROM を見つけた」ことの決定的な証拠（デバイス名とパスが出ている）。

ただし `e6`（Setup のみ）では Configure Endpoint コマンドが 1 回も出ず、バルク転送も動かなかった。
Setup・Data・Status の**すべて**に IOC どおりイベントを返した `e8` では、初めて

```
   1 cmd type 12 slot 1     ← Configure Endpoint
   1 cmd type 12 slot 2
   1 cmd type 12 slot 3
   2 cmd type 13 slot 1     ← Evaluate Context
 249 doorbell slot 3 dci 2  ← バルク OUT（CBW）
 415 doorbell slot 3 dci 3  ← バルク IN（データ／CSW）
```

が出て、USB マスストレージの SCSI 読み出しまで到達した。差分は `XhcCheckUrbResult` の
`CheckedUrb->Completed += (TRB.Length - EvtTrb->Length)`（Data Stage のイベントが無いと
`*DataLength` が 0 のまま返る）にも現れている。

### 4.5 残る「Not Found」は xHCI ではなく ISO の性質

`/tmp/v4d-small.iso` を直接調べた結果:

```
16 1 b'CD001'        ← Primary Volume Descriptor あり
17 2 b'CD001'        ← El Torito Boot Record あり（type 2 のまま、中身は Apple の旧形式）
EL TORITO present: False
```

El Torito のブートカタログ（"EL TORITO SPECIFICATION"）が無い、データ専用の ISO なので、
ファームウェアが CD から EFI ローダを引けずに `Not Found` になるのは**モデルの欠陥ではない**。
`v4d-integration.md` の Linux 実験用に作った「小さい ISO」をそのまま使っているため。

## 5. 原因（まとめ）

| # | 事実 | 根拠 |
|---|------|------|
| 1 | HEAD でも edk2 は制御転送（ドアベル DCI 1）を 3 台 × 6 回出す。§7 の「1 回も出さない」は再現しない | `e1.log` の `W 0x2004/0x2008/0x200c` |
| 2 | 各転送は Success で完了しているのに edk2 は 500 ms 待って Stop Endpoint → 再試行 | `e5.log` の 0.183 / 0.683 |
| 3 | 止まる条件は「1 つの制御転送で Setup Stage TRB の Transfer Event が返らないこと」 | `XhciSched.c` `XhcCheckUrbResult` の `StartDone && EndDone` |
| 4 | モデルは IOC を無視して Status Stage の 1 イベントにまとめている | `XHCIController.swift:1453-1454`（`reportAddress`）、`:1471`、`:1504` |
| 5 | Setup のイベントを返すだけで列挙が完走し、BDS が CD-ROM のブートオプションを作る | `e6.log` / `e8.log` の `BdsDxe: failed to load Boot0002 ... USB CD-ROM` |
| 6 | Data Stage のイベントも返すと Configure Endpoint とバルク転送まで進む | `e8.log` の `cmd type 12`、`dci 2/3` |
| 7 | 最後の `Not Found` は ISO に El Torito ブートカタログが無いためで、xHCI とは無関係 | §4.5 の ISO 検査 |

xHCI のレジスタ側（USBCMD.RUN 後の PORTSC、PR 後の PRC/PED/PLS/CSC、Enable Slot/Address Device
の完了コード、イベントリングと ERDP、割り込み）はいずれも健全だった:

```
78:[xhci] W 0x40 w4 v=0x1              ← USBCMD.RUN
79:[xhci] R 0x44 w4 -> 0x18            ← USBSTS: EINT(bit3)+PCD(bit4)
80:[xhci] R 0x440 w4 -> 0x204a1        ← PORTSC 1: CCS+PED+CSC
83:[xhci] W 0x440 w4 v=0x204a1         ← CSC を W1C
84:[xhci] R 0x440 w4 -> 0x4a1          ← CSC が消えた
86:[xhci] W 0x440 w4 v=0x4b1           ← PR を書く
87:[xhci] R 0x440 w4 -> 0x2004a3       ← PR self-clear, PRC(bit21)+PED(bit1)
92:[xhci] W 0x440 w4 v=0x2004a1        ← PRC を W1C
```

`R 0x28 -> 0x401`（PORTSC 1 を 0x4 ずらして読んだ edk2 の挙動）も含め、edk2 の解釈と一致。
`0x4a1` の下位は `CCS=1, PED=1, PLS=5(RxDetect)` で、edk2 の `XhcGetRootHubPortStatus`
（`mUsbPortStateMap` は CCS/PED/OCA/RESET のみを見る）は PLS を速度判定にしか使わないため
問題にならない。**「UsbBusDxe がポートを使えると判定していない」という静的な推測は否定された**
（ポートは正常に扱われ、止まっていたのは制御転送の完了通知）。

## 6. 次の一手（修正はしない、提案のみ）

1. **`processControlLocked` を TRB ごとのイベントに直す**（最小の修正）。制御転送を
   Setup / Data / Status の各 TRB に分解し、`IOC` が立っている TRB ごとに Transfer Event を
   1 つ返す。アドレスはその TRB 自身、`Completed` 用の残長は TRB の `transferLength - 実転送量`。
   QEMU の `xhci_xfer_report()` が同じ構造。
2. 単体テストを足す: 制御転送 1 回で Setup と Status の **2 つ**（Data ありなら 3 つ）の
   Transfer Event が、それぞれの TRB アドレスで出ることを確認する。
3. そのあと `BdsDxe` の `Not Found` を追うなら、El Torito ブートカタログ付きの ISO
   （`xorriso -as mkisofs -eltorito-alt-boot -e ... -no-emul-boot`）で試す。今回の ISO は
   データ専用なので、CD-ROM からの起動可否を xHCI の評価に混ぜないこと。

## 7. 記録物

| ファイル | 内容 |
|---|---|
| `scratchpad/e1.log` / `e1-edk2.png` | HEAD そのまま 150 秒。制御転送 18 回、`No bootable option` |
| `scratchpad/e5.log` | HEAD + `[usb]` ログ。500 ms タイムアウト周期の証拠 |
| `scratchpad/e6.log` / `e6-edk2.png` | Setup のイベントだけ返す実験。列挙完走、BDS が CD-ROM を認識 |
| `scratchpad/e8.log` / `e8-edk2.png` | Setup+Data+Status のイベント。Configure Endpoint とバルク転送まで到達 |
| `scratchpad/edk2-run.sh` | 再現用の起動スクリプト（PID を握って SIGUSR1/SIGTERM） |
| `/tmp/xhci-instrumented.swift` | 観測ログ入りの `XHCIController.swift`（参考。ツリーは HEAD に戻し済み） |

`pgrep -x vmm` は各実行の終了後に空。
