# USBSTOR がコード 10（`CM_PROB_FAILED_START`）で止まる直前、USB 上で何が起きているか

作業ディレクトリ: `vmm_research/tools/vmm`（main、HEAD `9aee4fb`）
観測日: 2026-11-18 / **コードは変更していない**（一時トレースは観測後に全部外した）
前回ノート: `v4f-xhciwin.md`（xHCI の PP と Event Data TRB を直した回）

## 1. 目的

前回、Windows 11 ARM64 の Setup は usbxhci とルートハブを開始し、USB マスストレージを
列挙するところまで進んだ。しかし `usbstor.inf` がコード 10（`CM_PROB_FAILED_START`、
状態 `0xC0000001`）で起動に失敗し、Setup は「メディア ドライバーがありません」で止まる。

今回は**その直前の USB 上のやり取りを記録し**、依頼側の疑い 1〜4、および追加の疑い 5
（Status 段の Event Data の Short Packet）を、ログの事実だけで判定する。コードの修正は
しない（判定と修正案まで）。

## 2. 環境

- VMM: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <sparse 64 GiB> --usb-cdrom <ISO> --usb-input`
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （**読み取り専用**で開いた。ログに `4246045 sectors of 2048 bytes, read-only`。
  コピー・移動・変更はしていない）
- ゲスト: Windows 11 Client ARM64 26100.9457 の Setup（WinPE）
- 一時トレース: `VMM_TRACE_USBSTOR`（環境変数がある時だけ `stderr` に 1 行ずつ出す）。
  観測後に**手で全部外し**、`git diff` は空に戻した（§8）。

## 3. 手順

- 起動スクリプトは `x-usbstor-run.sh` / `x-usbstor2-run.sh` / `x-usbstor3-run.sh`。
  起動直後 0.5 秒ごとに `\r` を 60 秒送って cdboot の窓を捕まえ、10 秒ごとに
  `SIGUSR1` で ramfb を落とす。Setup のダイアログ後に Shift+F10 を 4 回送り、
  `pnputil /enum-devices /connected /problem` を実行して画面を保存した。
- **インストールは一切始めていない**（「次へ」「今すぐインストール」は押していない）。
- 停止は自分が起こした PID への `SIGTERM`（3 秒後に `SIGKILL`）。
  `pkill -f` / `pgrep -f` は使っていない。終了後 `pgrep -x vmm` は 0 件。
- 同じ条件で 3 回走らせた（`x-usbstor.log` / `x-usbstor2.log` / `x-usbstor3.log`）。
  **3 本とも同じ形で Windows がコード 10 に至った**（§4.3 の表）。本ノートの行番号は 1 本目。
  `code=13` は 67 / 67 / 68 件、`resetDevice` は 12 / 12 / 12 回、`disableSlot` は 2 / 2 / 2 回、
  `0x03EE` の STALL は 1 / 1 / 1 回。**構造は同じで、回数だけが ±1 揺れる。**
- ただし **warm reset（BSOD 後の再起動）が起きたのは 1 本目だけ**。
  2・3 本目は reset せず、HID の interrupt IN を出し続けたまま実行時間の終わりまで行った
  （`SYSTEM_RESET` / `warm reset` の件数は 1 / 0 / 0）。§4.2 の区間 B は 1 本目だけの話。

### 3.1 ログの読み方

```
[t=<起動からの秒>] [cmd|cce|setup|ep|port|scsi|csw|te|pse] ...
```

| タグ | 意味 |
| --- | --- |
| `[cmd]` / `[cce]` | ゲストが発行した xHCI コマンドと、その Command Completion Event |
| `[setup]` | EP0 の Setup Stage（`rt` `req` `val` `idx` `len`） |
| `[ep]` | Configure/Evaluate Context、Reset/Stop Endpoint、Set TR Dequeue、EP0 unhalt |
| `[port]` | PORTSC への書き込みで PED が落ちた記録 |
| `[scsi]` / `[csw]` | CBW から解いた SCSI コマンドと、返した CSW |
| `[te]` | Transfer Event。`ed=1` は **Event Data TRB 由来**（`len/res` 欄は **EDTLA**）、無印は通常 TRB 由来（**residual**） |

`[te]` の完了コードは `1`=Success / `2`=Data Buffer Error / `13`=Short Packet / `17`=Stall Error。

## 4. 結果

### 4.1 ゲストの状態（既知の事実の再確認）

`pnputil`（`x-usbstor3-3.png` / `x-usbstor3-4.png`、Kimi の読み取り）:

| インスタンス ID | クラス | 状態 | ドライバー |
| --- | --- | --- | --- |
| `PCI\VEN_5848&DEV_0003…` | USB | **開始** | `usbxhci.inf` |
| `USB\ROOT_HUB30\4&7ff24078&0` | USB | **開始** | `usbhub3.inf` |
| `USB\VID_5848&PID_0004\5&117df44&0&3` | USB | **問題（コード 10 `0x0A`、`CM_PROB_FAILED_START`、`0xC0000001`）** | `usbstor.inf` |

コントローラーとルートハブは正常。**USB マスストレージのドライバーだけが起動できない。**

### 4.2 ログの区間分け — ここが今回いちばん誤りやすい

1 本目のログは `enableSlot` の位置で 10 個の区間に割れる。内訳は
**UEFI の初回列挙が 3（HID 2 + CD-ROM 1）**、**Windows が 4**（HID 2 + CD-ROM 1 + 再列挙 1）、
**warm reset 後の UEFI が 3**（HID 2 + CD-ROM 1）。**Windows の区間（A）と
reset 後の UEFI の区間（B）はまったく別のゲスト**なので、混ぜて読むと誤る。

| 区間 | 時刻 | 正体 | 特徴 |
| --- | --- | --- | --- |
| (1)–(3) | 1186765.4–1186776.8 | UEFI (edk2) | SCSI 11451 件、`ed=1` **0 件**、`code=13` **0 件** |
| **A** | 1186776.8–1186781.1 | **Windows（usbxhci）** | SCSI 12 件（全部 INQUIRY）、`ed=1` 199 件、`code=13` **67 件**、Reset Device 12 回 → disableSlot 2 回 |
| **B** | 1186794.3–1186794.96 | **UEFI（warm reset 後）** | SCSI 258 件、`ed=1` **0 件**、`code=13` **0 件**（まず HID 2 台、次に CD-ROM）。**1 本目のログだけ** |

区間 B は Windows ではない。根拠:

- 1186783.36 に `[v2] vCPU 2: PSCI SYSTEM_RESET` → `[v4e] warm reset #1` → UEFI が最初から再走。
  **この reset は区間 A の失敗（`disableSlot` で PED が落ちた）より後**に起きている。
