# 残っていた 0x109 / 0x133 と 308 KB の .cab が読めない原因（TRB の torn read）と、その修正

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、main と同じ内容）
観測日: 2026-11-19 / コードは**修正した**（`XHCIRing.swift` と `XHCIController.swift`、
テスト 4 本追加。コミットは依頼側）
前回ノート: `v4f-bigread.md`（TRB 長の 24 ビット仮定）、`v4f-usbstor.md`（一時トレースの入れ方）、
`v4f-pmu.md`（起動引数と Enter の送り方）、`v4f-windows-hang.md`（PC のサンプリング）

## 1. 結論（先に）

**疑い 1 と 2 は同じ原因だった: ゲストが転送リングのスロットを書き換えている最中に、
VMM がその 16 バイトを読んでいた（torn read）。**

Windows は SCSI コマンドごとに**同じ転送リングを使い回す**。リングのスロットを再利用する
とき、ゲストはまず body（parameter / status）を書き、最後に control dword（サイクルビット）を
書いて VMM に所有権を渡す。ところが**コマンドの種類が同じだと control dword の値が前回と
そっくり同じ**（サイクルビットもチェーンビットも IOC も同じ `0x413`）なので、
body を書き終える前でも control dword は既に「VMM のもの」に見える。
そこを VMM が読むと、

```
control  = 新しいコマンドのもの（cycle=1, chain=1, IOC=0, type=Normal）
body     = まだ前のコマンドのもの、またはゼロ埋めの途中
```

という**混合した TRB**ができる。今回のトレースで実際に捕まえた値:

```
TORN addr=0x1158db380 expect=1 a(buf=0x0 len=0 ctl=0x413) b(buf=0x1158db600 len=8 ctl=0x413)
TRB  t=1 dci=3 addr=0x1158db380 buf=0x0 len=0 ... map=0      ← 壊れた TRB をそのまま使用
BADMAP dci=3 addr=0x1158db380 buf=0x0 len=0 type=1 ctl=0x413
```

`a` が 1 回目の読み、`b` が直後の 2 回目の読み。**control は同じ `0x413` なのに body が違う**
＝ 書き込みの途中。この TRB を VMM はそのまま採用し、`buf=0x0 len=0` として扱った
（前回ノートの「ゲストが `buf=0x0 len=2048` を書いた」は、この torn read の見えていた側）。

そして**アドレス 0 は「ゲスト RAM の外」ではない**。ゲスト RAM は `0x40000000` からなので
`0x0` は範囲外で Data Buffer Error になるが、torn read は**範囲内の別のアドレス**を作る:

```
TORN addr=0x1158db9a0 expect=1 a(buf=0x100000000 len=8 ctl=0x413) b(buf=0x1158db600 len=8 ...)
TRB  t=1 dci=3 addr=0x1158db9a0 buf=0x100000000 len=8 ... map=1
W    dci=3 buf=0x100000000 n=8 end=0x100000008 got=8/8    ← 書き込み成功
```

`0x100000000` は guest RAM の**中**（base 0x40000000 から 3 GiB 上）。だから境界検査を通り抜け、
**ゲストのカーネルのデータを 8 バイト黙って上書きする**。これが 0x109
CRITICAL_STRUCTURE_CORRUPTION の候補であり、308 KB の .cab が「ファイルまたはディレクトリが
壊れているため、読み取ることができません」になる原因（壊れた CSW を返して BOT が失敗する）。

修正は **`XHCIRingWalker.peek` が 16 バイトを 2 回読み、一致した組だけを使う**こと。
一致しなければその TRB は**消費せずに残す**（次のドアベルかポーリングで取り直す）。

さらに、転送を実行した後に `step()` がスロットを**読み直していた**のも直した。
読み直しが失敗すると、すでにデータを動かした TRB の位置にウォーカーが留まり、次のドアベルで
**同じ転送をやり直す**（同じバッファにもう一度書く）。読み取った TRB をそのまま渡す
`consume(_ trb:)` を足し、`step()` はその薄い包みにした。

## 2. 決め手（トレースの行）

一時トレース（`VMM_TRACE_BIGREAD`）を当て、`peek` で 16 バイトを 2 回読んで比べ、
食い違ったら前後 20 TRB と直近 80 行（TRB / 書き込み / CBW）を出すようにした
（`v4f-bsod.log`、全 137,512 行）。

同じ実行で **16 件の torn read**、うち **2 件が壊れた TRB として採用**された:

```
68365  TORN addr=0x1158db280 expect=1 a(buf=0x0 len=0 ctl=0x0) b(buf=0x115000000 len=255 ctl=0x413)
68375  TORN addr=0x1158db2c0 expect=1 a(buf=0x0 len=0 ctl=0x0) b(buf=0x0 len=36 ctl=0x413)
68394  TORN addr=0x1158db340 expect=1 a(buf=0x0 len=0 ctl=0x0) b(buf=0x0 len=0 ctl=0x413)
68404  TORN addr=0x1158db380 expect=1 a(buf=0x0 len=0 ctl=0x413) b(buf=0x1158db600 len=8 ctl=0x413)
68406  BADMAP dci=3 addr=0x1158db380 buf=0x0 len=0 type=1 ctl=0x413     ← 採用された
68698  TORN addr=0x1158db9a0 expect=1 a(buf=0x100000000 len=8 ctl=0x413) b(buf=0x1158db600 len=8 ctl=0x413)
68699  TRB    t=1 dci=3 addr=0x1158db9a0 buf=0x100000000 len=8 ... map=1
68700  W      dci=3 buf=0x100000000 n=8 end=0x100000008 got=8/8    ← RAM の中へ書き込み成功
```

読み方:

- **control dword は torn の前後で同じ `0x413`。** これが「サイクルビットを見るだけでは
  所有権を判定できない」ことの実証。前回ノートで「リング上の同じ位置に 4 回中 1 回だけ
  `buf=0x0` が出る」とあったのは、この競合が確率的にしか当たらないため。
- **`0x1158db380` と `0x1158db280` は同じリングの別スロット。** どちらも 1 本前の TRB が
  `buf=0x1158db600 len=8`（CSW 用）で、ゲストがその次を書き込んでいる最中だった。
- **`0x100000000` への 8 バイト書き込みは成功している**（`map=1`）。境界検査は
  「RAM の外か」しか見ないので、RAM の中の誤った場所は止められない。これが静かな破壊。
- 修正後の同じ操作（`v4f-bsod2.log`、トレース付き）では **TORN 0 件 / BADMAP 0 件**。

## 3. 変更

### 3.1 `Sources/VMMCore/XHCIRing.swift`

- **`XHCITRBSnapshot.read`（新規）**。16 バイトを 2 回読み、`first == second` のときだけ採用。
  2 回の間に `usleep(20)` を挟む（最大 8 回）。サイクルビットが期待値でなければ**即 nil**
  （所有権はゲストにあるので、これは torn ではなく「まだ出されていない」）。
- **`XHCIRingWalker.peek`** をこの snapshot 経由にした。従来は 16 バイトを 1 バイトずつ
  読んでいたので、途中で書き換わると必ず混ざった。
- **`XHCIRingWalker.consume(_ trb:)`（新規）**。読み取った TRB をそのまま使って進む。
  `step(memory:)` は `peek` + `consume` の薄い包みとして残した（既存テストの互換）。

### 3.2 `Sources/VMMCore/XHCIController.swift`

`_ = walker.step(memory:)` を **`walker.consume(trb)`** に置き換えた（17 か所。コマンドリング
1 か所を含む）。転送を実行した後でスロットを読み直さないので、読み直しの失敗でウォーカーが
戻ることがなくなり、**同じ転送の二重実行**が起きない。

`processControlLocked` の `collect(_:)` と Status Stage の走査も、手元の TRB を渡す形にした。

### 3.3 テスト

| ファイル | 追加 |
| --- | --- |
| `Tests/VMMCoreTests/XHCIRingTests.swift` | 4 本（下記） |
| `Tests/VMMCoreTests/XHCIControllerTests.swift` | 1 本（`@Suite("xHCI Windows shaped bulk reads")`） |

1. **`A TRB the guest is still writing is never decoded from a torn read`** …
   control は同じで body だけ古い、という 1 回の食い違いを返す読み取り器。snapshot が
   **新しい body** を返すこと（古い `buf=0` を返さないこと）。
2. **`A torn read leaves the TRB queued for the next poll instead of guessing`** …
   毎回違う組を返す（永久に落ち着かない）読み取り器では **nil** を返し、`attempts × 2` 回で
   打ち切ること。
3. **`A TRB the guest has not handed over is not torn and costs one read`** …
   サイクルビットが違うときは **1 回読んで止まる**こと（idle のリングで回り続けない）。
4. **`Consuming a TRB does not re-read the slot the guest may be refilling`** …
   `peek` の後でゲストがスロットを書き換えても、`consume` は**読んだ TRB で進む**こと。
5. **`A torn body pointing at a valid but wrong guest address is never written`** …
   トレースの `buf=0x100000000` の形。stale な body と本物の body を 1 回ずつ返す読み取り器で、
   採用されるのが**本物のほう**であり、stale が指す先（RAM の中）が**触られていない**こと。

