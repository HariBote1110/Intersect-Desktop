# V4f 作業 B: 3%（〜24%）でゲストが再起動する原因 = BSOD `DPC_WATCHDOG_VIOLATION (0x133)`

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win2`、HEAD `9dca791`、main と同じ内容）
観測日: 2026-11-19 / 関連ノート: `v4f-install.md`（前回）、`v4f-bsod.md`、`v4f-research-windows.md`

## 1. 目的

前回（`v4f-install.md`）は、Setup が `インストールするファイルの準備中 (3%)` のときに
ゲストが自分から `PSCI SYSTEM_RESET` を出し、その直後の画面を撮り逃した。
今回は**リセットの瞬間に VMM を止めて画面を残す**ことで、その再起動が
「Setup の正規の再起動」なのか「BSOD からの自動再起動」なのかを画面だけで決める。

## 2. 一時の観測用の変更（観測後に全部削除した）

`Sources/vmm/main.swift` だけに、`// TEMPORARY` の印を付けて次を入れた（観測後に `git checkout --` で削除）。

1. `VMM_FREEZE_ON_RESET=1` のとき、ゲストの `PSCI SYSTEM_RESET` を**実行せず**、
   - その時点の画面を PNG に保存（`--screenshot` のパスへ。理由は `freeze-on-reset`）
   - 全 vCPU の `PC` / `ESR_EL1` / `SPSR_EL1` / `ELR_EL1` と `phase` をログに出す
   - `break orchestrate` で VMM を正常終了（exit 0）
2. `VMM_FREEZE_AFTER_SECONDS`（既定 300 秒）より前のリセットは凍結しない。
   起動直後 17 秒のリセットは**インストールメディア自身の再起動**で、BSOD ではないため
   （§4.1 で確認した）。
3. `PSCI SYSTEM_OFF` でも同じく止まる（今回は発火せず）。
4. 参考: 前回のノートの `Alt+N` の送り方 `ESC [ 1 ; 2 N` は**Shift+N** になる
   （`USBSKeymap.modifiers` は `m - 1` のビット 0 が Shift、ビット 1 が Alt）。
   Alt は `ESC [ 1 ; 3 N`。ただし今回は Alt 系は一度も効かなかったので使っていない。

## 3. 環境

- ホスト: Mac16,10 / macOS 26.6.2 / 本体の空き 110 GiB（作業開始時）
- 仮想ディスク: `scratchpad/v4f-install2-nvme.img`（本体 APFS、`truncate -s 64g`、**スパース**）
- 変数ファイル: 実行ごとに新規（`786432 bytes of 0xFF`）
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （ログに `read-only`。**読み取り専用で開いただけ**）
- 起動引数（前回と同じ）:
  `run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <img> --usb-cdrom <ISO> --usb-input --screenshot <png>`
- 操作: VMM は `os.setsid()` で自分のシェルから切り離し、FIFO に常時オープンの書き込み側を 1 本置いた
- 画面の読み: **すべて** `~/.opencode/bin/opencode run --archived -m logfare/kimi-k2.7-code … --file <png>` の答えのみ

## 4. 結果

### 4.1 起動直後 17 秒のリセットは BSOD ではない（切り分け）

最初の 2 回は、フックの閾値を入れていなかったため起動 16〜17 秒のリセットで止まった。
その画面は**真っ黒**（Kimi「completely black」）。
同じ設定で**フックを外して**回すと、同じ 17 秒のリセットのあと
`Windows セットアップ / アップグレードを開始し、インストール メディアから起動したようです / [はい(Y)] [いいえ(N)]`
に進んだ（Kimi の読み）。よってこのリセットは**メディア側の通常の再起動**で、今回の原因ではない。
（このダイアログが出たのは、ディスクに前回の残骸があったため。ディスクを作り直したら出なくなった。）

### 4.2 本番の 2 回の実行（どちらも BSOD を撮れた）

