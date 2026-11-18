# V4f 追補: Windows Setup がインストールメディアを列挙しない理由（xHCI の観測）

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `9155191`）
観測日: 2026-11-18 / コードは**修正していない**（一時的な計測だけを当てて外した。`git diff` は空）
前回ノート: `v4f-pmu.md`（PMU を入れて WinPE が起動した）、`v4f-windows-setup-plan.md`

## 1. 目的

前回までで Windows 11 ARM64 の WinPE は起動し、セットアップの GUI が出る。
そこで必ず次のダイアログで止まる。

> ハードウェアを表示するにはドライバーをインストールしてください
> コンピューターに必要なメディア ドライバーがありません。DVD、USB、またはハード ディスク
> ドライバーである可能性があります。

つまり **Setup がインストールメディア（USB CD-ROM）を列挙できていない**。
ここでは原因を**観測して特定する**ことだけを行う。修正はしない（修正案は §7）。

決めたこと（依頼の条件）:

- ISO は `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso` を**読み取り専用で開くだけ**。
  コピー・移動・変更はしない。
- 起動は `./run-firmware.sh` 経由のみ。停止は自分が起こした PID か `pgrep -x vmm`。`pkill -f` は使わない。
- ダウンロードなし。ゲストはネットワークに触らせない。
- git の状態は変えない（`add`/`commit`/`stash`/`checkout`/`reset` は一切しない）。
- 計測用のコードは最後に**全部外す**。

## 2. 手段

`Sources/VMMCore/XHCIController.swift` と `Sources/VMMCore/SCSICDROM.swift` に、
環境変数でだけ有効になる一時的なトレースを入れた（観測後に削除済み）。

| 環境変数 | 何を出すか |
| --- | --- |
| `VMM_TRACE_XHCI_GUEST` | コマンド完了コード、PORTSC の書き込みと読み値、MSI の発火、MSI-X 制御、EP0 の Setup/Data/Status TRB、コントロール転送の結果、**イベントリングに渡したイベント**（種類・完了コード・TRB アドレス・residual・ED ビット） |
| `VMM_TRACE_SCSI_CMD` | SCSI の CDB 先頭 13 バイト |
| `VMM_XHCI_BUDGET` | 同一オフセットのトレースを何件まで出すか（ポーリングでログが溢れるのを防ぐ） |

これに加えて、仮説を 1 つずつ試すためのスイッチを一時的に置いた（すべて削除済み）:
`VMM_XHCI_PP`、`VMM_XHCI_PLS_U0`、`VMM_XHCI_CTRL_SHORT_OK`、`VMM_XHCI_RESIDUAL`、`VMM_XHCI_CTRL_ED`。

**注意**: 既存の `VMM_TRACE_XHCI=1`（BAR の全アクセスを出す）は**使っていない**。
1 回だけ試したところ、ゲストが遅くなりすぎて cdboot の `Press any key` の窓を逃した
（`BdsDxe: failed to start Boot0002 ... No mapping` のあと PSCI SYSTEM_OFF）。
この失敗は計測手段の問題であって VMM の不具合ではない。

## 3. 手順

- 起動: `./run-firmware.sh <新しい vars> --memory-mib 4096 --cpus 4 --nvme <v4f-nvme.img> --usb-cdrom <ISO> --usb-input --screenshot …`
- ISO は読み取り専用でしか開いていない（ログに `4246045 sectors of 2048 bytes, read-only`）。
- 標準入力は FIFO。起動直後から 0.5 秒ごとに `\r` を送り続ける（`Press any key` の窓は 5 秒程度）。
- 10 秒ごとに `SIGUSR1` で ramfb を落とし、`v4f-winmedia<N>-<M>.png` にコピー。
- 停止はすべて自分が起こした PID への `SIGTERM`。各実行のあと `pgrep -x vmm` は 0 件。

