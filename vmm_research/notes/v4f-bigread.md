# 大きなファイルを読むとデータが壊れ BSOD 0xA になる原因（TRB 長の 24 ビット仮定）と、その修正

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、main と同じ内容）
観測日: 2026-11-19 / コードは**修正した**（`XHCIRing.swift` と `XHCIController.swift`、テスト 2 本追加。コミットは依頼側）
前回ノート: `v4f-toc1.md`（UDF で `D:\sources` は見えるが大きなファイルで 0xA）、
`v4f-bulked.md`（Event Data と Short Packet）、`v4f-usbstor.md`、`v4f-pmu.md`（起動引数と Enter の送り方）

## 1. 結論（先に）

原因は **xHCI の Normal TRB の「転送長」を 24 ビットで読んでいたこと**。xHCI 1.2 の
Transfer TRB の長さは **status のビット 16:0（17 ビット）**で、その上のビット 21:17 は
**TD Size**（この TD の後ろに残っている 512 バイトパケット数、31 で飽和）である。
24 ビットマスクで読むと、Windows が大きな READ で書く

```
status = 0x003E1000   ← 長さ 4096、TD Size 31
```

が **4,067,328 バイト**になる。するとコントローラーは

- 4 KiB のゲストバッファに **65,536 バイト書く**（`0x003E1000` のせいで 64 KiB の
  デバイスデータを 1 本の TRB に流し込む）。**ページの外へ 60 KiB 溢れる。**
- `descriptorLength` が 4,067,328 になり、`descriptorTransferred` 65,536 と食い違うので
  **Short Packet を報告**する。読みは成功しているのに失敗として返る。
- 累計が狂ったまま TD が閉じるので、Event Data の EDTLA も嘘になる。

これが「12 KB は通る／143 KB・3 MB はデータが壊れて 0xA」の説明になる。小さなファイルは
1 ページに収まるので TD Size が 0 になり、24 ビットで読んでも長さが変わらない。

修正は 2 か所:

1. `XHCITRB.transferLength` を **17 ビット**にし、`tdSize` を別のアクセサにした。
   Transfer Event の residual / EDTLA は従来どおり 24 ビットなので `eventResidual` を分けた。
2. 一括 IN で **長さ 0 の Normal TRB**（Windows が TD をページリングに合わせて埋める詰め物）を
   Data Buffer Error にしていたのを、何も動かさない正常な TRB にした。これは 143 KB の
   コピーで出ていた **CRC エラー**の原因。

## 2. 決め手（トレースの行）

一時トレース（`VMM_TRACE_BIGREAD`）を当てて、ドライバーのダイアログから Shift+F10 →
`copy D:\sources\winsetupmon.sys X:\m.sys` を実行した `v4f-bigread-tr.log`。

修正前（57500〜57502）:

```
BIGREAD trb normal dci=3 addr=0x1046f54a0 buf=0x105ec1000 len=4067328 ch=true ioc=false isp=false idt=false rawstatus=0x003e1000
BIGREAD write ok buf=0x105ec1000 count=65536 pend=0 got=65536/4067328
BIGREAD trb ed dci=3 addr=0x1046f54d0 value=0xffffe78f003e5c72 ioc=true acc=65536/4067328 short=true
```

読み方:

- **`len=4067328` が決め手。** ゲストが書いた status は `0x003e1000` で、これは
  「長さ 4096 + TD Size 31」。仕様どおりなら 4 KiB の TRB。
- その 1 本に **65536 バイト**書いている。`buf=0x105ec1000` から 64 KiB なので
  `0x105ed0000` まで書く。ゲストが用意したのは 4 KiB だけなので **60 KiB が範囲外**。
- 同じ TD の Event Data が `acc=65536/4067328 short=true`。
  **読みは成功しているのに Short Packet として報告**している。