| 実行 | 開始 | インストール開始 | リセット | その時の進捗 | 画面の読み（Kimi） |
| --- | --- | --- | --- | --- | --- |
| 1 回目（`w3run`） | 16:06:08 | 16:30:35（1%） | 16:31:26（起動から 1517.6 s） | 1% 表示の 33 秒後 | **BSOD: `Stop code: DPC_WATCHDOG_VIOLATION (0x133)`** |
| 2 回目（`w4run`） | 16:34:28 | 16:53:29（7%） | 16:57:22（起動から 1374.0 s） | **24%** の直後 | **BSOD: `Stop code: DPC_WATCHDOG_VIOLATION (0x133)`** |

2 回目の進捗の推移（Kimi の読み）: 1% → **7%**（16:53:50）→ **17%**（16:55:02）→
**24%**（16:56:51 と 16:57:06）→ 16:57:22 に BSOD。

### 4.3 停止コード（Kimi の読み。2 枚とも同じ）

1 回目の画面（`v4f-install2-bsod-run1.png`）:

```
Your device ran into a problem and needs to restart.
0% complete
Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

2 回目の画面（`v4f-install2-bsod.png`）:

```
Your device ran into a problem and needs to restart.
We'll restart for you.

Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

追加で聞いたこと（両方）:

- `What failed:` の行 … **無い**（失敗したドライバーの名前は画面に出ていない）
- QR コード … **無い**
- 悲しい顔の絵文字 … **無い**（2 回目は "We'll restart for you." の行がある）
- 背景 … 黒

> **重要**: 停止コードは **`DPC_WATCHDOG_VIOLATION`（0x133）**。
> 失敗したドライバー名は画面に無い。前回のノートが「BSOD を撮り逃した」としていたのは正しく、
> 3%（実際は 1%〜24%）での再起動は **Setup の正規の再起動ではなく BSOD からの自動再起動**だった。

### 4.4 全 vCPU の PC と ESR（フックが記録した値）

2 回目（16:57:22、リセットを出した瞬間）:

```
vCPU 0: pc=0xfffff803aa4d1804 esr=0xf200f002 spsr=0x600000c4 elr=0xfffff803a4c0140c
vCPU 1: pc=0xfffff803a4f07574 esr=0x5600005b spsr=0x60000144 elr=0xfffff803a4f0b680
vCPU 2: pc=0xfffff803a4f07574 esr=0x5600103d spsr=0x60000144 elr=0xfffff8023ee228c8
vCPU 3: pc=0xfffff803a4f07574 esr=0x56001004 spsr=0x60000144 elr=0xfffff803a4f0b578
```

1 回目（16:31:26）:

```
vCPU 0: pc=0xfffff800e7cd1804 esr=0xf200f002 spsr=0x600000c4 elr=0xfffff800e240140c
vCPU 1: pc=0xfffff800e2707574 esr=0x56001004 spsr=0x60000144 elr=0xfffff800e270b5ec
vCPU 2: pc=0xfffff800e2707574 esr=0x56001004 spsr=0x60000144 elr=0xfffff800e270b5ec
vCPU 3: pc=0xfffff800e2707574 esr=0x56000034 spsr=0x60000144 elr=0xfffff800e270b5ec
```

読み方（観測できたことだけ）:

- **リセットを出したのは vCPU 0**（`PSCI SYSTEM_RESET at pc=…`）。PC は `0xfffff8…`＝Windows カーネル。
  2 回の実行で**下位 3 ニブル `0x804` が一致**（`…d1804` / `…d1804`）し、コードの同じ場所から呼んでいる。
- vCPU 0 の `ESR_EL1` は `0xf200f002`（EC=0x3C＝BRK ではない。EC 0x3C は "BRK instruction"、
  0xf2 の上位は EC=0x3C ではないので、これは**リセット時に書かれた値ではなく直前の HVC/SMC 系の残り**とみられる。
  断定しない）。`SPSR_EL1=0x600000c4`＝EL1h / DAIF マスクの状態。
- vCPU 1〜3 は的を絞れない（`0x5600….` の ESR はデータアボート系の値で、割り込み待ちのループ）。
  重要なのは**4 つとも Windows カーネルのアドレスに居る**こと。ファームウェアには戻っていない。
