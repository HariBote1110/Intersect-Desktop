# D: が CDFS として mount され、UDF の本来のツリーが読めない — 原因は READ TOC 形式 1 の未対応

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、main と同じ内容）
観測日: 2026-11-19 / **コードは変更していない**（実験用の一時変更は最後に全部戻した。§7）
前回ノート: `v4f-bulked.md`（USBSTOR が開始して D: が付くまで）、`v4f-usbstor.md`（一時トレースの入れ方）、
`v4f-pmu.md`（ISO の起動引数と Enter の送り方）

## 1. 目的

Windows 11 の Setup（WinPE）で `D:` は CD-ROM として見え、ボリュームラベル
`CCOOMA_A64FRE_JA-JP_DV9` とシリアル `B56B-877C` は読めるのに、`dir D:\sources` が
「ファイルが見つかりません」になる。同じ ISO から edk2 は起動できている。

依頼の疑い 1〜4（UDF ドライバーが送る SCSI 命令の未対応 / 大きな LBA・転送長 /
READ CAPACITY の最終 LBA / ISO9660 として mount される）を、SCSI の全コマンドの
一時トレース、ゲストの画面（Kimi の読み取り）、ISO の構造（ホストで読み取り専用）で判定する。
**コードの修正はしない**（判定と修正案まで）。

## 2. 環境