| 実行 | 内容 | 長さ |
| --- | --- | --- |
| `v4f-winmedia2` | ベースライン（ゲスト側トレースのみ、Shift+F10 も試す） | 306 s |
| `v4f-winmedia5` | HCRST 後だけに絞った BAR トレース（レジスタ手順の取得） | 177 s |
| `v4f-winmedia6` | `VMM_XHCI_PP=1` | 177 s |
| `v4f-winmedia8` | `PP=1` + `CTRL_SHORT_OK=1` | 177 s |
| `v4f-winmedia9` | `PP=1` の再確認 | 155 s |
| `v4f-winmedia10` | `PP=1` + `PLS_U0=1` | 155 s |
| `v4f-winmedia11` | `PP=1` + `RESIDUAL=1` | 155 s |
| `v4f-winmedia12` | `PP=1` + `RESIDUAL=1` + TRB の生ダンプ | 154 s |
| `v4f-winmedia13` | `PP=1` + `CTRL_ED=1`（実装にバグがあり edk2 側を壊した。§4.6） | 133 s（中断） |
| `v4f-winmedia14` | `PP=1` + `CTRL_ED=1`（修正後） | 177 s |
| `v4f-winmedia15` | 14 の再確認 | 154 s |

## 4. 結果

### 4.1 止まった画面（再現）

`v4f-winmedia2-13.png`（および `v4f-winmedia2-14..34.png` の同 md5 の列）がダイアログ。
`38995087…` という md5 は「画面が変わっていない」の目印として以後使い回した。

観測した段階（`v4f-winmedia14`、10 秒ごと）。同じ画面を `v4f-winmedia-1..5.png` に順番で置いた。

| 画像 | 段階 | 時刻 |
| --- | --- | --- |
| `v4f-winmedia-1.png`（14 の shot 1） | `Press any key to boot from CD or DVD.` | 12 s |
| `v4f-winmedia-2.png`（shot 3） | TianoCore のロゴ（WinPE へ） | 34 s |
| `v4f-winmedia-3.png`（shot 4） | edk2 のスプラッシュ | 45 s |
| `v4f-winmedia-4.png`（shot 5） | `winpeshl.exe` の黒いウィンドウ | 56 s |
| `v4f-winmedia-5.png`（shot 8） | 目的のダイアログ | 89 s |

### 4.2 Shift+F10 はゲストに届かない（負の結果）

コマンドプロンプトを出して `pnputil` などで機器の状態を見る計画は**失敗した**。
`ESC[21;2~`（Shift+F10）を送ったあと 5 行のコマンドを打っても、スクリーンショットの md5 は
`38995087…` のままで、プロンプトは一度も現れなかった。

`USBKeymap.swift` の `key(forControlSequence:)` は `ESC[21;2~` を Shift+F10 に写しているので、
写像より後ろ（キーボードのレポート経路か、WinPE 側が受け取らないか）が原因。
**この経路は今回の原因調査には使えない**ので、以降は VMM 側の観測だけで進めた。

### 4.3 決定的な事実: ベースラインでは Windows が SCSI コマンドを 1 つも出していない

ベースライン `v4f-winmedia2.log` の SCSI コマンドは **11 451 件、すべて edk2 のもの**だった。

| オペコード | 件数 | 発行元 |
| --- | --- | --- |
| `0x28` READ(10) | 10 800 | edk2（ISO を読んでいる） |
| `0x00` TEST UNIT READY | 325 | edk2 |
| `0x25` READ CAPACITY | 325 | edk2 |
| `0x12` INQUIRY | 1 | edk2 |

最後の SCSI コマンドはログの 11519 行目で、**Windows が動き出す前**。
つまり Setup は「CD-ROM の中身が読めない」のではなく、
**そもそも USB マスストレージ機器として認識できていない**。

### 4.4 xHCI の会話（どこまで成功し、どこで壊れたか）

`v4f-winmedia5.log`（HCRST 後だけの BAR トレース）で、Windows のレジスタ手順は最後まで取れた。

1. ケーパビリティを読む（`CAPLENGTH=0x40`、`HCIVERSION=0x0100`、`HCSPARAMS1`、`HCCPARAMS1=0x0008_0001`）。
2. `USBCMD=0x2`（HCRST）→ 完了を待つ。
3. MSI-X テーブルを書く（`0x3000=0x8020040`、`0x3008=0x55`）、MSI-X 制御 `0x8000`。
4. `ERSTSZ=1`、`ERDP`、`ERSTBA=0x1087f2000`、`DNCTRL=0x10`、`DCBAAP`、`CRCR`。
5. `IMOD=0xc8`、`IMAN=0x2`、`CONFIG=2`、`USBCMD=0x5`（RUN|INTE）。
6. 全ポートに `PORTSC=0x200`（PP）を書き、在席ポートに `PR` を書く。PRC/PLC をクリア。