- 2 回目は vCPU 1〜3 の PC が**完全に同一**（`0xfffff803a4f07574`）。3 つが同じスピンループに居る。

### 4.5 VMM のログの要点（2 回目）

```
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff803aa4d1804 (resetting)
[tmp] reset after 1374.0 s; freeze threshold 300 s
[tmp] freeze on reset: screen and registers kept, the VMM stops
…
[v2] stopped after 1374.08 s: data aborts=628442 hvc=33 sysreg traps=7 vtimer=0 wfi/wfe=0
[v2] vCPU 0: data aborts=508052 hvc=18 sysreg traps=1 vtimer=0 wfi/wfe=0 exit=0 last=EXCEPTION pc=0xfffff803aa4d1804
[v2] vCPU 1: data aborts=45377 hvc=2 … last=CANCELED pc=0xfffff8039f904998
[v2] vCPU 2: data aborts=34390 hvc=2 … last=CANCELED pc=0xfffff803a0e42aec
[v2] vCPU 3: data aborts=40623 hvc=11 … last=CANCELED pc=0xfffff8039f904998
[v2] variable store: 119 commits (2 erases), 539264 bytes written
[v2] vars flash mapping: 353 map, 352 unmap, 0 out-of-order notifications, …
```

- リセット前に**パニックや MMIO の異常は出ていない**（`unhandled MMIO` も `unexpected exit` も無し）。
- `hvc=33` / `sysreg traps=7` / `vtimer=0` / `wfi/wfe=0` は前回（`v4f-install.md` §5.4）と同じ水準。
  **仮想タイマーによる exit が 1 回も無い**のは前回と同じ（今回は関係なし。0x133 は DPC の話で、
  DPC はタイマーではなく割り込みの遅延で監視される）。
- ログ末尾: `scratchpad/v4f-install2-fail.log`（60 行、`\0` 除去済み）。
  フル: `scratchpad/v4f-install2-w4run.log`。

### 4.6 画面ごとの時刻（2 回目、`w4run`）

| 時刻 | 画面（Kimi の読みの要点） | 送ったキー |
| --- | --- | --- |
| 16:34:53 | `言語設定を選択`（日本語 (日本) / 次へ） | Shift+F10 ×3（16:35:40 に cmd） |
| 16:35:40 | `管理者: X:\windows\system32\cmd.exe`（`X:\sources>`） | `reg add` ×3 |
| 16:36:34 | `この操作を正しく終了しました。` が **3 回**（Kimi 確認） | `exit` ×3 |
| 16:37:06 | 言語設定に戻る | 次へ |
| 16:37:29 | `キーボード設定を選択`（Microsoft IME / 101/102） | 次へ |
| 16:37:29 | `セットアップ オプションの選択`（Windows 11 のインストール / 同意 ☐） | Tab → Space |
| 16:37:58 | 同意が **☑**（Kimi「checked」） | Tab ×2 → Enter（**誤って「サポート リンク」ダイアログを開いた**） |
| 16:38:31 | `サポート リンク / リンクを開けません … https://aka.ms/SetupFaq / OK` | Enter で閉じる |
| 16:40:35 | 同上（`SetupLegal`。Tab が「法的事項」に当たっていた） | Esc → Tab で 次へへ |
| 16:42:27 | `キーボード設定を選択` | 次へ |
| 16:43:00 | `セットアップ オプションの選択`（同意 ☐ に戻っていた） | Tab → Space → Tab ×4 |
| 16:47:39 | `プロダクト キーを入力してください`（入力欄にカーソル） | Tab（→ `プロダクト キーがありません`） |
| 16:48:16 | 同画面、フォーカスが `プロダクト キーがありません` | Enter |
| 16:48:44 | エディション選択（**Windows 11 Home** が選択） | ↓ ×2 |
| 16:49:28 | **Windows 11 Pro** が選択（説明も Pro） | Enter |
| 16:50:02 | `適用される通知とライセンス条項`（`拒否する(D)` / `同意する(A)`） | Enter（**同意する**） |
| 16:51:29 | `Windows のインストール場所を選んでください`／**`ディスク 0 の未割り当て領域 64.0 GB`** が選択 | Enter |
| 16:52:26 | `インストール準備完了`／`✔ Windows 11 Pro をインストール`／`✔ 何も引き継がない`／`インストール(I)` | Enter |
| 16:53:29 | `Windows 11 をインストールしています`／**7% 完了しました** | （送らない） |
| 16:55:02 | 同画面 **17%** | — |
| 16:56:51 / 16:57:06 | 同画面 **24%** | — |
| **16:57:22** | **BSOD `DPC_WATCHDOG_VIOLATION (0x133)`**（フックがここで停止） | — |