同じ実行の 59508〜59509 で 2 回目（別ファイル）も同じ形。トレース全 59,857 行のうち
`rawstatus=0x003e1000` は 2 件で、どちらもこの形だった。

修正後の同じ操作（`v4f-bigread-fix2.log`）では、同じ位置が

```
BIGREAD trb normal dci=3 buf=0x12a7ea000 len=4096 ch=true ioc=false isp=false raw=0x003e1000
BIGREAD write ok buf=0x12a7ea000 count=4096 end=0x12a7eb000 got=4096/4096
BIGREAD trb ed dci=3 value=... acc=4096/4096 short=false
```

になり、**1 本の TRB の書き込みが必ずその長さで終わる**（`end - buf == len`）。
書き込み 24,903 件すべてで範囲外は 0 件。

## 3. 変更

### 3.1 `Sources/VMMCore/XHCIRing.swift`

- `transferLength` … status の **16:0**。設定も 17 ビットに切り詰める。
- `tdSize`（新規）… status の 21:17。読み書きできるが、コントローラーは使わない
  （チェーンを自分で歩くので不要）。**長さに混ざらないことが重要**。
- `eventResidual`（新規）… Transfer Event の residual / EDTLA（23:0）。
  もとの 24 ビットの実装をこちらへ移した。`transferEvent(...)` はこちらを使う。

### 3.2 `Sources/VMMCore/XHCIController.swift`

一括 IN の `case normal` に、**長さ 0 の TRB** の分岐を足した（IN トークンを要求する前）。

- 何も書かず、`descriptorLength` にも足さない（足すと Event Data の EDTLA が狂う）。
- IOC があれば Success / residual 0 を報告、チェーンなら次へ、最後なら TD を閉じる。
- これまでは `slice.isEmpty` を **Data Buffer Error** にしていたので、詰め物の TRB が
  あると TD 全体が失敗し、`copy` が「データ エラー（CRC）」になっていた。

`slice.isEmpty` を buffer error の条件から外した（ゲストが map していないバッファだけが
Data Buffer Error。デバイスが先に尽きた場合は Short Packet）。

制御 TD（`processControlLocked`）と `USBBOT.swift` は**一行も変えていない**。
`USBBOT` の residue 計算（`transferLength - sent`）は今回の原因とは無関係だった
（CSW は全件 `residue=0 status=0`）。

### 3.3 テスト

| ファイル | 追加 |
| --- | --- |
| `Tests/VMMCoreTests/XHCIRingTests.swift` | `A transfer TRB length is 17 bits and TD Size sits above it`（`0x003E1000` → 4096、最大値 `0x1FFFF`） |
| `Tests/VMMCoreTests/XHCIControllerTests.swift` | `@Suite("xHCI Windows shaped bulk reads")` に 6 本（下記） |

一括 IN のテスト（すべて `bulkInSetup` / `XHCITRB.normal` / `eventData` の既存の道具）:

1. **64 KiB を 4 KiB × 16 本 + Event Data**、先頭をページの途中（`buffer + 0x123`）に置き、
   前後と隙間に guard バイト。**TRB の範囲の外に 1 バイトも書かない**こと。
2. **1 つの READ が 2 つの TD に分かれる**（それぞれ Event Data）形。2 つ目の累計と書き込み先。
   TD の間の隙間が無傷であること。
3. **4 GiB を超えるアドレス**（fixture 全体を `0x1_0000_0000` に置く）。
4. **TD Size 31 の 4 KiB TRB**（`0x003E1000` そのもの）。8 本で 32 KiB、EDTLA 32 KiB、範囲外 0。
5. **長さ 0 の Normal TRB** をチェーンに挟む。何も動かさず Data Buffer Error にもならないこと。
6. **Link TRB をまたぐチェーン**（セグメント 2 へ、Toggle Cycle）。

既存テストの期待値は変えていない。ただし `eventResidual` への置換が多数
（`transferLength` を Transfer Event に対して読んでいた箇所）。