## 4. 手順と結果

### 4.1 Red → Green

修正前の読み取り（1 回読んでサイクルビットだけ見る、旧 `peek` と同じ）に戻して先に赤を確認:

```
✘ Test "A TRB the guest is still writing is never decoded from a torn read"
    Expectation failed: (snapshot?.parameter → 0) == (0x4000_2000 → 1073750016)
    Expectation failed: (snapshot?.transferLength → 2048) == 512
✘ Test "A torn read leaves the TRB queued for the next poll instead of guessing"
    Expectation failed: (snapshot → XHCITRB(parameter: 0, status: 2048, control: 1025)) == nil
    Expectation failed: (reads → 1) == (XHCITRBSnapshot.attempts * 2 → 16)
✘ Test run with 3 tests in 1 suite failed after 0.001 seconds with 4 issues.
```

（3 本目の「所有権が無い TRB」は旧実装でも通る。torn の 2 本が赤。）

全体（一時トレースを外したあと）:

```
✔ Test run with 870 tests in 58 suites passed after 0.637 seconds.
```

### 4.2 Windows での確認

すべて同じ起動引数（`--memory-mib 4096 --cpus 4 --nvme v4f-nvme.img --usb-cdrom <ISO> --usb-input`）。
Enter は起動直後の 60 秒だけ。**Setup のボタンは一度も押していない。ISO は読み取り専用で開いただけ。**

| 実行 | トレース | 操作 | 結果（Kimi の読み） |
| --- | --- | --- | --- |
| `v4f-bsod` | あり（修正前） | 308 KB → 71 MB → DISM 2 回 | **TORN 16 / BADMAP 2**。`buf=0x100000000` への 8 バイト書き込みが成功。TianoCore のロゴまで（この実行は Shift+F10 が早すぎて cmd に入れず、その後のキーは無効） |
| `v4f-bsod2` | あり（修正後） | 同上 | **TORN 0 / BADMAP 0**。308 KB `1 個のファイルをコピーしました` / 308,313 バイト、71 MB `1 個のファイルをコピーしました` / 71,304,259 バイト、DISM 2 回 `操作は正常に完了しました` |
| `v4f-bsod3` | **なし**（最終） | 同上 | 308 KB **308,313 バイト**、71 MB **71,304,259 バイト**、DISM index 1（Home 28,066,520,075）と index 2（Professional 28,869,355,775）とも `操作は正常に完了しました`。**BSOD なし** |

Kimi の書き起こし（要点）:

`v4f-bsod3-4.png`（**両方のコピーが成功**）:

```
X:\sources>copy D:\sources\sxs\Microsoft-Windows-InternetExplorer-Optional-Package~31bf3856ad364e35~arm64~~.cab X:\n.cab
        1 個のファイルをコピーしました。
2026/09/14  04:32           308,313 n.cab
X:\sources>copy D:\sources\sxs\Microsoft-Windows-NetFx3-OnDemand-Package~31bf3856ad364e35~arm64~~.cab X:\b.cab
        1 個のファイルをコピーしました。
2026/09/14  04:32        71,304,259 b.cab
```

`v4f-bsod3-6.png`（**DISM 2 回目**）:

```
エディション: Professional
サイズ: 28,869,355,775 バイト
操作は正常に完了しました。
```

**前回まで再現していたこと（事実）**:

- 308 KB の .cab は**毎回失敗**していた（`crc2`）。今回は 3 回中 3 回成功。
- 0x109（DISM の後）と 0x133（71 MB のコピー中）が**実行ごとに揺れて**出ていた。
  今回はトレース付き 2 回・トレースなし 1 回の**どれでも出ていない。**
- ただし **0x133 の原因は特定していない**（§6）。

## 5. 疑い 1〜4 の判定

