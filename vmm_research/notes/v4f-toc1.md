# READ TOC 形式 1 を実装し、Windows が ISO を UDF で読むか・Setup が先へ進むかを確かめた

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、main と同じ内容）
観測日: 2026-11-19 / コードは**修正した**（`SCSICDROM.readTOC` の形式 1 と、そのテスト）
前回ノート: `v4f-udf.md`（CDFS に落ちる原因＝READ TOC 形式 1 の未対応）、
`v4f-pmu.md`（ISO の起動引数と Enter の送り方）

## 1. 目的

`v4f-udf.md` の実験（形式 1 にヘッダ 4 + 記述子 10 の 14 バイトを返す仮実装）で
`D:` が **UDF** に mount され `dir D:\sources` が 186 ファイルになった。
ここではその仮実装を**仕様どおりの 12 バイト**（MMC-6 §6.3.3: ヘッダ 4 + セッション記述子 8）で
本体に実装し、

1. 単体テストで形（データ長 `0x000A`、最初/最後のセッション番号 1、記述子 `00 14 01 00`、
   開始アドレス LBA 0、MSF なら `00:02:00`、割り当て長での切り詰め、形式 0 が不変、
   形式 2 以上は `05/24/00`）を固定する。
2. Windows 11 の WinPE を起動し、Setup がドライバーのダイアログより先へ進むかを見る。
3. edk2 だけ（ISO なし）と Linux で回帰を取る。

## 2. 環境

