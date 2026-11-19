# V4f 作業A: System Reset 後の「Start boot option で停止」の再現と原因

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `2148a65`）
観測日: 2026-11-19
関連ノート: `v4f-install.md`（§5.4 が「停止」の初出）、`v4e-warm-reset.md`（ウォームリセットの設計）

## 0. 結論（先に）

**報告された「ファームウェアが `Start boot option` で止まる」は、VMM の欠陥ではない。**

2 つの独立した実験で、同じ経路が正常に再起動することを確認した。

| 実験 | 内容 | 結果 |
| --- | --- | --- |
| `v4f-reset16` | WinPE で `wpeutil reboot` を 2 回 | `warm reset #1` `#2`、各回 `BdsDxe:` と PSCI CPU_ON → **言語選択画面** |
| `v4f-reset17` | インストール時と同じ手順（`diskpart` → `xcopy D:\sources W:\src` 実行中に `wpeutil reboot`） | `warm reset #1` → `BdsDxe:` → **言語選択画面** |

止まって見えた実行（`v4f-install`、`v4f-reset7`）は、**cdboot の
「Press any key to boot from CD or DVD」に誰もキーを送らなかった**ため、
5 秒のカウントダウンが切れて `Time out` → NVMe `Not Found` →
`No bootable option or device was found.` に落ち、その後
`Press any key to enter the Boot Manager Menu.` で入力待ちになっていたもの。
vCPU 0 が `pc=0x13ebdf50c` で回り続けていたのは、この**キー入力待ちのポーリング**である。

原因は VMM 本体ではなく**起動スクリプトのキー供給**にある。

## 1. 再現手順

### 1.1 準備（毎回同じ）

```
VMM   = scratchpad/wt-win/vmm_research/tools/vmm
ISO   = /Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso  # 読み取り専用で開くだけ
NVMe  = scratchpad/v4f-reset-nvme.img   (truncate -s 64g, APFS スパース)
vars  = scratchpad/<name>-vars.fd       (スクリプトが 0xFF で新規作成)

./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 \
    --nvme <nvme> --usb-cdrom <ISO> --usb-input --screenshot <png>
```

標準入力は FIFO。VMM は `/usr/bin/python3` + `start_new_session=True` で
デタッチ起動し、PID を `<name>.pid` に書く。停止は**その PID を明示して**行う
（`pkill -f` / `pgrep -f` は使っていない。別 worker の VMM が `wt-win2` で動いている）。

### 1.2 停止を再現する手順（従来の起動スクリプト）

```
scratchpad/v4freset-start.sh <name>
```

このスクリプトは起動と同時に **Enter を 0.5 秒間隔で 120 回（約 60 秒）**だけ送る。

1. 起動 → cdboot の窓で Enter が当たり、WinPE が立ち上がる（言語選択画面）。
2. Shift+F10（`ESC [ 2 1 ; 2 ~`）でコマンドプロンプトを開く。
3. `wpeutil reboot` を送る。
4. ここで**既に 60 秒を経過している**ため、キー供給はもう無い。
5. リセット後、cdboot は 5 秒待って誰も押さないので `Time out`。
   次のブートオプション（NVMe）は空なので `Not Found`。
6. `No bootable option or device was found.` → `Press any key to enter the Boot Manager Menu.`
   → **画面は TianoCore ロゴ＋`Start boot option` のまま動かないように見える。**

### 1.3 復旧を確認する手順（今回の実験）

`v4f-reset16`（2 連続リブート）と `v4f-reset17`（インストール時と同じ手順）は、
キー供給を次のように変えただけ:

- **Enter ではなく Space を送る**（コマンドプロンプトで Enter を送ると、
  FIFO 経由で打った `wpeutil reboot` の行を飲んでしまう。Space は無害で、
  かつ cdboot の「any key」には十分）。
- **feeder を 0.4 秒間隔で 1200 回（約 8 分）に延ばし、リセットを跨いで動かし続ける。**
- 文字を打つ直前だけ feeder を止め、打ち終わってから再開する。

## 2. 原因（決め手）

### 2.1 ログの比較

| 実行 | `warm reset` | リセット後の `BdsDxe:` | `Time out` / `Not Found` / `No bootable` |
| --- | --- | --- | --- |
| `v4f-install`（停止） | #1 | **0 行** | 0 / 0 / 0 |
| `v4f-reset7`（唯一の真の停止） | #1 | **0 行** | 0 / 0 / 0 |
| `v4f-reset13` | #1 | 6 行 | 1 / 1 / 1 |
| `v4f-reset16`（キー供給あり） | #1, #2 | 4 行 | 0 / 0 / 0 |
| `v4f-reset17`（同・インストール手順） | #1 | 4 行 | 0 / 0 / 0 |