- 区間 B の `[cmd]` の TRB アドレスが `0x13e95d…`（初回 UEFI の `0x13e94e…` と同じ領域）で、
  区間 A の `0x109dfd…` とは別。
- 区間 B の READ(10) の LBA が初回 UEFI と一致（19 種類すべて初回 UEFI の 10513 種類に含まれる）。
- 区間 B は `GET_DESCRIPTOR 0x03EE`（MS OS 記述子。Windows 固有）を**一度も出さない**。
  区間 A は 1 回出す（`57285`）。

つまり「1186794.958 で USB が止まった」のは、**Windows がコード 10 で諦めた（区間 A の終端）
→ HID の interrupt IN だけが 1186783.36 まで続く → ゲストが BSOD を出して PSCI SYSTEM_RESET
（`x-usbstor-3.png` の `0x7E`。この画像は reset 直前に撮れている）→ UEFI が再走して
メディアを読み直す（区間 B、1186794.3〜）→ 以降 USB の会話が無い**、という順序。
区間 B が UEFI であることを見落として A と B を続けて読むと、
「USB が突然止まった」ように見えて原因を誤る。

### 4.3 疑い 1〜4 の判定

集計は 3 本のログすべてで同じ（`code=13` だけ 67 / 67 / 68 件と ±1 揺れる）。
**疑い 1〜3 は否定、4 は「測れる範囲では否定」。**

| # | 疑い | 判定 | 根拠（実測） |
| --- | --- | --- | --- |
| 1 | Reset Endpoint / Set TR Dequeue / CLEAR_FEATURE(ENDPOINT_HALT) の実装漏れで EP が復帰しない | **否定** | `resetEndpoint` 0 件、`stopEndpoint` 0 件、`setTRDequeue` 0 件、`rt=02`（CLEAR_FEATURE）0 件。EP の `Halted` も 0 件。EP0 が halt したのは `0x03EE` を意図的に STALL した 1 回だけ |
| 2 | Evaluate Context がデータ EP のコンテキストを壊す | **否定** | `evaluateContext` は 3 本合計 38 件（16 / 11 / 11）すべて `addFlags=2 set=[1]`（EP0）または `addFlags=1 set=[0]`（slot）。**DCI 2 以上（データ EP）を触った例は 0**。データ EP は必ず Configure Endpoint が `kind=bulkOut/bulkIn mps=512` で作る |
| 3 | 未対応のコマンド種別があり、完了コードが異常 | **否定** | `unsupported(...)` 0 件、`[cce]` の `code!=1` 0 件。使われたのは enableSlot / addressDevice / configureEndpoint / evaluateContext / resetDevice / disableSlot のみ |
| 4 | CSW の status/residue が不正（CHECK CONDITION 等） | **否定（測れる範囲）** | 全ログで `[csw]` の `status!=0` 0 件、`residue!=0` 0 件。`[media]` の CHECK CONDITION も 0 件。区間 A で Windows が発行した SCSI は **INQUIRY（op=12）だけ 12 件**で、READ CAPACITY も TEST UNIT READY も REPORT LUNS も出していない（そこまで到達していない） |

