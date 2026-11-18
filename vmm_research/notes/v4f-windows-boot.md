# V4f: Windows 11 ARM64 の ISO を USB CD-ROM から edk2 で起動した観測

作業ディレクトリ: `vmm_research/tools/vmm`（HEAD `d478ab4` を切り離した worktree `scratchpad/wt-win`）
観測日: 2026-11-18 / **コードは無修正**（一時的な観測ログのみを足し、終了時に HEAD へ戻した。`git diff` 0 行）

## 1. 目的

Windows 11 ARM64（ja-jp, build 26300）の ISO を、HEAD の xHCI モデル（IOC の立つ TRB ごとに
Transfer Event を返す修正 `d478ab4` 入り）経由の USB CD-ROM として edk2（AAVMF）に見せ、
BDS が起動候補に出すか、そこから bootmgfw / winload / WinPE カーネルまで進むかを観測する。
修正はしない。どこで止まるかを、PC・MMIO アドレス・SCSI コマンドの列で特定する。

## 2. 環境

- VMM: HEAD `d478ab4`（`swift test` 801 tests / 49 suites すべて pass。最終行は下記）
- ファームウェア: `external/aavmf-0.0.202605/usr/share/AAVMF/QEMU_EFI.fd`（3 MiB）
- 起動: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <64 GiB sparse> --usb-cdrom <ISO> --usb-input`
  - 空の vars（`QEMU_VARS.fd` をコピーせず、VMM に作らせた 768 KiB の 0xFF）
  - NVMe: `scratchpad/v4f-nvme.img`（`mkfile -n 64g`、実体 16 KiB。**ゲストは一度も書いていない**）
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`（8.7 GB / 4 246 045 セクタ）
  - **読み取り専用で開かれることをコードで確認**: `Sources/vmm/main.swift:2246`
    `let descriptor = open(isoPath, O_RDONLY)`。`SCSICDROM` 側も読み出しは `pread`（`SCSICDROM.swift:591`）のみで、
    `write` はバッファへのコピーのヘルパー（`SCSICDROM.swift:653`）。起動ログにも
    `(4246045 sectors of 2048 bytes, read-only)` と出る。ISO のコピー・移動・変更はしていない。
- 端末入力: FIFO を VMM の標準入力につなぎ、必要なキーを書き込めるようにした
  （`readStandardInput` は EOF で抜けるため、書き込み側を常時開いておく）
- 観測用の一時ログ（すべて環境変数で切替、終了時に撤去）:
  `VMM_TRACE_SCSI`（CDB を 16 進で）、`VMM_TRACE_TRB`（消費した TRB の種類・長さ・アドレス）、
  `VMM_TRACE_EP`（ドアベルとイベント）、`VMM_TRACE_BOT`（BOT の位相）、
  `VMM_TRACE_PC`（フォールトした PC のヒストグラム）、`VMM_DUMP_PC`（PC 周辺の命令語）、
  `VMM_TRACE_LR`（LR とスタック）、`VMM_SCAN_IMAGE`（ページ境界の MZ）
- 既存の `VMM_TRACE_XHCI=1`（BAR 全アクセス）と `--trace-mmio-stats` も使った

## 3. 手順

1. `./run-firmware.sh <新しい vars> --memory-mib 4096 --cpus 4 --nvme <sparse> --usb-cdrom <ISO> --usb-input --screenshot …`
2. 20〜40 秒ごとに `SIGUSR1` で ramfb を PNG に落とし、段階ごとにコピーを残す
3. 停止は自分が起こした PID に `SIGTERM`。毎回 `pgrep -x vmm` が空を確認
4. 止まった状態の調査: `--trace-mmio-stats`、`VMM_TRACE_PC` のヒストグラム、SCSI の CDB 列、
   TRB とイベントの列、PC 周辺の命令語
5. 仮説の検証は**環境変数でモデルの挙動だけを切り替える**実験 1 件（`VMM_XHCI_ERDP_CLEARS_EINT`）
6. 終了後、退避しておいたファイルをコピーで戻して `git diff` 0 行を確認し、`swift test` を再実行

## 4. 結果（段階ごと）

### 4.1 USB CD-ROM の列挙と BDS の起動候補 — 成功

```
[v2] usb: keyboard on port 1 (full speed), absolute pointer tablet on port 2 (full speed), HID
[v2] usb-cdrom: /Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso 8492090 KiB (4246045 sectors of 2048 bytes, read-only), port 3
...
BdsDxe: loading Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0)
BdsDxe: starting Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0)
```

`v4d-edk2-usb.md` の「列挙できず `No bootable option or device was found.`」は HEAD では再現しない。
BDS は USB CD-ROM を Boot0002 として**起動した**。ramfb は "Start boot option" と TianoCore ロゴのまま
（`v4f-stage1-bds-start.png`）。

### 4.2 El Torito のブートアプリが ISO から読み込まれる — 成功