ここで **コマンドは 1 つも積まれない**。MSI は届いている
（`msi raise -> 0x8020040 data=0x55` が 12 回。ゲストはイベントを読み、ERDP を進めている）。

なお `[v2] xhci: PCI slot 3 ... MSI-X (expected vector 1, INTID 81 ...)` という起動時の行に対し、
Windows が MSI-X テーブルに書いたデータは `0x55` = **INTID 85** で、81 とは一致しない。
85 も GICv2m の枠（80..143）の中なので配送自体は成立しており、
ゲストが実際にイベントを消費していることも確認できる。**この 4 差の理由は未解明**だが、
少なくとも観測範囲では進行を妨げていないので、原因の候補からは外した（§4.5 の #6）。

**最初に壊れた点**: `HCCPARAMS1` は `PPC=0`（ポート電源スイッチなし）を広告している。
xHCI 1.2 では PPC=0 のとき **PP は読み値が 1 固定**でなければならない
（設計メモ `v4-research-xhci-pmu.md` 57 行・93 行、`v4d-xhci.md` 426/481/491/505 行も同じ）。
ところが `portDwordLocked` は PORTSC の bit 9 を一度も立てていない。実測:

| 状態 | PORTSC の読み値 |
| --- | --- |
| 空ポート | `0xa0` |
| 在席・リセット前 | `0x4a1`（ポート 3 は `0xca1`） |
| PR 書き込み後 | `0x2004a3`（PED=1、しかし PLS は RxDetect=5 のまま、PRC/PLC が立つ） |
| `PP=1` 実験時 | `0x6a1` / `0xea1`、リセット後 `0x2006a3` |

Windows は全ポートに PP=1 を書き、読み返して 0 を見て、そこで諦めていた。

### 4.5 仮説の検証

| # | 仮説 | 実験 | 結果 | 判定 |
| --- | --- | --- | --- | --- |
| 1 | PORTSC が PPC=0 なのに PP=0 を返す（仕様違反） | `VMM_XHCI_PP=1`（在席ポートで PP=1 を返す） | コマンドが 11 件 → 59 件に増え、Enable Slot → Address Device → EP0 GET_DESCRIPTOR → Stop Endpoint → Set TR Dequeue → Disable Slot のループに入った。**「何も起きない」から「descriptor まで進む」に変わった** | **採用**（原因の一部） |
| 2 | ポートの PLS が RxDetect のままで PED=1 と矛盾する | `VMM_XHCI_PLS_U0=1`（有効時は PLS=U0） | 画面 md5・コマンド件数（59）・ループ内容が 9 と完全に同一 | **棄却** |
| 3 | 短いデータ段（64 バイト要求に 18 バイト）を Short Packet で返すのが悪い | `VMM_XHCI_CTRL_SHORT_OK=1`（Success で返す） | ループが変わらない | **棄却** |
| 4 | 閉じるイベントの residual が常に 0 で、ゲストが「64 バイト全部来た」と誤解する | `VMM_XHCI_RESIDUAL=1`（未転送バイトを residual に入れる） | ループが止まり、`event type=32 code=13 residual=46` が **Data TRB のアドレス**で出るようになった（Status TRB ではない）。ここで**別の不具合が見えた** | **棄却**（ただし副産物が決定的） |
| 5 | コントロール TD 中の Event Data TRB を解釈していない | `VMM_XHCI_CTRL_ED=1`（Event Data TRB を跨いで Status まで歩く） | **Windows が Configure Endpoint まで到達し、SCSI INQUIRY を発行した**（§4.6） | **採用**（本当の第二の原因） |
| 6 | GIC の MSI 配送が壊れている | `msi raise` の回数と `hv_gic_send_msi` の戻り値 | 失敗は 1 件も出ておらず、ゲストもイベントを消費している | 棄却 |

### 4.6 第二の原因: Event Data TRB を跨げない