- VMM: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <64 GiB> --usb-cdrom <ISO> --usb-input --screenshot <png>`
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （**読み取り専用でしか開いていない**。ログに `4246045 sectors of 2048 bytes, read-only`。
  コピー・移動・変更はしていない。ホスト側の調査は `dd if=<ISO> bs=2048 skip=N count=M` と
  `xxd` だけで、`of=` に ISO を指定していない）
- ゲスト: Windows 11 Client ARM64 26100.9457 の Setup（WinPE）
- 一時トレース: `VMM_TRACE_UDF`（環境変数がある時だけ `stderr` に 1 行ずつ）。
  `SCSICDROM.execute` に全 CDB、`USBBOT` に CBW の転送長・CSW の residue/status、
  READ 系は LBA とブロック数、READ CAPACITY は最終 LBA を出した。観測後に**全部外した**（§7）。
- 標準入力は FIFO。起動直後 0.5 秒ごとに `\r` を 60 秒。45〜50 s に Shift+F10 を 4 回（3 秒間隔）。
- 停止は自分が起こした PID への `SIGTERM`（3 秒後に `SIGKILL`）。
  `pkill -f` / `pgrep -f` は不使用。各実行のあと `pgrep -x vmm` は 0 件。

### 2.1 実行（5 本）

| 実行 | 内容 | 結果 |
| --- | --- | --- |
| `x-udf` | 本命。`vol` / `dir D:\` / `dir D:\sources` / `fsutil fsinfo volumeinfo` / `sectorinfo` | **成功**（画面 4〜7 が読めた） |
| `x-udf2` | 同じ手順の再現 | 画面が黒く、Kimi はプロンプトしか読めず（キーが届いていない） |
| `x-udf3` / `x-udf4` / `x-udf5` | `udfs.sys` の有無を訊く試み | ゲストが 22〜24 s に `PSCI SYSTEM_RESET`（`v4f-bulked.md` §4.5 と同じ揺れ）。**読めず** |
| `x-udf6` | **READ TOC 形式 1 だけを仮実装**して再実行 | **成功**。`UDF` と表示され `dir D:\sources` が通った |

`x-udf` と `x-udf6` の 2 本が判定の根拠。ログは `x-udf.log` / `x-udf6.log`。

## 3. 手順

1. `SCSICDROM.swift` と `USBBOT.swift` に `// TEMPORARY` のトレースを入れ、`swift build`。
2. ISO を所定の引数で起動し、45 s 後に Shift+F10 を 4 回送って cmd を開き、
   `vol D:` / `dir D:\` / `dir D:\sources` / `fsutil fsinfo volumeinfo D:` /
   `fsutil fsinfo sectorinfo D:` を順に打ち、それぞれ `SIGUSR1` で画面を保存。
3. 画面は `~/.opencode/bin/opencode run --archived -m logfare/kimi-k2.7-code` に
   「写っている文字をそのまま」と指示して読ませ、**その答えだけ**を根拠にした。
4. ISO の構造をホストで確認（§4.1）。
5. トレースから、Windows が送った全 SCSI 命令・CHECK CONDITION・返した長さ・読んだ LBA を集計（§4.2）。
6. 仮説（プロファイルではなく READ TOC 形式 1）を確かめるため、**形式 1 だけを返す**一時実装で再実行（§4.4）。

## 4. 結果

### 4.1 ISO の構造（ホスト、読み取り専用）

| LBA | 中身 |
| --- | --- |
| 16 | PVD（`CD001`）。ボリューム空間 4 246 045 セクター、ルートは LBA 26・112 バイト |
| 17 | El Torito のブートレコード（`EL TORITO SPECIFICATION`） |
| 18 | ターミネータ |
| 19 | `BEA01`（UDF の Volume Recognition Sequence 開始） |
| 20 | `NSR02`（UDF 1.02 の NSR） |
| 21 | `TEA01`（VRS 終端） |
| 26 | ISO9660 のルートディレクトリ。中身は **`README.TXT` 1 個だけ**（135 バイト） |
| 256 | UDF の Anchor Volume Descriptor Pointer（タグ 2、main VDS は LBA 257・32 KiB） |
| 257〜262 | UDF の VDS（PVD 1 / LVD 6 / PD 5 = 開始 LBA 304・4 245 741 ブロック / IUVD 7 / USD 4 / TD 8） |
| 304〜 | UDF パーティション。ルート FE は 306、ルートディレクトリのデータは 307 |
| 4 246 044（最終） | UDF の Anchor（タグ 2、`tagLocation` 4 246 044） |

307 のルートディレクトリを解くと `boot` / `efi` / `sources` / `support` / `bootmgfw.efi` /
`bootmgr.efi` / `setup.exe` が出る。`sources` の FE は LBN 8 で、中に `boot.wim`（ICB 1118）と
`install.wim`（ICB 1163、7.7 GB）がある。

**つまりこの ISO の実体は UDF で、ISO9660 側は `README.TXT` だけの「橋渡し」**である。
ISO9660 として mount すると、見えるのは `README.TXT` 1 個になる。README の本文も
「This disc contains a "UDF" file system and requires an operating system that supports
the ISO-13346 "UDF" file system specification.」と書いてある。

### 4.2 ゲストの画面（Kimi の読み取りのみ）

`x-udf`（一時変更なし、素の状態）:

| 画像 | 要点 |
| --- | --- |
| `x-udf-1.png` | ドライバー選択ダイアログ（「必要なデバイス ドライバーがありません…」） |
| `x-udf-2.png` | Shift+F10 で `管理者: X:\windows\system32\cmd.exe`、`X:\sources>` |
| `x-udf-3.png` | `vol D:` → 「ドライブ D のボリューム ラベルは CCCOMA_A64FRE_JA-JP_DV9 です / ボリューム シリアル番号は B56B-877C です」 |
| `x-udf-4.png` | `dir D:\` → `2026/09/14  09:00  135 README.TXT` / `1 個のファイル 135 バイト` / `0 個のディレクトリ` |
| `x-udf-5.png` | 同じく `dir D:\` が `README.TXT` だけ、`dir D:\sources` → **「ファイルが見つかりません」** |
| `x-udf-6.png` | `fsutil fsinfo volumeinfo D:` → **`ファイル システム名 : CDFS`**、`読み取り専用です`、`大文字と小文字を区別したファイル名をサポート` |
| `x-udf-7.png` | `fsutil fsinfo sectorinfo D:` → `LogicalBytesPerSector : 2048` / `PhysicalBytesPerSectorForAtomicity : 2048` / `トリムをサポートしない` |

**決定的**: ファイルシステム名が **CDFS**。`D:\` の中身は ISO9660 の
`README.TXT` 1 個だけで、`sources` が無い。`udfs` は使われていない。

`x-udf6`（READ TOC 形式 1 を返す一時実装）:

| 画像 | 要点 |
| --- | --- |
| `x-udf6-3.png` | `fsutil fsinfo volumeinfo D:` → **`ファイル システム名 : UDF`**、`ファイル名の大文字小文字を保持`、`Unicode 使用をサポート`、`ハード リンクをサポート` |
| `x-udf6-4.png` | `dir D:\sources` → **186 個のファイル 8,526,205,122 バイト / 19 個のディレクトリ**（`winsetup.dll` `install.wim` 等が見える） |

同じ VMM・同じ ISO で、**返す SCSI の応答だけを変えると UDF に mount され、`dir D:\sources` が通る。**

### 4.3 トレース: Windows が送った SCSI（`x-udf.log`、素の状態）

Windows の区間（最後の `INQUIRY 12 01 80 00 ff 00`（VPD 0x80）以降）の集計:

| opcode | 件数 | 備考 |
| --- | --- | --- |
| `0x4A` GET EVENT STATUS NOTIFICATION | 95 | `4a 01 00 00 10 00 …` のメディアクラス |
| `0x00` TEST UNIT READY | 62 | 全件 GOOD |
| `0x25` READ CAPACITY(10) | 14 | `lastLBA=4246044`、ブロック長 2048 |
| `0x28` READ(10) | 9 | **LBA 0, 16, 17, 18, 23, 26 だけ。1 ブロックずつ** |
| `0x43` READ TOC | 6 | **形式 1（`43 00 01 …`）が 2 件とも `05/24/00`（INVALID FIELD IN CDB）**。形式 0 は全部 GOOD |
| `0x46` GET CONFIGURATION | 5 | |
| `0x03` REQUEST SENSE | 5 | |
| `0xAC` GET PERFORMANCE | 2 | **両方 `05/20/00`（INVALID COMMAND OPERATION CODE）** |
| `0x5A` MODE SENSE(10) ページ 2A | 2 | |
| `0x51` READ DISC INFORMATION | 2 | 34 バイト |
| `0x12` INQUIRY | 2 | |

**疑いごとの判定に効く事実:**

- **CHECK CONDITION は 5 件だけ**。内訳は `READ TOC 形式 1`（`05/24/00`）2 件と
  `GET PERFORMANCE 0xAC`（`05/20/00`）2 件、その REQUEST SENSE 1 件。
  `READ(10)` / `READ CAPACITY` / `MODE SENSE` / `GET CONFIGURATION` / `READ DISC INFORMATION`
  は**全部 GOOD**。
- **READ(10) は 9 件、LBA は 0〜26 の範囲だけ**。32 ブロック（64 KiB）の一括読みは
  **1 件も無い**（素の状態）。Windows は UDF の VRS（19〜21）も Anchor（256）も
  **一度も読んでいない**。読んだのは ISO9660 の PVD（16）とルート（26）、
  ブートレコード（17）、ターミネータ（18）、`README.TXT`（23）だけ。
- **転送長は最大 2048 バイト**。16 MiB 超も 2 GiB 超の LBA も転送長 0 も無い。
- **落ちた 2 件はどちらも `READ TOC` の形式 1**（CDB の byte 2 が形式、byte 6 が開始トラック）。
  素の状態の `READ TOC` を CDB ごとに並べるとこうなる:

  ```
  43 00 00 00 00 00 00 05 54 00  形式 0・トラック 0・alloc 1364 -> data 20（トラック 1 + リードアウト）
  43 00 01 00 00 00 00 00 0c 00  形式 1・alloc 12             -> 05/24/00  ← 落ちた
  43 00 01 00 00 00 00 03 24 00  形式 1・alloc 804            -> 05/24/00  ← 落ちた
  43 02 00 00 00 00 00 03 24 00  形式 0・MSF・alloc 804        -> data 20
  ```

  `cdb[2]` が `0x01` = 形式 1（マルチセッション情報）。形式 0 の要求は全部通っている。
  `x-udf6` では同じ 2 件に応答している（実験用の実装はヘッダ 4 + 記述子 10 の 14 バイトを
  返した。MMC-6 の正しい形はヘッダ 4 + 記述子 8 = 12 バイト。§6 の修正案は 12 バイトで書いた）。

### 4.4 決め手: READ TOC 形式 1 に答えているかどうか

`x-udf`（形式 1 に `05/24/00`）と `x-udf6`（形式 1 に応答する）の比較:

| 項目 | `x-udf`（CDFS になった） | `x-udf6`（UDF になった） |
| --- | --- | --- |
| `fsutil fsinfo volumeinfo D:` | **CDFS** | **UDF** |
| `dir D:\sources` | ファイルが見つかりません | **186 ファイル / 19 ディレクトリ** |
| READ(10) の件数 | 9 | **162** |
| 読んだ LBA | 0〜26 のみ | 16〜348（**19, 20, 21, 256, 257〜262, 273, 274, 304〜307, 312〜348**） |
| UDF の Anchor（256） | **読まない** | **読む** |
| 32 ブロック一括読み | 0 件 | **あり**（`x-udf6` のログに 32 ブロックの READ が多数） |
| ファイル ID | CDFS の「大文字小文字を区別」 | UDF の「大文字小文字を保持 / Unicode / ハード リンク」 |

`x-udf6` で読んだ LBA 19・20・21 は UDF の VRS（`BEA01` / `NSR02` / `TEA01`）、
256 は Anchor、257〜262 は VDS、304〜 はパーティション、306〜307 はルート FE とディレクトリデータ。
**UDF ドライバー（udfs）は VRS と Anchor を読んでから mount する。素の状態では
それらの LBA を一度も読んでいない**＝UDF ドライバーが走っていない。

## 5. 結論

**疑い 4（ISO9660 として mount され、ファイル名の扱いが合っていない）が確認。**
そして**引き金は疑い 1 の一部（READ TOC 形式 1 の未対応）**である。

| # | 疑い | 判定 | 根拠 |
| --- | --- | --- | --- |
| 1 | Windows の UDF ドライバーが送る SCSI 命令に未対応、または応答が誤り | **一部確認** | `READ TOC` 形式 1（マルチセッション情報）が `05/24/00` で落ちる。これが CDFS に落ちる引き金（§4.4）。`GET PERFORMANCE 0xAC` も `05/20/00` だが、これは UDF mount 後も出ており（`x-udf6` でも 2 件）、mount の成否には効いていない。`READ DISC INFORMATION 0x51` / `GET CONFIGURATION 0x46` / `MODE SENSE(10) 2A` / `READ CAPACITY` / `READ(10)` / `READ(12)` は**全部応答できている**（CHECK CONDITION 0 件） |
| 2 | 大きな LBA・大きな転送長の READ(10) の誤り | **否定** | 素の状態で Windows が出した READ(10) は 9 件、LBA 0〜26、転送長は全部 1 ブロック（2048 バイト）。16 MiB 超も 2 GiB 超も転送長 0 も**一度も出ていない**。`READ(12)` は 0 件。UDF に mount できた `x-udf6` でも最大は 32 ブロック（64 KiB）で、`residue=0 status=0` で全部通っている |
| 3 | READ CAPACITY の最終 LBA が誤り | **否定** | 全 14 件で `lastLBA=4246044`、ブロック長 2048。ISO の実サイズ 4 246 045 セクター（最終 LBA 4 246 044）と**一致**。`x-udf6` はこの値で UDF の Anchor（LBA 256 と最終 LBA）を正しく読めている |
| 4 | ISO9660（cdfs）として mount され、ファイル名の扱いが合わない | **確認** | `fsutil fsinfo volumeinfo D:` が **`ファイル システム名 : CDFS`**。`dir D:\` は ISO9660 の `README.TXT`（135 バイト）1 個だけ。`dir D:\sources` は「ファイルが見つかりません」。ホスト側で確かめたとおり、この ISO の ISO9660 側は `README.TXT` だけで、実体（`sources` / `boot` / `efi`）は UDF 側にしかない |

### 5.1 因果（わかったこと）

1. Windows は CD-ROM を**マルチセッション**として扱おうとし、`READ TOC` の**形式 1**
   （multi-session information）を訊く。
2. この VMM は `READ TOC` で `format == 0` 以外を `05/24/00`（INVALID FIELD IN CDB）で返す。
3. Windows はそれを「このメディアはマルチセッションを扱えない（＝シングルセッションの
   ISO9660）」と解釈し、**UDF を試さずに CDFS で mount** する。
4. CDFS で見えるのは ISO9660 の `README.TXT` だけなので、`sources` が無い。

`x-udf6`（形式 1 に「セッション 1・LBA 0・完結」を返すだけ）で **UDF に mount され、
`sources` が全部見えた**ので、この 1・2・3 の筋は実測で裏が取れている。
`udfs.sys` が WinPE に無いという可能性は、`x-udf6` が UDF として mount できたことで**否定**された
（ドライバーは居る。呼ばれていなかっただけ）。

### 5.2 補足（事実）

- `MODESENSE(10)` の応答が 38 バイトで、要求 40 バイトに対して `residue=2`（短い）。
  これは正常（モードページ 2A は 30 バイト + ヘッダ 8 バイト = 38）。
- `GET EVENT STATUS NOTIFICATION` は 95 件、全部 GOOD。メディアクラスは
  「メディアあり・変更なし」を返している。
- ゲストが 22〜24 s に `PSCI SYSTEM_RESET` する揺れは 5 本中 3 本で出た
  （`v4f-bulked.md` §4.5 と同じ、原因は未特定）。判定に使った `x-udf` と `x-udf6` は
  どちらも reset していない。

## 6. 次の一手

1. **`READ TOC` の形式 1 を実装する（本命）**。`Sources/VMMCore/SCSICDROM.swift` の `readTOC`。
   形式 1 はマルチセッション情報で、ヘッダ 4 バイト（データ長 2・予約 1・最初のセッション番号 1）+
   セッション記述子 8 バイト（予約 1・ADR/Control 1・最初のトラック番号 1・予約 1・
   最初のセッションの開始アドレス 4）。この ISO はシングルセッション・完結なので、
   「セッション 1 個・最初のセッションの開始 LBA 0」を返せばよい。
   実験ではこの形（ヘッダ + セッション記述子 1 個）を返すだけで UDF に mount された（§4.4）。
2. 形式 2（トラック情報の全量）と形式 3（トラック番号による検索）も、Windows が訊くなら
   同じ調子で足す。今回のログでは**形式 1 だけ**が落ちていた。
3. `GET PERFORMANCE 0xAC` は `05/20/00` のままでよい（UDF mount 後も出るが無害）。
   ただし気になるなら「未対応」を正直に返す現状のままでよい。
4. 修正後は `x-udf6` と同じ手順で、`fsutil fsinfo volumeinfo D:` が `UDF`、
   `dir D:\sources` が 186 ファイルになることを確認し、Setup が言語選択へ進むかを見る。
5. `swift test` に `READ TOC` 形式 1 のテストを足す（`Tests/VMMCoreTests/SCSICDROMTests.swift`）。

## 7. 成果物

- この文書: `scratchpad/x-udf-draft.md`
- ログ: `x-udf.log`（本命、CDFS になった）、`x-udf6.log`（READ TOC 形式 1 を返して UDF になった）、
  `x-udf2/3/4/5.log`（画面が読めなかった実行）
- 画像: `x-udf-{1..7}.png`（本命の 7 段階。うち 4〜7 が判定の根拠）、
  `x-udf6-{2,3,4}.png`（UDF になった実行）、`x-udf2/3/4/5-*.png`
- 実行スクリプト: `x-udf-run.sh`、`x-udf2-run.sh` … `x-udf6-run.sh`
- 一時トレース（`VMM_TRACE_UDF`、`udfTrace`、`// TEMPORARY`）と、
  `READ TOC` 形式 1 の実験用実装は**すべて外した**。`git diff` は空（§8）。