- VMM: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <64 GiB の sparse> --usb-cdrom <ISO> --usb-input --screenshot <png>`
  （`v4f-pmu.md` と同じ引数。NVMe は既存の `v4f-nvme.img` を再利用）
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （**読み取り専用でしか開いていない**。ログに `8492090 KiB (4246045 sectors of 2048 bytes, read-only)`。
  コピー・移動・変更はしていない）
- ゲスト: Windows 11 Client ARM64 26100.9457 の Setup（WinPE）
- 標準入力は FIFO。**起動直後 0.5 秒ごとに `\r` を 60 秒だけ**。以降は Enter を送らない
  （Setup のボタンを押さないため）。ドライバーのダイアログで止まった時だけ Shift+F10 を 4 回（各 3 秒）送る。
- 画面は `SIGUSR1` で保存。読むのは Kimi（`logfare/kimi-k2.7-code`）の書き起こしだけで、
  画像から推測した内容は書かない。
- 停止はすべて自分が起こした PID への `SIGTERM`（3 秒後に `SIGKILL`）。
  `pkill -f` / `pgrep -f` は不使用。各実行のあと `pgrep -x vmm` は 0 件。

## 3. 手順

1. `Tests/VMMCoreTests/SCSICDROMTests.swift` に形式 1 のテストを 3 本足し、既存の
   「形式 1 は拒否」を「形式 2・3 は拒否」に変え、割り当て長 0 の表に形式 1 を加える。`swift test` で赤を確認。
2. `Sources/VMMCore/SCSICDROM.swift` の `readTOC` に形式 1 を実装（`multiSessionTable(msf:)`）。`swift test` 全体。
3. `swift build` → ISO 起動 → 60 秒だけ Enter → 10 秒ごとに画面を保存。
   無操作のまま最大 15 分（実行 `v4f-toc1b` は 309 秒で停止）。
4. ドライバーのダイアログで止まったので Shift+F10 で cmd を開き、`fsutil fsinfo volumeinfo D:`、
   `dir D:\sources`、`dir D:\sources\install.wim`、`echo list disk | diskpart` を打って保存。
5. 追加で、UDF の**中身が読めるか**を `copy` で確かめた（D: は読むだけ。X: は RAM ディスク）。
6. 回帰: edk2 だけ（ISO なし、1024 MiB、45 秒）と Linux（`run.sh --cpus 2 --usb-cdrom <ISO>`）。

## 4. 結果

### 4.1 テスト（Red → Green）

先に書いたテストは 4 件の issue で落ちた（形式 1 の 3 本と、割り当て長 0 の表）。

```
✘ Test readTOCFormatOneDescribesTheSingleSession() recorded an issue at SCSICDROMTests.swift:744:25
✘ Test readTOCFormatOneCanUseMSFAddresses() recorded an issue at SCSICDROMTests.swift:762:25
✘ Test readTOCFormatOneHonoursTheAllocationLength() recorded an issue at SCSICDROMTests.swift:774:25
✘ Test dataInCommandsWithZeroAllocationLengthAreGoodWithoutData() … .status(phase: … asc: 36 …)
```

実装後の全体: `Test run with 858 tests in 57 suites passed`。

実装した応答（`allocationLength >= 12`）:

```
00 0A 01 01  00 14 01 00 00 00 00 00
```

- `00 0A` … TOC データ長（自分より後ろの 10 バイト）
- `01` … 最初のセッション番号、`01` … 最後のセッション番号
- `00` … 予約、`14` … ADR 1 + Control 4（データトラック）、`01` … セッション内の最初のトラック番号、`00` … 予約
- `00 00 00 00` … 最初のセッションの開始アドレス = LBA 0（MSF ビットで `00 00 02 00`）
- 割り当て長が 12 未満ならその長さで切る（データ長フィールドは `00 0A` のまま）
- 形式 0 の応答は 1 バイトも変えていない（既存テストがそのまま通る）。形式 2・3 は従来どおり `05/24/00`。

### 4.2 Windows: どこまで進んだか（Kimi の読み）

| 画像 | Kimi の答えの要点 |
| --- | --- |
| `v4f-toc1b-3.png`（22 s〜309 s 同一） | 「Windows 11 セットアップ / ハードウェアを表示するにはドライバーをインストールしてください / ドライバーを含むフォルダーの参照 / **コンピューターに必要なメディア ドライバーがありません。DVD、USB、またはハード ディスク ドライブである可能性があります** / 戻る(B) インストール(I)」 |
| `v4f-toc1-4.png`（同じ画面） | 同上（同一の文言） |

**Setup は言語・時刻・キーボードの画面に進まず、ドライバーのダイアログで止まったまま。**
無操作で 309 秒（5 分）観測して画面は 1 枚も変わらなかった（`v4f-toc1b-3..28` はすべて同一 md5）。
Enter は起動直後の 60 秒だけなので、ボタンは一度も押していない。

Shift+F10 で cmd を開いて打った読み取り専用の確認（`v4f-toc1-cmd1/2b/5/7.png`）:

| コマンド | Kimi の書き起こしの要点 |
| --- | --- |
| `fsutil fsinfo volumeinfo D:` | `ボリューム名 : CCCOMA_A64FRE_JA-JP_DV9` / `ボリューム シリアル番号 : 0xd53e8ee3` / **`ファイル システム名 : UDF`** / `読み取り専用です` / `ファイル名の大文字小文字を保持` / `Unicode 使用をサポート` / `ハード リンクをサポートします` |
| `dir D:\sources` | `186 個のファイル 8,526,205,122 バイト / 19 個のディレクトリ`（`winsetup.dll` `install.wim` など） |
| `dir D:\sources\install.wim` | `2026/09/14 04:32 7,731,953,148 install.wim` / `1 個のファイル` |
| `echo list disk \| diskpart` → `list disk` | `ディスク 0 オンライン 64 GB 64 GB *`（GPT） |

**READ TOC 形式 1 を返すだけで、前回の実験と同じく D: は UDF になり、`sources` が全部見える。**
それでも Setup はダイアログから進まない。つまり **UDF に mount できないことは、この停止の原因ではない**
（`v4f-pmu.md` §4.3 の「メディア ドライバーが見つかりません」は別の理由で出ている）。

### 4.3 UDF の中身は「見える」が「大きなファイルは読めない」

`copy` で RAM ディスク（X:）へ書き出して確かめた（D: は読むだけ）。

| コマンド | Kimi の書き起こしの要点 |
| --- | --- |
| `dir D:\sources\uxlibres.dll` → `copy … X:\t.dll` → `dir X:\t.dll` | `12,704 uxlibres.dll` → `1 個のファイルをコピーしました。` → `12,704 t.dll`（サイズ一致） |
| `copy D:\sources\winsetupmon.sys X:\m.sys` | `1 個のファイルをコピーしました。`（143,896 バイト）だが、その約 7 秒後に BSOD |
| `copy D:\bootmgr.efi X:\t.efi`（3,099,128 バイト） | 実行の約 5 秒後に BSOD |
| `dism /Get-WimInfo /WimFile:D:\sources\install.wim /index:1` | `エラー: 13 / データが無効です。` |

BSOD の画面（`v4f-toc1r-5.png`、`v4f-toc1l-8.png`、`v4f-toc1k-8.png`）:

```
Your device ran into a problem and needs to restart.
We'll restart for you.
Stop code: IRQL_NOT_LESS_OR_EQUAL (0xA)
What failed: ntoskrnl.exe
```

そのあとゲストは TianoCore の画面に戻る（VMM のログでは `PSCI SYSTEM_RESET` → `warm reset #1`）。