`VMM_XHCI_RESIDUAL=1` の実行（`v4f-winmedia11.log`）で、閉じるイベントが
**Status TRB（`…430`）ではなく Data TRB（`…410`）のアドレス**で出ていることに気づいた。
TRB を生ダンプすると（`v4f-winmedia12.log`、`0x10e184400` から）:

| アドレス | type | 意味 |
| --- | --- | --- |
| `…400` | 2 | Setup Stage |
| `…410` | 3 | Data Stage（`control=0x10c13` → CH=1） |
| `…420` | **7** | **Event Data TRB**（`param=0xffffb3041d407ca0`） |
| `…430` | 4 | Status Stage |
| `…440` | **7** | **Event Data TRB**（`param=0xffffb3041d407ca4`） |

Windows は 1 つのコントロール TD を **Setup | Data(CH) | Event Data | Status | Event Data**
という形で組む。`processControlLocked` は「Data の次は Status」を前提にしているので、
`…420` の Event Data TRB で歩みを止め、Status Stage を見ないまま
「閉じるイベント」を Data TRB のアドレスで出していた。
ゲストから見ると **TD が完了していない**ので、同じ GET_DESCRIPTOR を延々と再試行する。

`VMM_XHCI_CTRL_ED=1`（Event Data TRB を跨ぎ、その `parameter` をイベントの `parameter` に、
移動バイト数を EDTLA にして `ED=1` で返す）にすると、同じ実行で:

```
cmd type=11 slot=1 ...            Address Device
ep0 ... GET_DESCRIPTOR(device, 64) -> dataIn(18)
event type=32 code=13 ... ed=true   ← Event Data TRB で報告
ep0 ... GET_DESCRIPTOR(device, 18) -> dataIn(18)
ep0 ... SET_CONFIGURATION(1) -> noData
cmd type=12 slot=1 ...            Configure Endpoint   ← 初めて到達
[scsi] opcode 12 12 00 00 00 24 00                    ← Windows の INQUIRY
```

`v4f-winmedia14.log` では、edk2 の最後の READ(10)（46010 行目）より後ろに
**Windows 由来の SCSI コマンドが 12 件**（すべて INQUIRY `0x12`）、
Configure Endpoint が 30 件あった。ベースラインは Windows の区間でどちらも 0 件
（コマンドは edk2 の起動時の 11 件だけで、Configure Endpoint はその中の 3 件）だったので、
これは明確な前進。
`v4f-winmedia15.log` でも同じ数（INQUIRY 12 件、Configure Endpoint 30 件）を再確認した。

ただし **まだダイアログで止まる**（`v4f-winmedia-5.png` = 14 の shot 8、md5 `38995087…`）。
Configure Endpoint → INQUIRY → ポートを無効化（`PORTSC=0x202`）→ 再列挙、を繰り返して終わる。
つまり第二の原因を直すと「メディアとして見え始める」ところまでは行くが、
まだ Setup が「インストールメディア」と認めるには至っていない。

**注意（実験の失敗）**: `v4f-winmedia13` では私の実装にバグがあり、Event Data TRB を
使わないゲスト（edk2）のコントロール転送まで Event Data 経路に倒してしまった。
その結果 edk2 の USB ブートが壊れ、ファームウェアのブートメニュー（言語選択）に落ちた。
`CTRL_ED` は「Event Data TRB が実際にあるときだけ」効くように直してから 14 を回している。
**この 13 の画面は VMM の性質ではなく、私の計測コードの欠陥**なので記録として区別しておく。

## 5. 何が残っているか（推測、未検証）

14 では Configure Endpoint が成功し、INQUIRY に答えたあとで Windows が**自分からポートを無効化**する
（`port3 w v=0x202` = PED を 1 書き込み = RW1CS でリンクを落とす）。
これは「このデバイスは使わない」という判断なので、その手前の応答にまだ問題があるはず。
候補（いずれも**未検証**）:

- INQUIRY の応答内容（`v4f-winmedia14` ではデータ段 36 バイト・残り 499 → CSW まで到達している）。
  Peripheral Device Type が CD-ROM（5）になっているかは、この実行では確認していない。
- バルク転送の残余の扱い（`event type=32 code=13 ... residual=499`）。
  BOT の residue と xHCI の residual の対応がずれている可能性。