> 補足（観測された事実）: 今回は前回と違い、ライセンス条項が**チェックボックスではなく
> `拒否する(D)` / `同意する(A)` のボタン**の画面だった。また `インストール準備完了` の画面が挟まった。
> 前回のノートの「ライセンス同意はチェックボックス」は、前回の実行での読みであり、今回は違う。
> **Tab の順序は画面ごとに一定しない**（チェックボックス → 次へ が 1 回で行けることも、
> リンクに飛ぶこともある）。Enter を押す前に**必ず撮って Kimi にフォーカスを聞く**必要がある。

## 5. 仮想ディスク

```
$ du -h scratchpad/v4f-install2-nvme.img
3.6G	scratchpad/v4f-install2-nvme.img
$ ls -lsh
7598848 -rw-r--r--  1 yuki  wheel    64G Nov 19 16:57 v4f-install2-nvme.img
```

- 本体は APFS なので**スパースに作れた**（作成直後 `du` は 0B、`ls -ls` も 0 ブロック）。
- 2 回目の実行（24% まで）でゲストが書いたのは **3.6 GiB**。1 回目（1% で BSOD）のあとは 906 MiB だった。
- 前回（exFAT 上）は `truncate` が実体 64 GiB を確保したが、今回はその問題は無い。

## 6. 結論

1. **3%（実際は 1%〜24%）の再起動の正体は BSOD だった。** 停止コードは
   **`DPC_WATCHDOG_VIOLATION (0x133)`**。2 回の独立した実行で同じコードを画面から確認した。
   前回のノートの「BSOD を撮り逃した可能性が高い」は当たり。
2. **失敗したドライバーの名前は画面に出ていない。** `What failed:` の行も QR コードも無い。
   0x133 は「DPC が 2 秒以上走り続けた」という**時間**の違反なので、画面からドライバーを特定できないのは
   0x133 の性質どおり。特定するにはダンプ（`C:\Windows\Minidump`）か、`setupact.log` が要る。
3. **リセットを出したのは vCPU 0 で、コードの同じ場所から**（2 回で `…d1804` が一致）。
   4 つの vCPU はどれも Windows カーネルのアドレスに居り、ファームウェアには戻っていない。
   ＝ リセットは**ゲストの Windows がわざと出した**もので、VMM の不具合ではない。
4. **進捗は 24% まで進んだ。** 前回の 3% より先へ行ったので、ディスクの作成・ESP・NTFS・
   ファイルのコピーは**少なくとも 24% までは正常に動いている**。0x133 はその途中で起きる。
5. **前回の「3% で止まった」は 2 つの現象が混ざっていた。** ゲストの BSOD → 自動再起動 →
   再起動後のファームウェアが `BdsDxe:` に行かない（前回 §5.4）、の 2 段。
   今回は BSOD の画面を撮ったところで VMM を止めたので、**その後段は再現していない**。

## 7. 次の一手

1. **0x133 の原因をドライバーまで詰める。** BSOD の画面には出ないので、
   ダンプかログが要る。`--nvme` のイメージを読み取り専用で解析して
   `Windows\System32\config\SYSTEM`（または `Windows\Panther\setupact.log` /
   `setuperr.log`）が取れるか見る。24% まで行ったので、前回（3%）より中身がある可能性が高い。