SCSI の CDB 列（`VMM_TRACE_SCSI`）から、ISO の読み出しは次の順で進んだ。

```
LBA 0..1           (2 KiB)    ISO の先頭
LBA 16..22        (12 KiB)    PVD / Boot Record / ブートカタログ
LBA 256..263      (12 KiB)    El Torito のブートイメージ（FAT12 の BPB とルート）
LBA 550..552      (4 KiB)     ブートイメージの先頭
LBA 557..1025     (936 KiB)   BOOTAA64.EFI 本体（968 096 バイト = 残り全部）
LBA 1025..1029    (6 KiB)
```

ISO を読んで取り出した `EFI/BOOT/BOOTAA64.EFI` は PE32+ / machine `0xaa64` / subsystem 10（EFI アプリ）で、
中に `BCD` と `Windows` の文字列を含む。**968 096 バイトを最後まで読み切っている**ので、
「ISO からブートアプリを取り出す」段階は完走した。

### 4.3 ブートアプリの実行と ramfb — 画面は動かない

ブートアプリを読み終えた直後（起動から約 50 秒）から、SCSI コマンドが**完全に止まる**
（368 行で一定、100 秒後も同じ）。一方 vCPU 0 は 100 % で回り続け、画面は
"BdsDxe: starting …" のまま変化しない（`v4f-stage3-after-load.png`）。

### 4.4 止まった場所 — xHCI のレジスタを読み続けるポーリング

`--trace-mmio-stats`（19 128 アクセス / 992 アドレス）の上位:

```
[v2]   1. 0x10000044  reads=5233 writes=0 total=5233  (PCI MMIO window+0x44)   ← USBSTS
[v2]   2. 0x10001038  reads=1580 writes=1033 total=2613 (PCI MMIO window+0x1038) ← ERDP 下位
[v2]   3. 0x1000103c  reads=1580 writes=1033 total=2613 (PCI MMIO window+0x103c) ← ERDP 上位
[v2]   4. 0x1000200c  reads=0 writes=998 total=998  (PCI MMIO window+0x200c)     ← DB3（slot 3）
```

フォールトした PC とアドレスの組（`VMM_TRACE_PC`、12 000 回時点）:

```
  0x13f2f37c8 -> 0x10000044: 3080     ← ldr w0,[x0]（USBSTS の読み出し）
  0x13f2f37c8 -> 0x1000103c: 805
  0x13f2f37c8 -> 0x10001038: 805
  0x13f2f37d8 -> 0x10001038: 731      ← str w1,[x0]（ERDP の書き戻し）
  0x13f2f37d8 -> 0x1000200c: 696      ← str w1,[x0]（DB3 のドアベル）
  0x13fc61cb0 -> 0x4000000:  373      ← 変数領域（CFI）の読み出し
```

PC 周辺の命令語（`VMM_DUMP_PC`）は、まさに「読む → `dmb` → `ret`」の関数の並び:

```
  0x13f2f37c8: b9400000   ldr  w0, [x0]
  0x13f2f37cc: d5033dbf   dmb  ld
  0x13f2f37d0: d65f03c0   ret
  0x13f2f37d8: b9000001   str  w1, [x0]
  0x13f2f37dc: d65f03c0   ret
```

つまり**ゲストは xHCI のレジスタを読む・書く・ドアベルを鳴らす、を繰り返すループに居る**。
USBSTS の読み値は常に `0x18`（EINT | PCD）で、**USBSTS への書き込みは 1 回も無い**
（`grep -c "W 0x44 "` が 0）。ERDP への書き込みは 1 033 回あり、ドアベル DB3 は 998 回。
それでも新しい SCSI コマンドは 1 つも出ない。

TRB とイベントの対応（`VMM_TRACE_TRB` / `VMM_TRACE_EP`）は最後まで整合している。最後の 3 つは:

```
[trb] dci 2 at 0x13e958340 type 1 len 31 param 0x478db428 ctrl 0x00000424
[scsi] opcode 0x28  cd=28 00 00 00 04 01 00 00 03 00 00 00 out=0     ← READ(10) LBA 0x401 ×3
[trb] dci 3 at 0x13e9592e0 type 1 len 6144 param 0x13e8c9218 ctrl 0x00000425
[trb] dci 3 at 0x13e9592f0 type 1 len 13  param 0x478db418 ctrl 0x00000425   ← CSW
```

イベントはすべて `code 1`（Success）で、キューに溜まっていない（`queued 0`）。
**VMM 側で未完了の転送は残っていない。** にもかかわらずゲストは次を出さない。

### 4.5 ブルースクリーン・例外・未対応アクセス — 無し

- 停止コード（ブルースクリーン）は出ていない。画面は BDS のテキストのまま
- `unhandled exception`・`data abort without a valid syndrome (ISV=0)`・`hv_vcpu_run failed` は 0 件
- システムレジスタのトラップ 0 件、WFE/WFI 0 件、vtimer 例外 0 件
- 終了時の要約は毎回同じ形:
  `stopped after N s: data aborts=X hvc=2 sysreg traps=0 vtimer=0 wfi/wfe=0`
  （`hvc=2` は PSCI の CPU_ON のぶん）