補足（疑い 4 に関係する事実）: 区間 B（UEFI）は同じ CD-ROM から **READ(10) 85 件を
1 件もエラーなく**読めている（`residue=0 status=0`、LBA は ISO の範囲内）。
**メディアと BOT の実装自体は正常**で、差は Windows 固有の TD の組み方にある。

### 4.4 疑い 5（Status 段の Event Data の Short Packet）— 確認。ただし機構は想定と逆

疑い 5 は**当たり**。ただし「Short Packet を付けたのが誤り」ではなく、
**直後の Event Data が Short Packet を打ち消してしまう**のが実体だった。

区間 A の INQUIRY 1 往復（`x-usbstor.log` の 57359〜57364）:

```
57359  [scsi] op=12 cdb=00 00 00 24 00           len=36 in=1 tag=b88f1790
57360  [te] slot=3 dci=2 code=1 len/res=31 …ed=1        ← CBW 31 バイト OK
57361  [te] slot=3 dci=3 code=1 len/res=36 …ed=1        ← INQUIRY データ 36 バイト OK
57362  [csw] sent tag=b88f1790 residue=0 status=0       ← CSW 自体は正常
57363  [te] slot=3 dci=3 code=13 len/res=499            ← CSW 読み: Short Packet / 残り 499
57364  [te] slot=3 dci=3 code=1 len/res=0 …ed=1         ← 直後の Event Data が Success / EDTLA 0
```

読み方:

- CSW は 13 バイト。バッファは 512 バイト。`13 < 512` なので **57363 の
  `code=13 residual=499` は仕様どおりで正しい**（xHCI 1.2 §4.10.1.1）。
- ところが **57364 の Event Data が `Success` / `EDTLA 0`** を返す。同じ TD の
  最終報告が「13 バイト動いた（Short Packet）」と「0 バイト動いた（Success）」で**矛盾**する。
  EDTLA は TD の移動量なので、正しくは 13（かつ Short Packet）でなければならない。
- この 2 行組は**区間 A で 11 回**現れる（2 本目も 11 回、3 本目は 12 回。
  3 本目の方が `code=13` が 1 件多いのはこの組が 1 つ多いため）。
  区間 A の INQUIRY は 12 件で、11 件がこの組を出して CSW まで返す。
  残り 1 件（`57464`〜`57465`）はデータ段そのものが `code=2`（Data Buffer Error / EDTLA 0）で、
  **CSW を返す前に打ち切られている**（区間 A で `[csw]` が 12 件中 11 件しかない理由）。
  この 1 件は上記の不具合とは別で、原因はこのログからは特定できていない。

原因（コードを読んで確認。`XHCIController.swift`）:

1. CSW 読みの TD は `Normal(512, chain) + Event Data(IOC)`。デバイスが 13 バイト返すと
   `count < length` なので `descriptorShort = true` になり、`reportDescriptorTRBLocked` が
   **57363（Short Packet / 499）を出す**（`processEndpointLocked`、`shortHere` の分岐）。
2. 続いて `finishDescriptorLocked` を呼ぶ。ここは `reportedInDescriptor` が立っているので
   早期 return するが、**その return の前に `resetDescriptor()` で累計を 0 に戻す**。
3. その次に控えている Event Data TRB を歩くと、累計が 0 なので
   `reportEventDataLocked` が **EDTLA 0 / Success** を出す（**57364**）。

つまり「TD の終端（Event Data）を報告する前に、TD の累計を消してしまっている」。
これが Windows だけに現れる理由も説明できる:

- UEFI (edk2) は Event Data TRB を**使わない**（区間 (1)–(3) と B で `ed=1` が 0 件）。
  だからこの経路を一度も踏まず、11451 + 258 件の SCSI を全部成功させている。