## 4. 手順と結果

### 4.1 Red → Green

`transferLength` を 24 ビットに戻して先に赤を確認した:

```
✘ Test "A Windows TD whose first TRB reports TD Size 31 moves only its own 4 KiB"
    Expectation failed: (events[0].completionCode → 13) == (XHCICompletionCode.success → 1)
✘ Test "A transfer TRB length is 17 bits and TD Size sits above it"
    Expectation failed: (trb.transferLength → 4067328) == 4096
```

長さ 0 の TRB のテストも先に赤だった:

```
✘ Test "A zero length Normal TRB inside a chained TD moves nothing and is not an error"
    Expectation failed: (events.count → 0) == 1
```

（イベントが 1 本も出ない＝TD が最初の詰め物 TRB で Data Buffer Error になり、
残りが捨てられていた。実際の `copy` の CRC エラーと同じ形。）

全体:

```
✔ Test run with 865 tests in 58 suites passed after 1.130 seconds.
```

### 4.2 Windows での確認

すべて同じ起動引数（`--memory-mib 4096 --cpus 4 --nvme v4f-nvme.img --usb-cdrom <ISO> --usb-input`）。
Enter は起動直後の 60 秒だけ。**Setup のボタンは一度も押していない。ISO は読み取り専用で開いただけ。**

| 実行 | 操作 | 結果（Kimi の読み） | warm reset |
| --- | --- | --- | --- |
| `v4f-bigread-fixed` | 143 KB コピー → 3 MB コピー → DISM | 143 KB 成功（145,896 バイト一致）、3 MB の途中で BSOD | 1 |
| `v4f-bigread-verify` | 143 KB → 3 MB → DISM | 両方成功。**`dism /Get-WimInfo` が成功**（下記） | 1 |
| `v4f-bigread-hash` | 上と同じ + `certutil`/`fc` | コピー成功。`certutil` `fc` は WinPE に無く「認識されていません」 | 0 |
| `v4f-bigread-hash2` | PowerShell でハッシュ → DISM 2 回 | PowerShell は `WindowsPowerShell\v1.0` にだけあり、起動直後に BSOD | 1 |
| `v4f-bigread-hash4` | 上と同じ | **143 KB で「データ エラー（CRC エラー）」**＝長さ 0 の TRB の不具合 | 0 |
| `v4f-bigread-zero` | 長さ 0 修正後、同じ操作 | **143 KB・3 MB とも成功**、CRC エラーなし、**DISM 成功** | 0 |
| `v4f-bigread-cab` | 71 MB の .cab をコピー | コピー中に BSOD `DPC_WATCHDOG_VIOLATION (0x133)` | 1 |
| `v4f-bigread-crc2` | 308 KB の .cab をコピー | 「ファイルまたはディレクトリが壊れているため、読み取ることができません」 | 0 |
| `v4f-bigread-idle` | 何もせず 185 秒 | ダイアログのまま、reset 0 | **0** |

Kimi の書き起こし（要点）:

`v4f-bigread-verify-5.png`（**DISM が通った**）:

```
X:\sources>dism /Get-WimInfo /WimFile:D:\sources\install.wim
展開イメージのサービスと管理ツール
バージョン: 10.0.26100.9278
イメージの詳細: D:\sources\install.wim
インデックス: 1  名前: Windows 11 Home   サイズ: 28,066,520,075 バイト
インデックス: 2  名前: Windows 11 Pro    サイズ: 28,869,355,775 バイト
操作は正常に完了しました。
```

`v4f-bigread-zero-3.png`（**143 KB と 3 MB のコピーが両方成功**）:

```
X:\sources>copy D:\sources\winsetupmon.sys X:\m.sys
        1 個のファイルをコピーしました。
X:\sources>copy D:\bootmgr.efi X:\t.efi
        1 個のファイルをコピーしました。
```