| # | 疑い | 判定 | 根拠 |
| --- | --- | --- | --- |
| 1 | `buf=0x0 len=2048` の TRB: IDT を通常バッファとして扱う / 別種の TRB を Normal として読む / TD 境界の読み違い | **否定（別の原因）** | Normal TRB に IDT が立った行は **0 件**。isochronous / no-op を Normal と読んだ行も 0 件（`TRB t=` は 1 / 6 / 7 のみ）。TD 境界は前回の修正で一致。真因は**同じスロットの torn read**（§1、`TORN` の行） |
| 2 | 308 KB の .cab の失敗: 特定の転送の形で書き込み先がずれる | **当たり（ただし原因は 1 と同じ）** | 修正後は 3 回中 3 回成功（308,313 バイト）。修正前は同じリング位置で `buf=0x0` の TRB を採用していた（`BADMAP 68406`） |
| 3 | 0x133: イベントリングの満杯 / IMAN.IP / Event Ring Dequeue の更新漏れ / 長いドアベル | **否定（測れた範囲）／本体は不明** | イベントリングは `outstanding` 最大でも 1〜2 / 256、Event Ring Full のラッチ 0 件、`eventQueue` が 2 件以上になった行 0 件、20 ms を超えたドアベル 0 件。**0x133 自体は今回の 3 回で再現しなかった**ので、修正で消えたのか元々確率的なのかは決められない |
| 4 | 0x109: ゲストのコードやデータへの書き込み | **当たり** | `buf=0x100000000`（RAM の中）へ **8 バイトの書き込みが成功**していた（`v4f-bsod.log` 68698〜68700）。torn read が「RAM の外」ではなく「RAM の中の別の場所」を作るのが静かな破壊の正体。修正後は TORN 0 件 |

## 6. 不明として残すこと

1. **0x133 DPC_WATCHDOG_VIOLATION の機序は不明。** 今回の 3 回では再現せず、イベントリングの
   満杯・IMAN の立ちっぱなし・長いドアベルはいずれも観測 0 件だった。次に測るなら:
   (a) 71 MB のコピーを 3〜5 回流して再現率を出す、(b) 再現した回で vCPU の PC サンプリング
   （`v4f-windows-hang.md` の道具）を取り、DPC がどのスピンに居るかを見る、
   (c) `IMOD` を実際に反映していない点（今は保持するだけ）を疑う。
2. **`0x109` が完全に消えたかは 1 回の成功では言えない。** 発生は実行ごとに揺れるので、
   同じ操作を複数回まわして 0 件が続くことを見る必要がある。
3. **ハッシュ一致は依然として未取得。** WinPE に `certutil` / `fc` が無い制約は変わっていない。
   今回はサイズ一致（308,313 / 71,304,259）まで。

## 7. 成果物

- コード: `Sources/VMMCore/XHCIRing.swift`（`XHCITRBSnapshot`、`peek` の作り直し、
  `consume(_:)`）、`Sources/VMMCore/XHCIController.swift`（`step` → `consume` 17 か所）
- テスト: `Tests/VMMCoreTests/XHCIRingTests.swift`（4 本）、
  `Tests/VMMCoreTests/XHCIControllerTests.swift`（1 本）
- この文書: `scratchpad/v4f-bsod-draft.md`
- ログ: `v4f-bsod.log`（**決め手**、修正前のトレース、TORN 16 件）、
  `v4f-bsod2.log`（修正後、TORN 0）、`v4f-bsod3.log`（トレースなしの最終確認）、
  `v4f-bsod-edk2.log`、`v4f-bsod-linux.log`
- 画像: `v4f-bsod-*.png`（修正前、TianoCore）、`v4f-bsod2-*.png`、
  `v4f-bsod3-*.png`（**両方のコピー成功**と **DISM 2 回成功**）、`v4f-bsod-edk2.png`
- 実行スクリプト: `v4f-bsod-run.sh`（トレースあり）、`v4f-bsod2-run.sh`（修正後・トレースあり）、
  `v4f-bsod3-run.sh`（最終・トレースなし）、`v4f-bsod-regress.sh`
- 一時トレース（`VMM_TRACE_BIGREAD`、`BigReadLog`、`TORN` / `BADMAP` / `HIST` の出力）は
  **すべて外した**（`grep -rn "TEMPORARY\|BigReadLog\|BIGREAD" Sources/ Tests/` が 0 件）

## 完了報告

### 原因

**xHCI の転送リングのスロットを、ゲストが書き換えている最中に読んでいた（torn read）。**
Windows は同じリングを使い回し、control dword の値がコマンド間で同一（`0x413`）なので、
body が古いままでもサイクルビットは「VMM のもの」に見える。混合した TRB を採用した結果、
`buf=0x0`（Data Buffer Error → 308 KB の .cab が読めない）や
`buf=0x100000000`（**RAM の中**への 8 バイト書き込み成功 → 0x109 の候補）が起きた。

決め手のトレース行（`v4f-bsod.log` 68404〜68406、68698〜68700）:

```
TORN addr=0x1158db380 expect=1 a(buf=0x0 len=0 ctl=0x413) b(buf=0x1158db600 len=8 ctl=0x413)
BADMAP dci=3 addr=0x1158db380 buf=0x0 len=0 type=1 ctl=0x413
TORN addr=0x1158db9a0 expect=1 a(buf=0x100000000 len=8 ctl=0x413) b(buf=0x1158db600 len=8 ctl=0x413)
W    dci=3 buf=0x100000000 n=8 end=0x100000008 got=8/8
```