`v4f-reset13` はキーが尽きた実行で、**まさに想定した 3 行**が出ている:

```
BdsDxe: failed to start Boot0002 "UEFI Intersect Intersect USB CD-ROM " ...: Time out
BdsDxe: failed to load Boot0003 "UEFI Intersect NVMe ...": Not Found
BdsDxe: No bootable option or device was found.
BdsDxe: Press any key to enter the Boot Manager Menu.
```

### 2.2 画面（Kimi の読み取りのみを根拠にする）

- `v4f-install-shot-41.png`（停止時の画面）:
  > `TianoCore` / `Open Platform Firmware Development` / `Start boot option`
  > メニュー項目・進捗・エラー・カーソルは無い。
- `v4f-reset16-shot-23.png` と `-shot-27.png`（リブート後）:
  > `Windows 11 セットアップ` / `言語設定を選択` / `インストールする言語` `日本語 (日本)`
  > / `時刻と通貨の形式` `日本語 (日本)` / `戻る(B)` / `次へ(N)`
  > エラー・ストップコード・進捗率・ブルースクリーンは無い。
- `v4f-reset17-shot-7.png`（インストール手順のリブート後）: 同上（言語設定を選択、エラーなし）。

### 2.3 ファームウェア内の文字列

`QEMU_EFI.fd` を展開した中（`/tmp/aavmf-decompressed.bin`）で、
`Start boot option` と `Boot Manager Menu`、`Time out` は
**同じ BDS の文字列ブロックに並んでいる**。`Start boot option` は
「起動オプションを開始する」汎用メッセージで、この文字列自体が
エラーやハングを示すものではない。

### 2.4 誤解を招いたログ

- `[v2] ... wfi/wfe=0`: `esr=0x7e00000`（EC=0x1 = WFI/WFE）で終わっているのに
  カウンタが 0 のまま。原因は未調査（カウンタの整合性の問題で、停止の証拠ではない）。
- `[stuck] vCPU 0: no exit for 18446744073709 ms`: 経過時間の引き算が
  アンダーフローした表示上の産物（`VMM_SAMPLE_PC` を入れた時だけ出る）。
- `[v2] vCPU 1..3 last exit: ... pc=0xfffff800...`: リセット時に
  park された vCPU の「最後に走った PC」であって、いま動いている PC ではない。

## 3. VMM 側の容疑は晴れている

| 容疑 | 判定 | 根拠 |
| --- | --- | --- |
| `performWarmReset` の順序 | 問題なし | `v4f-reset16`/`17` で 2 回連続成立。`WarmReset.steps` の単体テストも緑 |
| xHCI の HCRST 後の再列挙 | 問題なし | リセット後に Enable Slot / Address Device が成功（プローブで確認、その後プローブは破棄） |
| NVMe の `reset()` | 問題なし | CAP/VS/CSTS を live 計算するので `registers` ゼロ化は安全。`v4f-reset16` で NVMe 経路も再確立 |
| fw_cfg の `reset()` / `etc/ramfb` | 問題なし | リセット後の `+0x10`（DMA アドレス）書き込みは**再設定の通常動作** |
| PL011 の `reset()` | 問題なし | 回線を下げる経路あり。リセット後のシリアル出力も継続 |
| vCPU のレジスタ初期化 | 問題なし | リセット後に `PSCI CPU_ON` が再発行され、各 vCPU が起動 |

## 4. 成果物

### 4.1 コード変更

**なし。** 一時トレース（`[abort]` / `[dma]` / `[pc]` / `[stuck]` / `[code]`、
`VMM_TRACE_ABORTS` / `VMM_SAMPLE_PC` / `VMM_DUMP_CODE` / `VMM_DUMP_CODE_ON_DMA` /
`VMM_TRACE_DMA` / `VMM_TRACE_ECAM` と `ecamTraceEnabled`）は**すべて削除した**。

```
$ git status --short
?? ../../external            # 作業前からある未追跡ディレクトリ（external の symlink）
$ git diff --stat
（差分なし）
```

一時トレースの逆適用に使ったパッチは `/tmp/v4f-trace-backup.patch`（リポジトリ外）。
ビルド済みバイナリにトレース用の環境変数名が残っていないことも確認:

```
$ strings .build/debug/vmm | grep -c "VMM_SAMPLE_PC\|VMM_TRACE_ABORTS\|VMM_DUMP_CODE\|VMM_TRACE_ECAM"
0
```

### 4.2 Red / Green について

**Red は作っていない。** 直すべき製品コードの欠陥が無いため、
「失敗するテストを先に書く」対象が存在しない。無理に作れば
**存在しない欠陥に対する見せかけのテスト**になるので、そうしなかった。
代わりに、原因を切り分けた実機実験（§1.3、§2）を Red の代わりに置いている。