補足（事実）:

- 12 KB のコピーは成功し、サイズも一致した。**UDF のメタデータと小さなファイルの読み出しは通る。**
- 100 KB 級（143,896 バイト）は「コピーしました」まで行くが長くは生き残らない。
  3 MB では確実に落ちる。**大きさに依存している。**
- 一時トレース（`VMM_TRACE_UDF`、観測後に削除）を入れた実行 `v4f-toc1n` では、この区間の
  `READ(10)` は 21,602 件、うち **20,952 件が 32 ブロック（64 KiB）**、残りが 1〜26 ブロックで、
  読んだ LBA は 0〜4 246 045 の全域だった。SCSI 側は**全部 GOOD**（`sense=0/0/0`）で、
  失敗は `0x23 READ FORMAT CAPACITIES` 3 件（`05/32/00`）と `MODE SENSE(6)` のページ
  `0x1C`/`0x08` 3 件（`05/36/00`）だけ。**SCSI の応答で落ちているわけではない。**
- ゲストの `PSCI SYSTEM_RESET` は 6 本中 5 本で出た（`v4f-udf.md` §5.2 と同じ揺れ）。
  無操作の `v4f-toc1b`（309 秒）と `v4f-toc1`（905 秒）では**出ていない**。

### 4.4 回帰

| 実行 | 結果 |
| --- | --- |
| edk2 だけ（ISO なし、1024 MiB、45 s） | `BdsDxe: No bootable option or device was found.` → `BdsDxe: Press any key to enter the Boot Manager Menu.`（前回どおり、`v4f-toc1-edk2.png`）。exit 0 |
| Linux（`run.sh --cpus 2 --usb-cdrom <ISO>`、44 s） | `Run /bin/sh as init process` まで前回どおり。vCPU 1 も動いている。`sysreg traps=4`。exit 0。**ただしこの Alpine の initramfs には `ls` `cat` `mount` `mkdir` が入っておらず**（`/bin/sh: ls: not found`）、`usb-storage` / `sr_mod` / `udf` のモジュールも無いので、**CD-ROM の中身は読めていない**。カーネルは xHCI を `0000:00:03.0 [5848:0003]` として認識し、`usb-cdrom: … read-only` を VMM 側で開いている（`v4f-toc1-linux.log`） |

Linux で「見える・読める」の確認までは届かなかった（initramfs の制約）。SCSI の変更は
READ TOC の 1 コマンドだけなので、Linux がこのコマンドを送らない限り影響しない。

## 5. 結論

| 問い | 答え | 根拠 |
| --- | --- | --- |
| READ TOC 形式 1 は仕様どおりに返るか | **返る** | `00 0A 01 01 00 14 01 00 00 00 00 00`、MSF で `00 00 02 00`、割り当て長で切る、形式 0 不変、形式 2 以上は `05/24/00`。858 テスト全部通る |
| Windows は ISO を UDF で読むか | **読む** | `fsutil fsinfo volumeinfo D:` が **`ファイル システム名 : UDF`**、`dir D:\sources` が 186 ファイル / 8.5 GB、`install.wim` 7,731,953,148 バイトが見える |
| Setup は先へ進むか | **進まない** | 22 秒から 309 秒まで同じ「メディア ドライバーがありません」のダイアログ（無操作、Enter は最初の 60 秒だけ）。言語選択・「今すぐインストール」・プロダクトキー・エディション・ライセンス・インストールの種類のどの画面にも到達していない |
| UDF の読み出しは完全か | **完全ではない** | 12 KB のコピーは成功、143,896 バイトは成功表示の約 7 秒後に BSOD、3 MB で 5 秒後に BSOD（`IRQL_NOT_LESS_OR_EQUAL (0xA)` / `ntoskrnl.exe`）。`dism /Get-WimInfo` は `エラー: 13 データが無効です` |