### 4.6 仮説の検証: EINT が落ちないせいではない

モデルは ERDP 書き込みで `IMAN.IP` を落とすが `USBSTS.EINT` は落とさない（`XHCIController.swift:709` で
USBSTS への書き込みが来たときだけ落とす）。ゲストは USBSTS を書かないので EINT は立ちっぱなしになる。
これが原因かを、**環境変数でモデルの挙動だけを変えて**確かめた
（`VMM_XHCI_ERDP_CLEARS_EINT=1`: ERDP 書き込みで EINT も落とす）。

結果は**同じ**（SCSI 368 行、画面同じ、19 000 回超のフォールト）。EINT は主因ではない。

## 5. 止まった場所と手がかり（要約）

| 項目 | 値 |
| --- | --- |
| 到達した最後の段階 | El Torito のブートアプリ（`BOOTAA64.EFI`、968 KiB）を ISO から**全部読み込み**、実行に入った直後 |
| 画面 | `BdsDxe: starting Boot0002 "UEFI Intersect Intersect USB CD-ROM " …` で固定（TianoCore ロゴ無し、BSOD 無し） |
| 止まり方 | ハング。vCPU 0 が 100 % で、xHCI のレジスタ読み書きとドアベルだけを繰り返す |
| ホットな PC | `0x13f2f37c8`（`ldr w0,[x0]` → USBSTS `0x10000044`）、`0x13f2f37d8`（`str w1,[x0]` → ERDP/DB3） |
| MMIO の偏り | USBSTS 5233 読 / 0 書、ERDP 1580 読 / 1033 書、DB3 998 書 |
| USB の状態 | 全 TRB が Success で完了、未完了の転送なし。最後の CDB は READ(10) LBA 0x401 ×3 |
| 例外 | 無し（unhandled 0、ISV=0 0、sysreg 0） |
| ディスク | NVMe は 16 KiB のまま（一度も書かれていない） |

読み取れること: **VMM の USB スタックはブートアプリの要求を最後まで処理している**。
止まっているのはゲスト（ブートアプリ）側で、xHCI の状態をポーリングしながら先へ進めていない。
EINT が立ちっぱなしでも、それを落とす変更で挙動は変わらなかった。

## 6. 次の一手

1. **止まっているループの呼び出し元を特定する**（最優先）。今回は `LR`/スタックの採取が
   15 000 回・60 000 回のしきい値に届かず取れなかった（フォールトは約 19 400 回で頭打ち）。
   しきい値を 5 000 回に下げるか、最初の 1 回だけで LR とスタック 16 ワードを出す。
   ポーリング関数 `0x13f2f37c8` の呼び出し元が edk2 の `XhcCheckUrbResult` なのか、
   bootmgfw の USB ドライバなのかで、次に読む仕様が変わる。
2. **どのイベントを待っているかを知る**。USBSTS を読むだけでなく、イベントリングの
   中身もゲスト RAM から読める。ERDP が `0x3e950448` まで進んでいるので、
   リング上の最後の TRB と、ゲストが期待する Completion Code を突き合わせる。
3. **ポート状態の変化を疑う**。最後にポートレジスタ（`0x440`/`0x450`/`0x460`/`0x470`）を
   読んでいる（`0x4a3`, `0x4a3`, `0xca3`, `0xa0`）。PCD（Port Change Detect）が立ったままなので、
   Port Status Change Event をゲストが取りこぼしている可能性がある。イベントリングに
   Port Status Change Event（type 34）が実際に載ったかを確認する。
4. **BOT の `REQUEST SENSE` の後始末**。最後の列が `READ(10)` → CSW で終わっており、
   その後の `TEST UNIT READY` / `REQUEST SENSE` が出ていない。デバイスが Hallt していないか
   （`inHalted`/`outHalted`）をログに出して確かめる。
5. 上記で VMM 側の不備が見つかった場合だけ修正する。今回は**修正していない**。

## 7. 成果物

- スクリーンショット: `scratchpad/v4f-stage1-bds-start.png`（BDS が CD-ROM を起動した直後）、
  `scratchpad/v4f-stage3-after-load.png` / `v4f-shot-t*.png`（ブートアプリ読み込み後、変化なし）
- シリアル: `scratchpad/v4f-b.log`（trace 無し）、`v4f-c.log`（xHCI + MMIO 統計）、
  `v4f-f.log`（SCSI + EP）、`v4f-final.log`（SCSI + PC + MMIO 統計）
- 実行スクリプト: `scratchpad/v4f-launch.sh`、`v4f-launch5.sh`、`v4f-final.sh`
- 参考: ISO から取り出したブートアプリ `scratchpad/v4f-bootaa64.efi`（読み取りのみで抽出）