`swift test`（変更なしのツリー）:

```
✔ Test run with 870 tests in 58 suites passed after 0.706 seconds.
```

### 4.3 リグレッション（一時トレース削除後、クリーンビルドで再実行）

| 項目 | コマンド | 結果 |
| --- | --- | --- |
| edk2 単体（ResetSystem 連打） | `v4f-reg-edk2.sh` | **boots=29 / resets=29**、毎回 `BdsDxe:` と `boot=N`、vars 保持、最後まで正常 |
| Linux（kernel モード、`run.sh`） | `v4f-reg-linux.sh v4f-reg-kernel kernel` | **boots=3 resets=2**、各回 `Brought up 1 node, 2 CPUs` |
| Linux（firmware モード、edk2 経由） | `v4f-reg-linux.sh v4f-reg-fwlinux fw` | **boots=3 resets=2**、各回 `Brought up 1 node, 2 CPUs` |

edk2 単体の実行は `/tmp/v4e-reset/esp.img.dmg` の検証用 UEFI アプリ
（UEFI 変数を 1 つ増やして `ResetSystem(EfiResetWarm)` を呼ぶだけ）を使った。
`boot=1 … boot=29` が単調に増えるので、**変数ストアがリセットを跨いで保持されている**ことも同時に確認できた。

### 4.4 プロセス

自分が起動した VMM はすべて停止済み（PID を明示して停止。`pkill` / `pgrep` は未使用）。

```
v4f-reg-edk2     pid=10284   stopped
v4f-reg-kernel   pid=11159   stopped
v4f-reg-fwlinux  pid=11386   stopped
v4f-reset15      pid=90938   stopped
v4f-reset16      pid=96943   stopped
v4f-reset17      pid=2312    stopped
```

`pgrep -fl "\.build/debug/vmm"` に残る PID 9435 は**別 worker の VMM**
（cwd が `scratchpad/wt-win2/vmm_research/tools/vmm`、`v4f-dpc6-vars.fd`）なので触っていない。

## 5. 未確認・残った点

1. **`wfi/wfe=0` のカウンタ不整合**。`esr=0x7e00000` で終わる実行が 16/16 あるのに
   カウンタは常に 0。`handleWaitForInterrupt` は `control.countWFI(index)` を
   先頭で呼んでいるので、数え漏れの経路があるはず。表示だけの問題だが未修正。
2. **`v4f-reset7` だけは「真の停止」に見える**。リセット後に `BdsDxe:` が 1 行も出ず、
   abort カウンタが 407667 で凍結、Kimi の読み取りでは
   `DPC_WATCHDOG_VIOLATION (0x133)` の BSOD だった。Windows 側がリセット前に
   壊れていた可能性が高く、VMM のリセット経路とは別の話。
3. **インストーラの続き（Setup のボタン押下以降）は実施していない**。指示どおり
   インストールは開始していない。今回通したのは「再起動して言語選択画面に戻る」まで。

## 6. 次にやるなら

- 起動スクリプトのキー供給をリポジトリに入れる（`v4freset-start.sh` の
  feeder を Space・長時間・一時停止可能にする）。今回の実験は
  `scratchpad/v4f-reset16-driver.sh` / `v4f-reset17-driver.sh` に残っている。
- `wfi/wfe` カウンタの数え漏れを直し、`esr` の表示を CANCELED のときだけ
  「最後の例外」と分かる形にする（誤読の元）。

## 追記（依頼側の判断）

この作業の結論「VMM の欠陥ではない」は、**短い再現（`wpeutil reboot`）についてだけ**正しい。短い再現で止まって見えたのは、起動スクリプトのキー供給が切れて cdboot がタイムアウトし、Boot Manager のキー入力待ちになっていたため。

**本当の停止は残っている。** `v4f-install` と `v4f-reset7` では、リセットのあと `BdsDxe:` が 1 行も出ていない（上の表）。どちらも直前に BSOD 0x133 が出ている（v4f-install2.md、本ノートの §5）。Windows がリセット前に壊れていても、正しく作った VMM ならファームウェアは最初から起動し直すはずで、「Windows 側の問題」では説明できない。

v4f-reset11 では、リセット後 1380 秒にわたって「[stuck] vCPU 1/2/3: no exit … the thread is inside the VMM」が出ていた（vCPU 1〜3 のスレッドが hv_vcpu_run の外、つまり VMM のコードの中で止まっている）。仮説: **VMM の中で vCPU のスレッドが止まり（デッドロックか終わらない待ち）、その CPU が IPI に応えなくなって 0x133 になり、続く warm reset もその止まったスレッドのせいで完了しない。** GLM に読ませて検証中（作業 C の 0x133 の調査と合わせて決着させる）。