`v4f-bigread-hash4-3.png`（長さ 0 の修正前、CRC エラー）:

```
X:\sources>copy D:\sources\winsetupmon.sys X:\m.sys
データ エラー（巡回冗長検査（CRC）エラー）です。
```

`v4f-bigread-cab-5.png`:

```
Your device ran into a problem and needs to restart.
Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

`v4f-bigread-verify-8.png`（まだ残っている 0x109）:

```
Stop code: CRITICAL_STRUCTURE_CORRUPTION (0x109)
```

**残っていること（事実）**:

- **DISM は通る**（2 回、index 1 と 2 の両方）。前回の `エラー: 13 データが無効です` は出ない。
- 143 KB と 3 MB のコピーは**成功し、サイズも一致**する（`dir X:\m.sys` が 145,896、
  `dir X:\t.efi` が 3,099,128）。**CRC エラーは長さ 0 の TRB を直してから出ていない。**
- **ハッシュの一致は取れていない。** WinPE には `certutil` も `fc` も無く、
  PowerShell は `X:\windows\system32\WindowsPowerShell\v1.0\` にあるが、そこを叩いた実行
  （`hash3`/`hash4`）は起動段階で落ちた。`Get-FileHash` の出力は 1 度も取れていない。
  **ホスト側の SHA1** は 7z で取り出して測った（下記）が、**ゲスト側の値と比べていない**。
- **BSOD は 0 件ではない。** 0xA は出なくなったが、別のコードが出る:
  `0x109 CRITICAL_STRUCTURE_CORRUPTION`（`verify`、DISM の後）、
  `0x133 DPC_WATCHDOG_VIOLATION`（`cab`、71 MB のコピー中）。
  どちらも**読みが成功した後**または**大きな転送の途中**で、発生は実行ごとに揺れる
  （同じスクリプトで reset 0 の回もある）。原因は未特定。
- 308 KB の .cab は**再現性をもって失敗**する（`crc2`）。トレース（`crc3`）では
  **ゲストが `buf=0x0 len=2048` の Normal TRB を 1 本だけ書いていた**（4 回中 1 回、
  リング上の同じ位置）。バッファ 0 は書き込み先が無いので Data Buffer Error が正しい。
  **ゲスト側が壊れた TRB を出している**のか、VMM が 16 バイトを読む途中で
  ゲストが書き換えた（torn read）のかは、この痕跡だけでは決められない。

ホスト側の SHA1（`7z x` で ISO から読み取り専用で取り出しただけ。ISO は変更していない）:

```
449ead344df171bc8e8788a0274a9461805078be  sources/winsetupmon.sys   (145,896 バイト)
d26b81bd04c9fe40d2e257d8d65945110f78bb3c  bootmgr.efi               (3,099,128 バイト)
```

### 4.3 Setup の画面

`v4f-bigread-fixed-1.png` は**言語選択の画面**（「インストールする言語 日本語 (日本)」「時刻と
通貨の形式 日本語 (日本)」「次へ(N)」）。前回の「メディア ドライバーがありません」のダイアログでは
ない。**ボタンは押していないので先へは進めていない。** 以降の実行では
`Shift+F10` のあとダイアログに戻る回と、言語選択のままの回が混ざった。

### 4.4 回帰

| 実行 | 結果 |
| --- | --- |
| edk2 だけ（ISO なし、1024 MiB、45 s） | `BdsDxe: No bootable option or device was found.` → `Press any key to enter the Boot Manager Menu.`（前回どおり） |
| Linux（`run.sh --cpus 2 --usb-cdrom <ISO>`） | `Run /bin/sh as init process` まで前回どおり。xHCI を `0000:00:03.0 [5848:0003]` と認識。initramfs に `ls`/`cat`/`mount` が無い制約も前回と同じ |

どちらも終了後 `pgrep -x vmm` は 0 件。どちらも Event Data TRB を使わず、
長さ 0 の Normal TRB も出さない（Linux の `xhci-hcd` は 0 長 TRB を通常使わない）。

## 5. 疑い 1〜4 の判定

| # | 疑い | 判定 | 根拠 |
| --- | --- | --- | --- |
| 1 | 複数 Normal TRB への書き分けがずれる／長さを超えて書く | **当たり（本命）** | `rawstatus=0x003e1000` を長さ 4,067,328 と読み、4 KiB のバッファに 65,536 バイト書いていた（`v4f-bigread-tr.log` 57500〜57501）。修正後は全 24,903 回の書き込みで `end - buf == len` |
| 2 | 2 つ目以降の TD の累計がずれる（`skipChainedTailLocked` の誤作動） | **否定** | 2 TD のテストで各 TD が自分の累計を報告する。Event Data は `ed=1` で `acc/len` が一致。`v4f-bulked.md` の修正は短くない TD では `descriptorShort` が立たず、分岐に入らない |
| 3 | 64 KiB 以上で `USBBOT` の残り計算が誤る | **否定** | CSW は全件 `residue=0 status=0`。`USBBOT` の `sent = min(payload.count, transferLength)` は 64 KiB でも正しい。データの破壊は xHCI の書き込み側で起きていた |
| 4 | 4 GiB 以上のアドレス解決の誤り | **否定** | テスト 3 で fixture 全体を `0x1_0000_0000` に置き、8 本の TRB が正しい位置に落ちることを確認。実トレースでも `buf=0x100000000` の書き込みが成功している（`v4f-bigread-fix2.log`） |

## 6. 次の一手

1. **残る 2 つの停止を分ける。** `0x109 CRITICAL_STRUCTURE_CORRUPTION`（読みの後）と
   `0x133 DPC_WATCHDOG_VIOLATION`（大きなコピーの途中）は、今回の修正とは別。
   `0x109` は「構造体が壊れた」なので、まだ**どこかに 1 バイト単位の破壊**が残っている公算が高い。
   次は (a) 書き込み先アドレスと長さの**全件**を取って、ゲストの TRB が指す範囲と
   1 バイトでも食い違う行を探す、(b) Event Data の EDTLA と実書き込み量の不一致を数える、の 2 点。
2. **308 KB の .cab の `buf=0x0` TRB。** リング上の同じ位置に 4 回中 1 回だけ出る。
   `XHCIRingWalker.peek` は 16 バイトを 1 バイトずつ読んでいるので、ゲストが同じ TRB を
   書き換えている最中なら torn read になる。読む前にパラメータとコントロールの
   サイクルビットを二度読みして一致を確認する（または 2 回読んで同じなら採用）のが安い。
   まず「ゲストが本当に 0 を書いたのか」を、同じ TRB を 2 回読んで比べることで切り分ける。
3. ハッシュ一致は WinPE の道具立てが足りない。`powershell.exe` のフルパス起動が
   起動段階の BSOD で潰れているので、**0x109 を消してから**やり直す。
4. `Setup` は言語選択の画面まで来ている（`v4f-bigread-fixed-1.png`）。ボタンは押していない。
   先へ進めるのは 1 と 2 の後。

## 7. 成果物

- コード: `Sources/VMMCore/XHCIRing.swift`（`transferLength` 17 ビット、`tdSize`、
  `eventResidual`）、`Sources/VMMCore/XHCIController.swift`（長さ 0 の Normal TRB、
  `slice.isEmpty` を buffer error から外す）
- テスト: `Tests/VMMCoreTests/XHCIRingTests.swift`（1 本）、
  `Tests/VMMCoreTests/XHCIControllerTests.swift`（`@Suite("xHCI Windows shaped bulk reads")` 6 本）
- この文書: `scratchpad/v4f-bigread-draft.md`
- ログ: `v4f-bigread-tr.log`（**決め手**、修正前のトレース）、`v4f-bigread-fix2.log`
  （修正後のトレース）、`v4f-bigread-fixed.log` / `-verify.log` / `-hash.log` / `-hash2.log` /
  `-hash4.log` / `-zero.log` / `-cab.log` / `-crc2.log` / `-crc3.log` / `-idle.log`、
  `v4f-bigread-edk2.log`、`v4f-bigread-linux.log`
- 画像: `v4f-bigread-tr-*.png`、`v4f-bigread-fixed-*.png`（言語選択）、
  `v4f-bigread-verify-*.png`（**DISM 成功**と 0x109）、`v4f-bigread-zero-*.png`
  （**両方のコピー成功**）、`v4f-bigread-hash4-*.png`（**CRC エラー**）、
  `v4f-bigread-cab-*.png`（0x133）、`v4f-bigread-crc2-*.png`、`v4f-bigread-idle-*.png`
- 実行スクリプト: `v4f-bigread-tr-run.sh`、`v4f-bigread-fixed-run.sh`、
  `v4f-bigread-fix2-run.sh`、`v4f-bigread-verify-run.sh`、`v4f-bigread-hash-run.sh`、
  `v4f-bigread-hash2-run.sh`、`v4f-bigread-hash3-run.sh`、`v4f-bigread-cab-run.sh`、
  `v4f-bigread-crc-run.sh`、`v4f-bigread-crc3-run.sh`、`v4f-bigread-idle-run.sh`、
  `v4f-bigread-regress.sh`
- ホスト側の取り出し: `scratchpad/v4f-bigread-host/`（`7z x` で ISO から読み取り専用で
  取り出した `winsetupmon.sys` と `bootmgr.efi` だけ）
- 一時トレース（`VMM_TRACE_BIGREAD`、`bigReadLog`、`BIGREAD` の出力）は**すべて外した**
  （`grep -rn "TEMPORARY\|bigReadLog\|BIGREAD" Sources/ Tests/` が 0 件）

## 完了報告

### 原因

xHCI の Normal TRB の転送長を **24 ビット**で読んでいた（正しくは 17 ビット、
ビット 21:17 は TD Size）。Windows の大きな READ の TRB は `status=0x003E1000`
（長さ 4096 + TD Size 31）で、これを **4,067,328 バイト**と解釈して
**4 KiB のゲストバッファに 65,536 バイト書き**、さらに成功した読みを
Short Packet として報告していた。

決め手のトレース行（`v4f-bigread-tr.log` 57500〜57502）:

```
BIGREAD trb normal dci=3 buf=0x105ec1000 len=4067328 ch=true ioc=false isp=false rawstatus=0x003e1000
BIGREAD write ok buf=0x105ec1000 count=65536 pend=0 got=65536/4067328
BIGREAD trb ed dci=3 value=0xffffe78f003e5c72 ioc=true acc=65536/4067328 short=true
```

2 つ目は、チェーン中の**長さ 0 の Normal TRB**（Windows の詰め物）を Data Buffer Error に
していたこと。143 KB のコピーで出ていた「データ エラー（CRC エラー）」の原因。

### 変えたファイル

| ファイル | 変更 |
| --- | --- |
| `Sources/VMMCore/XHCIRing.swift` | `transferLength` を 17 ビットに。`tdSize` と `eventResidual` を追加。`transferEvent(...)` は `eventResidual` を使う |
| `Sources/VMMCore/XHCIController.swift` | 一括 IN で長さ 0 の Normal TRB を正常扱い（書き込みも累計もなし）。`slice.isEmpty` を Data Buffer Error の条件から外す |
| `Tests/VMMCoreTests/XHCIRingTests.swift` | +16。`0x003E1000` が 4096 になること |
| `Tests/VMMCoreTests/XHCIControllerTests.swift` | +385。`@Suite("xHCI Windows shaped bulk reads")` に 6 本。`eventResidual` への置換 |

`USBBOT.swift` と制御 TD は変更していない。

### Red の出力（1〜3 行）

```
✘ Test "A Windows TD whose first TRB reports TD Size 31 moves only its own 4 KiB"
    Expectation failed: (events[0].completionCode → 13) == (XHCICompletionCode.success → 1)