- Windows は制御 TD でも一括 TD でも Event Data TRB を使う。
  そして CSW 読みだけが「512 バイト要求・13 バイト実測」という**短い一括転送**になる。

結果として Windows は **INQUIRY 1 往復すら完了と認められず**、
`Configure Endpoint(drop=[2,3])` → `Reset Device` を **6 回**繰り返して `disableSlot` し
（`57366`/`57369` 〜 `57517`、`p3 PED` が落ちる）、**もう一度列挙し直して**
同じ 6 回を繰り返し（`57581` 〜 `57732`）、最後に `p3 PED` を落とす（`57734`）。
合計 `Reset Device` 12 回、`disableSlot` 2 回。これがコード 10 に対応する。

### 4.5 疑い 5 の周辺で「問題ない」と確認したこと

誤判定を避けるため、以下は**異常ではない**と確認した。

- 制御 TD の Event Data が `code=13` になること自体（`57214` の `len=64 → EDTLA 18` など）。
  Windows は 64 / 255 バイトを要求し、デバイスは 18 / 34 / 46 バイトしか返さない。
  **要求より短いのは正常な USB の挙動**で、Short Packet は正しい。
  UEFI は最初から実長（8 / 18 / 32 / 42 のいずれか）で要求するので `code=13` にならない。
- `GET_DESCRIPTOR 0x03EE`（MS OS 記述子）を STALL したこと（`57285`〜`57288`）。
  非対応デバイスとして正当。Windows はそのまま列挙を続けている（1 回だけで、再試行しない）。
- CSW の `status` と `residue`。全件 `status=0 residue=0`（§4.3 の疑い 4）。

## 5. 結論

- **疑い 1・2・3 は否定。** Reset Endpoint / Set TR Dequeue / CLEAR_FEATURE は一度も
  要求されておらず、Evaluate Context は EP0 と slot しか触らず、未対応コマンドも
  異常な完了コードもない。xHCI のコマンド層はこの失敗の原因ではない。
- **疑い 4 は測れる範囲で否定。** CSW は全件正常で、Windows は INQUIRY から先へ
  進んでいない。SCSI/BOT の応答内容を疑う根拠はログに無い。
- **疑い 5 は確認（有力）。** ただし機構は「Short Packet を付けたのが誤り」ではなく、
  **CSW 読みの TD で、末尾の Event Data TRB が `Success` / `EDTLA 0` を返して
  直前の `Short Packet` / `residual 499` と矛盾する**こと。区間 A の 11 回すべてで
  再現し、Event Data TRB を使わない UEFI では 1 度も起きない。
- この矛盾が「TD が完了していない」と解釈され、Windows が Reset Device を 12 回
  繰り返した末に `disableSlot` → コード 10、という筋が最も整合する。
  （この最後の因果 1 段は**推断**。VMM 側からは「Windows が諦めた」までしか見えない。）

## 6. 修正案

`Sources/VMMCore/XHCIController.swift`。**residual 499 の側は正しいので触らない。**

1. **TD の累計を Event Data より後に消す（本命）。** `finishDescriptorLocked` の
   `if endpoint.reportedInDescriptor { endpoint.resetDescriptor(); … return }` が
   **Event Data TRB を歩く前に**累計を 0 にしているのが原因。直後に Event Data TRB が
   控えている場合は `resetDescriptor()` を遅らせ、その TRB を報告し終えてから消す
   （`descriptorShort` の時だけ遅らせるのが最小）。
2. 累計を残せば `reportEventDataLocked` の既存の判定がそのまま正しく働き、
   `EDTLA = 13`（`descriptorTransferred`）かつ `code = Short Packet`
   （`descriptorTransferred < descriptorLength`）を返す。制御 TD の
   `cumulative: true` と同じ結果になるので、特別扱いを足す必要はない。
3. **テストを足す**（現状この形が無い）:
   `Normal(512, chain, ISP) + Event Data(IOC)` に 13 バイト返す一括 IN で、
   イベントが **EDTLA 13 / Short Packet** になり、`Success` / `EDTLA 0` が
   **出ない**ことを確認する。既存の
   `A short packet ends a chained bulk read at the short TRB and skips the rest` は
   Event Data TRB を伴わないので、この不具合を検出できない。

## 7. 次の一手

1. 上記 1 か 2 を実装し、3 のテストを Red → Green にする。
2. 同じ `x-usbstor-run.sh` で再実行し、区間 A の `code=13` の次が
   `ed=1 … code=13 len/res=13` になること、`resetDevice` が 0 回になることを確認する。