2. **同じフックで `SYSTEM_OFF` も撮れる**（実装済み、今回は発火せず）。BSOD のあと
   `SYSTEM_OFF` に変わる版が出たら、それも同じ手で撮れる。
3. **`DPC_WATCHDOG_VIOLATION` は「遅いデバイス」を疑う。** この VMM の NVMe / xHCI は
   MSI-X で、ログに `nvme MSI: address=0x8020040 data(=INTID)=84` が並ぶ。
   DPC が 2 秒を超えるのは**割り込みが返らない**ときなので、
   `--verbose` 相当の MMIO 統計で NVMe の BAR と xHCI の BAR のどちらが叩かれているかを見る。
4. 進捗を 24% より先へ進めたいなら、**同じ手順をそのまま繰り返す**（今回は 2 回で 2 回とも同じ
   コードで落ちたので、再現性は高い）。1 回あたり 20〜25 分。

## 8. 成果物

- この文書: `scratchpad/v4f-install2-draft.md`
- 実行スクリプト: `scratchpad/v4f-install3b-freeze.sh`（フック付き）、`v4f-install3b-start.sh`、
  `shoot3.sh`（SIGUSR1 + md5 で重複を捨てる）、`periodic4.sh`（15 秒ごとの撮影ループ）
- ログ: `scratchpad/v4f-install2-w4run.log`（2 回目のフル、1374.08 s）、
  `scratchpad/v4f-install2-fail.log`（末尾 60 行、`\0` 除去済み）
- 画面: `scratchpad/v4f-install2-shots/`（52 枚、`01-163438` 〜 `52-165722`）
  - **`52-165722.png` が BSOD**（`v4f-install2-bsod.png` にも複製）
  - 1 回目の BSOD は `v4f-install2-bsod-run1.png`
- 仮想ディスク: `scratchpad/v4f-install2-nvme.img`（64 GiB スパース、実体 3.6 GiB）

## 完了報告

### どこまで進んだか

**Windows 11 Pro のインストールが 24% まで進み、ゲストが BSOD を出して自動再起動しようとした
瞬間を捕まえた。停止コードは `DPC_WATCHDOG_VIOLATION (0x133)`。**

最後の画面（`v4f-install2-bsod.png`）と Kimi の読み:

```
Your device ran into a problem and needs to restart.
We'll restart for you.

Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

Kimi「A Windows **Stop Error screen** (commonly known as the Blue Screen of Death / BSOD),
displaying the stop code **DPC_WATCHDOG_VIOLATION (0x133)**.」
追加で確認: `What failed:` の行 **無し**、ドライバー名（`.sys`/`.exe`）**無し**、QR コード **無し**、絵文字 **無し**、背景は黒。

**2 回の独立した実行で同じ停止コード**（1 回目は 1% の 33 秒後、2 回目は 24% の直後）。

### 全 vCPU の PC と ESR（2 回目、リセットの瞬間）

```
vCPU 0: pc=0xfffff803aa4d1804 esr=0xf200f002 spsr=0x600000c4 elr=0xfffff803a4c0140c
vCPU 1: pc=0xfffff803a4f07574 esr=0x5600005b spsr=0x60000144 elr=0xfffff803a4f0b680
vCPU 2: pc=0xfffff803a4f07574 esr=0x5600103d spsr=0x60000144 elr=0xfffff8023ee228c8
vCPU 3: pc=0xfffff803a4f07574 esr=0x56001004 spsr=0x60000144 elr=0xfffff803a4f0b578
```

1 回目（リセット元の PC の下位 3 ニブルが一致）:

```
vCPU 0: pc=0xfffff800e7cd1804 esr=0xf200f002 spsr=0x600000c4 elr=0xfffff800e240140c
vCPU 1〜3: pc=0xfffff800e2707574 esr=0x5600xxxx
```

リセットを出したのは **vCPU 0**（`PSCI SYSTEM_RESET at pc=…d1804`）。4 つとも Windows カーネルの
アドレスに居り、ファームウェアには戻っていない。

### 通った画面の一覧と時刻（2 回目、16:34:28 開始）

| 時刻 | 画面 | 結果 |
| --- | --- | --- |
| 16:34:53 | `言語設定を選択` | Shift+F10 ×3 |
| 16:35:40 | `管理者: X:\windows\system32\cmd.exe` | `reg add` ×3 |
| 16:36:34 | `この操作を正しく終了しました。` **3 回** | LabConfig OK |
| 16:37:06 | 言語設定に戻る | 次へ |
| 16:37:29 | `キーボード設定を選択` | 次へ |
| 16:37:29 | `セットアップ オプションの選択` | 同意にチェック |
| 16:37:58 | 同意 **☑** | （誤ってサポート リンクを開く → 閉じる） |
| 16:40:35 | `サポート リンク`（`SetupFaq` / `SetupLegal`） | Esc で閉じる |
| 16:42:27 | `キーボード設定を選択` | 次へ |
| 16:43:00 | `セットアップ オプションの選択`（同意が戻っていた） | Tab ×4 |
| 16:47:39 | `プロダクト キーを入力してください` | `プロダクト キーがありません` |
| 16:48:44 | エディション（Home 選択） | ↓ ×2 |
| 16:49:28 | **Windows 11 Pro** | Enter |
| 16:50:02 | `適用される通知とライセンス条項`（`同意する(A)`） | Enter |
| 16:51:29 | インストール場所／**`ディスク 0 の未割り当て領域 64.0 GB`** | Enter |
| 16:52:26 | `インストール準備完了`（`✔ Windows 11 Pro` / `インストール(I)`） | Enter |
| 16:53:29 | `Windows 11 をインストールしています` **7%** | — |
| 16:55:02 | **17%** | — |
| 16:56:51 / 16:57:06 | **24%** | — |
| **16:57:22** | **BSOD `DPC_WATCHDOG_VIOLATION (0x133)`** | フックが VMM を停止 |

### ログの要点

`[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff803aa4d1804 (resetting)` → フックが停止。
`[v2] stopped after 1374.08 s: data aborts=628442 hvc=33 sysreg traps=7 vtimer=0 wfi/wfe=0`。
リセット前に `unhandled MMIO` も `unexpected exit` も無し。VMM は落ちていない（正常終了）。
末尾は `scratchpad/v4f-install2-fail.log`（60 行）。

### 仮想ディスクの使用量

```
$ du -h scratchpad/v4f-install2-nvme.img
3.6G	scratchpad/v4f-install2-nvme.img
```

見かけ 64 GiB、実体 3.6 GiB（APFS 上なのでスパースに作れた。作成直後は 0B）。
24% までの書き込みで 2 回目の実行のあと 3.6 GiB（1 回目の 1% 時点は 906 MiB）。

### コードと git

**`git diff` は空。** `git status --short` は既存の `?? ../../external` のみ。
一時の観測用の変更（`// TEMPORARY`、`VMM_FREEZE_ON_RESET`、`VMM_FREEZE_AFTER_SECONDS`、
`noteBarrierRegisters`、`barrierReport`）は**すべて削除**し、`grep -c TEMPORARY` は 0。
add / commit / stash / checkout / reset はしていない（`git checkout -- Sources/vmm/main.swift` で
自分の一時変更だけを戻した）。削除後に `swift build` が `Build complete!`。

### プロセス

自分が起動した VMM は**すべて止まっている**（PID で kill。`pkill -f` / `pgrep -f` は使っていない）。
補助プロセス（FIFO の書き込み側、キーのループ、15 秒の撮影ループ）も PID で止めた。
`ps` で `wt-win2` の `vmm` が 0 件であることを確認済み。
（別の作業者の `v4f-reset11` の VMM（PID 61627）と `sleep`（61625）が動いているが、
**私が起動したものではないので触っていない**。）

### ISO と ExtendSSD-W

ISO は**読み取り専用で開いただけ**（ログに `read-only`）。コピー・移動・変更はしていない。
今回は ExtendSSD-W に**何も書いていない**（仮想ディスクは本体の scratchpad に置いた）。