✘ Test "A transfer TRB length is 17 bits and TD Size sits above it"
    Expectation failed: (trb.transferLength → 4067328) == 4096
```

### swift test の最終行

```
✔ Test run with 865 tests in 58 suites passed after 1.130 seconds.
```

### Windows での結果

- **143 KB と 3 MB のコピー: 成功。** サイズ一致（145,896 / 3,099,128）。
  長さ 0 の TRB を直す前は 143 KB で「データ エラー（CRC エラー）」だった（`hash4`）。
- **`dism /Get-WimInfo /WimFile:D:\sources\install.wim`: 成功。**
  index 1 `Windows 11 Home` 28,066,520,075 バイト、index 2 `Windows 11 Pro`
  28,869,355,775 バイト、「操作は正常に完了しました。」（`verify-5.png`、`zero-4.png`）。
  前回の `エラー: 13 データが無効です` は出ない。
- **ハッシュ一致は未取得。** WinPE に `certutil` / `fc` が無く、PowerShell は
  `WindowsPowerShell\v1.0` にしかないが、そこを叩いた実行は起動段階の BSOD で潰れた。
  ホスト側のみ `449ead34…`（145,896）と `d26b81bd…`（3,099,128）。
- **Setup の画面: 言語選択**（`v4f-bigread-fixed-1.png`、Kimi「インストールする言語
  日本語 (日本) / 時刻と通貨の形式 日本語 (日本) / 戻る(B) 次へ(N)」）。
  前回の「メディア ドライバーがありません」ではない。**ボタンは押していない。**
- **別の BSOD が残る。** `0x109 CRITICAL_STRUCTURE_CORRUPTION`（DISM の後）と
  `0x133 DPC_WATCHDOG_VIOLATION`（71 MB のコピー中）。実行ごとに揺れ、reset 0 の回もある。
  308 KB の .cab は再現性をもって失敗し、トレースにゲストが書いた `buf=0x0 len=2048` の
  Normal TRB が 1 本あった（4 回中 1 回）。**0xA は消えたが、破壊は 0 件ではない。**

### 回帰

- edk2（ISO なし、45 s）: `BdsDxe: No bootable option or device was found.` →
  `Press any key to enter the Boot Manager Menu.`（前回どおり）
- Linux（`run.sh --cpus 2 --usb-cdrom <ISO>`）: `Run /bin/sh as init process` まで前回どおり、
  xHCI を `0000:00:03.0 [5848:0003]` と認識
- どちらも `pgrep -x vmm` は 0 件

### git diff --stat

```
 .../tools/vmm/Sources/VMMCore/XHCIController.swift |  30 +-
 .../tools/vmm/Sources/VMMCore/XHCIRing.swift       |  29 +-
 .../Tests/VMMCoreTests/XHCIControllerTests.swift   | 385 +++++++++++++++++++--
 .../Tests/VMMCoreTests/XHCIRingTests.swift         |  16 +
 4 files changed, 428 insertions(+), 32 deletions(-)
```

`git status --short` は上記 4 ファイルと既存の `?? ../../external` のみ。
一時トレースの残骸は 0 件（`grep -rn "TEMPORARY\|bigReadLog\|BIGREAD" Sources/ Tests/`）。
ISO は読み取り専用で開いただけで、コピー・移動・変更はしていない。インストールは開始していない。

### pgrep -x vmm

**0 件。**

## 追記（レビュー後）

- Kimi のレビューは COMMIT（指摘なし）。言語選択の画面（`Windows 11 セットアップ / 言語設定を選択 / 日本語（日本）`）も Kimi が写真から確認した。