## 8. 確認

- `grep -rn "TEMPORARY\|udfTrace" Sources/ Tests/` は **0 件**。
- `git diff` は**空**。`git status --short` は既存の `?? ../../external` のみ。
- `pgrep -x vmm` は **0 件**。
- ISO は読み取り専用で開いただけで、コピー・移動・変更はしていない。インストールは開始していない
  （「次へ」「今すぐインストール」は一度も押していない）。

## 完了報告

### 疑い 1〜4 の判定

| # | 疑い | 判定 |
| --- | --- | --- |
| 1 | UDF ドライバーが送る SCSI 命令の未対応・応答の誤り | **一部確認**（`READ TOC` 形式 1 が `05/24/00`。これが引き金。`GET PERFORMANCE 0xAC` も `05/20/00` だが無害。`0x51` / `0x46` / `MODE SENSE 2A` / `READ CAPACITY` / `READ(10)` / `READ(12)` は全部 GOOD） |
| 2 | 大きな LBA・大きな転送長の READ(10) の誤り | **否定**（素の状態の READ(10) は 9 件、LBA 0〜26、全部 1 ブロック。16 MiB 超・2 GiB 超・転送長 0 は 0 件） |
| 3 | READ CAPACITY の最終 LBA が誤り | **否定**（全 14 件 `lastLBA=4246044`、実サイズ 4 246 045 セクターと一致。`x-udf6` はこの値で Anchor を読めている） |
| 4 | ISO9660（cdfs）として mount され、ファイル名の扱いが合わない | **確認**（`ファイル システム名 : CDFS`。`dir D:\` は `README.TXT` 1 個だけ。実体は UDF 側にしかない） |

### 決め手のトレース（10 行以内）

```
[udf] op=43 cdb=[43 00 01 00 00 00 00 00 0c 00] out=0 -> status sense=05/24/00   ← READ TOC 形式 1 が落ちる
[udf] op=03 cdb=[03 00 00 00 12 00 …]           -> data 18                       ← REQUEST SENSE: 05/24/00
[udf] READ CAPACITY lastLBA=4246044 blocksize=2048                               ← 容量は正しい
[udf] READ lba=16 blocks=1 …                     -> data 2048                    ← ISO9660 の PVD だけ読む
[udf] READ lba=26 blocks=1 …                     -> data 2048                    ← ISO9660 のルート（README.TXT のみ）
   （LBA 19/20/21 の UDF VRS と LBA 256 の Anchor は 0 回）