- `PORTSC` の PLS。仮説 2 は棄却したが、それは「ループが変わらなかった」だけで、
  PED=1 と PLS=RxDetect の同居が仕様上正しいかは別問題。

## 6. 結論

- Setup がメディアを列挙しない直接の理由は、**ベースラインで Windows が SCSI コマンドを
  1 つも出していない**こと（11 451 件はすべて edk2 のもの）。
- その手前で xHCI の会話が 2 か所で切れている。
  1. `HCCPARAMS1` が `PPC=0` なのに `PORTSC.PP` が 0 を返す（仕様違反）。直すと descriptor まで進む。
  2. コントロール TD に挟まる **Event Data TRB（type 7）** を解釈せず、TD を完了させない。
     直すと Configure Endpoint と INQUIRY まで進む。
- 両方を直しても、まだ Setup はメディアと認めない（§5 の残件）。
- Shift+F10 は VMM 側では到達できず、ゲスト内の機器状態を直接見る手段には使えない。

## 7. 修正案

いずれも**この作業では実装していない**（観測のみ）。行番号は HEAD `9155191` のもの。

1. **`Sources/VMMCore/XHCIController.swift` `portDwordLocked`（623 行〜）**
   `PPC=0` を広告している以上、在席・非在席にかかわらず `PORTSC` の bit 9（PP）を 1 で返す。
   現在 `PortBits.empty`（`0xA0`）と `PortBits.connected`（`0xA1`）が PP を含んでいないので、
   両方に `1 << 9` を足すのが最小の変更。`handlePortWriteLocked` 側は PP の書き込みを
   捨ててよい（読み値が固定なので一致する）。
2. **`Sources/VMMCore/XHCIController.swift` `processControlLocked`（1413 行〜）**
   Data Stage と Status Stage の間に現れる `XHCITRBType.eventData` を読み飛ばさず消費し、
   その `parameter` を Transfer Event の `parameter` に、移動バイト数を EDTLA（`status`）に、
   `isEventData` を立てて報告する。`eventDataTransferred` の持ち方については
   `reportEventDataLocked`（1990 行付近）と同じ規則に合わせる。
   あわせて「閉じるイベント」の residual を `totalDataCapacity - written` にする
   （現在は常に 0。§4.5 の #4 で、これが無いと短いデータ段の長さがゲストに伝わらない）。
3. **`Tests/VMMCoreTests/` に回帰テストを足す**
   `XHCIRing`/`XHCIController` の既存テストの流儀で、
   (a) PPC=0 のとき在席・非在席ポートの PORTSC bit 9 が 1 であること、
   (b) Setup | Data(CH) | Event Data | Status | Event Data の TD が
   Event Data TRB のアドレスで ED=1 のイベントを出して完了すること、
   の 2 件を固定する。どちらも今回の観測がそのまま期待値になる。
   **注意**: `XHCIControllerTests.swift` の 670 行目と 706 行目は、いま
   「空ポートは `0x0000_00A0`」を期待値にしている。1 を入れると `0x0000_02A0` になるので、
   この 2 か所（と 700 行目のテスト名）も同じ変更で直す必要がある。

## 8. 成果物

- 画像: `scratchpad/v4f-winmedia-1..5.png`（5 枚が §4.1 の段階、`v4f-winmedia-5.png` がダイアログ）、
  `scratchpad/v4f-winmedia2-13.png`（ベースラインのダイアログ）
- ログ: `scratchpad/v4f-winmedia2.log`（ベースライン、SCSI 11 451 件すべて edk2）、
  `scratchpad/v4f-winmedia5.log`（レジスタ手順）、`v4f-winmedia9.log`（PP=1 のループ）、
  `v4f-winmedia11.log`（residual で Event Data の存在に気づいた実行）、
  `v4f-winmedia12.log`（TRB の生ダンプ）、`v4f-winmedia14.log` / `v4f-winmedia15.log`（Event Data 対応後）
- 実行スクリプト: `scratchpad/v4f-winmedia2-run.sh`、`v4f-winmedia10-run.sh`、
  `v4f-winmedia14-run.sh`、`v4f-winmedia15-run.sh`
- 計測用コードは**すべて削除済み**。`git diff` は空、`pgrep -x vmm` は 0 件。