3. そこが通れば Windows は INQUIRY の次（TEST UNIT READY / READ CAPACITY / READ(10)）へ
   進むはず。進んだら、次は「Setup がメディア ドライバーのダイアログを越えるか」を見る。

## 8. 成果物

- トレース抜粋: `scratchpad/x-usbstor-trace.txt`（区間 A の全 `code=13` と、
  末尾 170 行。**区間 B が UEFI である旨を冒頭に明記**）
- ログ: `x-usbstor.log`（本ノートの行番号の出所）、`x-usbstor2.log`、`x-usbstor3.log`
- 画像: `x-usbstor-2.png`（TianoCore）、`x-usbstor-3.png`（BSOD 0x7E）、
  `x-usbstor-4.png`（Start boot option）、`x-usbstor2-3.png`（メディア ドライバーのダイアログ）、
  `x-usbstor3-3.png` / `x-usbstor3-4.png`（pnputil と USBSTOR のコード 10）
- 実行スクリプト: `x-usbstor-run.sh`、`x-usbstor2-run.sh`、`x-usbstor3-run.sh`
- 一時トレース（`USBStorTrace` と各 `log` 呼び出し）は**すべて手で外した**。
  `git diff` は空、`git status --short` は既存の `?? vmm_research/external` のみ。

## 完了報告

### 疑いの判定

| # | 疑い | 判定 |
| --- | --- | --- |
| 1 | Reset Endpoint / Set TR Dequeue / CLEAR_FEATURE(ENDPOINT_HALT) の不備 | **否定**（要求 0 件、EP halt は EP0 の意図的 STALL 1 回のみ） |
| 2 | Evaluate Context がデータ EP を壊す | **否定**（38 件すべて slot/EP0。データ EP は Configure Endpoint が正しく作る） |
| 3 | 未対応コマンド種別・異常な完了コード | **否定**（unsupported 0 件、`[cce]` は全件 code=1） |
| 4 | CSW の status/residue 不正（CHECK CONDITION） | **否定**（全件 status=0 residue=0。Windows は INQUIRY 止まり） |
| 5 | Status 段 Event Data の Short Packet | **確認（有力）** — ただし「Short Packet が誤り」ではなく、直後の Event Data が `Success`/`EDTLA 0` で打ち消している |

### 決定的なトレース（`x-usbstor.log`、10 行）

```
57213  [setup] slot=1 rt=80 req=06 val=0100 idx=0000 len=64          ← 制御 TD: 64 要求
57214  [te] slot=1 dci=1 code=13 len/res=18 …ed=1                    ← 18 しか返らず Short Packet（正常）
57285  [setup] slot=3 rt=80 req=06 val=03ee idx=0000 len=18          ← Windows 固有の MS OS 記述子
57361  [te] slot=3 dci=3 code=1 len/res=36 …ed=1                     ← INQUIRY データ 36 バイト OK
57362  [csw] sent tag=b88f1790 residue=0 status=0                    ← CSW 自体は正常
57363  [te] slot=3 dci=3 code=13 len/res=499                         ← CSW 読み: Short Packet/499（正しい）
57364  [te] slot=3 dci=3 code=1 len/res=0 ed=1                       ← ★矛盾: Success/EDTLA 0
57366  [ep] configureEndpoint slot=3 add=[] drop=[2, 3] entries=1     ← この形の再試行が計 12 回
57369  [cmd] type=17 name=resetDevice slot=3 ep=0                     ← Reset Device の 1 回目
57734  [port] p3 PED disabled by guest (device left attached)         ← 諦めてスロットを落とす
```

### 修正案

1. `finishDescriptorLocked` が Event Data TRB を歩く前に `resetDescriptor()` で TD の
   累計を消している。短パケット（`descriptorShort`）の時は `resetDescriptor()` を
   直後の Event Data TRB を報告した**後**に遅らせる。
2. 累計を残せば既存の `reportEventDataLocked` がそのまま `EDTLA=13` / `Short Packet` を
   返す（制御 TD の `cumulative: true` と同じ結果）。**残り 499 の側は正しいので変えない。**
3. テスト追加: `Normal(512,chain,ISP) + Event Data(IOC)` に 13 バイト返す一括 IN で
   `EDTLA 13 / Short Packet` が出て `Success/EDTLA 0` が出ないこと。

### 確認事項

- `git diff` は**空**（`git status --short` は既存の `?? vmm_research/external` のみ）。
  `TEMPORARY` / `USBStorTrace` の残骸は 0 件。
- `pgrep -x vmm` は **0 件**。
- ISO は読み取り専用で開いただけで、コピー・移動・変更はしていない。インストールは開始していない。