### 変えたファイル

| ファイル | 変更 |
| --- | --- |
| `Sources/VMMCore/XHCIRing.swift` | `XHCITRBSnapshot.read`（16 バイトを 2 回読んで一致した組だけ採用、最大 8 回）、`peek` をこれ経由に、`consume(_ trb:)` を追加、`step` はその包み |
| `Sources/VMMCore/XHCIController.swift` | `walker.step(memory:)` → `walker.consume(trb)` 17 か所（転送後の読み直しでウォーカーが戻り、同じ転送を二重実行する穴も塞いだ） |
| `Tests/VMMCoreTests/XHCIRingTests.swift` | +101。torn read 3 本と `consume` 1 本 |
| `Tests/VMMCoreTests/XHCIControllerTests.swift` | +38。RAM の中の誤ったアドレスへ書かないこと |

### Red の出力（1〜3 行）

```
✘ Test "A TRB the guest is still writing is never decoded from a torn read"
    Expectation failed: (snapshot?.parameter → 0) == (0x4000_2000 → 1073750016)
✘ Test "A torn read leaves the TRB queued for the next poll instead of guessing"
    Expectation failed: (snapshot → XHCITRB(parameter: 0, status: 2048, control: 1025)) == nil
```

### swift test の最終行

```
✔ Test run with 870 tests in 58 suites passed after 0.637 seconds.
```

### Windows での結果（Kimi の答えの要点）

- **308 KB の .cab: 成功。** `1 個のファイルをコピーしました`、`308,313` バイト。
  修正前は毎回失敗していた（`crc2`）。今回 3 回中 3 回成功。
- **71 MB の .cab: 成功。** `1 個のファイルをコピーしました`、`71,304,259` バイト。
  前回はこのコピー中に 0x133 が出た。
- **`dism /Get-WimInfo`: 2 回とも成功。** index 1 `Windows 11 Home` 28,066,520,075、
  index 2 `Professional` 28,869,355,775、`操作は正常に完了しました`。
- **BSOD は今回の 3 回で 0 件**（0x109 も 0x133 も出ていない）。ただし 0x133 は元々
  確率的なので、**消えたとは断定しない**（§6）。
- Setup のボタンは押していない。インストールは開始していない。

### 回帰

- edk2（ISO なし、1024 MiB、45 s）: `BdsDxe: No bootable option or device was found.` →
  `BdsDxe: Press any key to enter the Boot Manager Menu.`（前回どおり、Kimi も確認）
- Linux（`run.sh --cpus 2 --usb-cdrom <ISO>`）: `Run /bin/sh as init process` まで前回どおり、
  xHCI を `0000:00:03.0 [5848:0003]` と認識
- どちらも終了後 `pgrep -x vmm` は 0 件

### git diff --stat

```
 .../tools/vmm/Sources/VMMCore/XHCIController.swift |  36 ++++----
 .../tools/vmm/Sources/VMMCore/XHCIRing.swift       |  83 ++++++++++++++---
 .../Tests/VMMCoreTests/XHCIControllerTests.swift   |  38 ++++++++
 .../vmm/Tests/VMMCoreTests/XHCIRingTests.swift     | 101 +++++++++++++++++++++
 4 files changed, 228 insertions(+), 30 deletions(-)
```

### pgrep -x vmm

**0 件。**

## 追記（GLM の敵対的レビュー）

- 判定 (A): 二重読みは本当の原因に当たっている。サイクル状態・Link の Toggle Cycle・Set TR Dequeue Pointer の DCS の扱いは正しく、1 周遅れの筋は作れなかった。競合の本体は `attachLocked` が登録する `pollDevice`（vCPU とは別のスレッド）がリングの先端を読むこと。`0x100000000` は 8 バイトの parameter の下位が旧値・上位が新値という読み手側の裂け目。
- より根本的な直し方（宿題）: 実機と同じく制御の語（バイト 12〜15）を先に読んでサイクルを確かめ、そのあとで本体を読む（読み取りの順序を保証する）。二重読みは不一致のとき最大約 160 µs を NSLock を持ったまま待つ。
- 残りの小さな問題（宿題）: 一括 OUT のドアベルで裂け目と判定して早めに打ち切ると、`awaitingDevice = false` のため pollDevice が読み直さず、storport のタイムアウトまで再開が遅れうる（自己回復はする）。