**原因の切り分けが 1 段進んだ。** `v4f-udf.md` の「READ TOC 形式 1 が引金で CDFS に落ちる」は
本体実装でも再現せず（UDF になる）、**Setup の停止は mount の問題ではなく、
UDF から大きなファイル（install.wim / boot.wim）を読み出す段で壊れること**が新しい壁である。
Setup が「メディア ドライバーがありません」と言うのは、install.wim を持つメディアを
列挙・open できていないという意味で、小さなメタデータが読めることとは矛盾しない。

## 6. 次の一手

1. **大きな READ(10) の経路を疑う**（最優先）。32 ブロック（64 KiB）の READ が 2 万件通っているのに
   3 MB のコピーで `IRQL_NOT_LESS_OR_EQUAL` になるので、`USBBOT` のデータフェーズ
   （residue / short packet / 途中の `CANCELED`）か、xHCI の TRB リングの扱いを見る。
   次の観測は (a) `VMM_TRACE_UDF` を戻して BSOD 直前 200 件の CDB と CSW の residue を取る、
   (b) xHCI のイベント TRB（`Transfer Event` の residue）を同時に取る、の 2 点。
2. **Windows 11 の要件を確認する**（Setup が次の画面に進むために要りそうなもの）。
   - **TPM 2.0**: この VMM は TPM を 1 つも見せていない（`grep -rin tpm Sources/` が 0 件）。
     `v4-research-windows-platform.md` §2 のとおり 26300 の Setup は互換性スキャンを hard-block する。
     最も安いのは `Shift+F10` → `reg add HKLM\SYSTEM\Setup\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1`
     （+ `BypassSecureBootCheck` / `BypassRAMCheck` / `BypassCPUCheck` / `BypassStorageCheck`）。
     本物を出すなら CRB + swtpm で ~1,000 行。
   - **セキュアブート**: 「有効」ではなく「対応（capable）」でよい。edk2 の
     `SecureBootEnable` と db の有無を確認する（今回は未確認）。
   - **メモリ**: 4096 MiB で起動しているので要件（4 GiB）は満たす。CPU も 4 基。
   - **インストール先のディスク**: NVMe 64 GiB は `diskpart` の `list disk` に
     「ディスク 0 オンライン 64 GB 64 GB *（GPT）」として**見えている**。
     未フォーマット・未パーティションなので、Setup が「インストールの種類」まで進んだときに
     選べるかは別途確認が要る（`v4c-nvme.md` の経路）。
3. **順序**: まず 1（読み出しの破綻）を直さないと、LabConfig を入れても install.wim を
   展開する段で同じ BSOD になる公算が高い。1 のあとに 2 の LabConfig で言語選択まで通す。
4. Linux の回帰は、`usb-storage` / `sr_mod` / `udf` と `mount` の入った initramfs を用意して
   `mount -t udf` まで見る（今回は initramfs の制約で届かなかった）。

## 7. 成果物

- コード: `Sources/VMMCore/SCSICDROM.swift`（`readTOC` の形式 1、`multiSessionTable(msf:)`）
- テスト: `Tests/VMMCoreTests/SCSICDROMTests.swift`（形式 1 の 3 本、形式 2・3 の拒否、割り当て長 0）
- この文書: `scratchpad/v4f-toc1-draft.md`
- 観測（Windows）: `v4f-toc1-1..82.png`（本命、10 秒ごと）、`v4f-toc1b-1..28.png`（無操作 309 秒）、
  `v4f-toc1-cmd1/2b/5/7.png`（fsutil / dir / diskpart）、`v4f-toc1l-*` `v4f-toc1r-*`（コピーと BSOD）、
  `v4f-toc1c-4.png`（DISM エラー 13）
- ログ: `v4f-toc1.log`（905 s）、`v4f-toc1b.log`（309 s）、`v4f-toc1c..r.log`（切り分け）、
  `v4f-toc1n.log`（一時トレース付き）、`v4f-toc1-edk2.log`、`v4f-toc1-linux.log`
- 実行スクリプト: `v4f-toc1-run.sh`、`v4f-toc1b-run.sh`、`v4f-toc1c..r-run.sh`、`v4f-toc1-regress.sh`
- 一時トレースは**すべて外した**（`grep -rn "TEMPORARY\|TRACETOC\|executeUntraced" Sources/ Tests/` が 0 件）