x-udf6（形式 1 に応答させるだけ）:
[udf] op=43 cdb=[43 00 01 00 00 00 00 00 0c 00] out=0 -> data 12                 ← 形式 1 に答える
[udf] READ lba=19 blocks=1 …  [udf] READ lba=20 …  [udf] READ lba=256 blocks=1 …  ← VRS と Anchor を読む
[udf] READ lba=306 blocks=2 …                                                    ← UDF のルート FE + ディレクトリ
```

### ファイルシステムの名前（Kimi の読み）

- 素の状態: **`ファイル システム名 : CDFS`**（`x-udf-6.png`）、`dir D:\` は
  `README.TXT` 135 バイト 1 個だけ（`x-udf-4.png` / `x-udf-5.png`）。
- READ TOC 形式 1 を返した状態: **`ファイル システム名 : UDF`**（`x-udf6-3.png`）、
  `dir D:\sources` は **186 個のファイル / 8,526,205,122 バイト / 19 個のディレクトリ**（`x-udf6-4.png`）。

### 直し方の案

1. `SCSICDROM.readTOC` で `format == 1` を実装する。MMC-6 §6.3.3 の形で、返すのは 12 バイト:
   データ長 `0x000A`、予約 0、最初のセッション番号 1、
   セッション記述子（予約 0、ADR/Control `0x14`、最初のトラック番号 1、予約 0、
   最初のセッションの開始アドレス = LBA 0 の 4 バイト）。
   （この実験では記述子を 10 バイトにして 14 バイト返したが、それでも UDF に mount された。
   仕様どおりの 12 バイトで実装するのが正しい。）
2. `swift test` に形式 1 のテストを足す（シングルセッション・完結・LBA 0）。
3. 同じ手順で `fsutil fsinfo volumeinfo D:` が `UDF`、`dir D:\sources` が通ることを確認する。
4. `GET PERFORMANCE 0xAC` の `05/20/00` はそのままでよい（UDF mount 後も出るが無害）。

### git diff が空であること

`git diff` は**空**（出力なし）。`git status --short` は既存の `?? ../../external` のみ。
`grep -rn "TEMPORARY\|udfTrace" Sources/ Tests/` は **0 件**。

### pgrep -x vmm

**0 件。**
