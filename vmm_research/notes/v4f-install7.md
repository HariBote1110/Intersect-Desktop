# V4f 作業 Q: 割り込みの取りこぼしの修正（841441b、作り直し版）を入れた VMM で Windows 11 のインストールが最後まで進むか（2 回目の観測）

作業ディレクトリ: `scratchpad/wt-win2/vmm_research/tools/vmm`（HEAD `841441b`、コード変更なし）
観測: 2026-11-22 05:24:59 起動 〜 06:17:04 停止（VMM の稼働 3118.85 s）
関連: `v4f-install6-draft.md`（作業 P、同じ VMM で OOBE 到達）、`v4f-install5-draft.md`（c69677a の回帰）、`v4f-install4.md`（6b2f70e でも 0x133）

## 0. 結論（先に）

**今回も 0x133（DPC_WATCHDOG_VIOLATION）は出なかった。** 停止コードの画面は一度も出ていない。
インストールは最後まで進み、2 回の再起動のあと **OOBE の最初の画面「国または地域を選択してください」** に到達した。OOBE は進めず、そこで VMM を止めた。

- 到達した最大の %: **88%**（Qwen の読み、1 枚のみ。06:07:49 の画面。100% の画面は撮れていない）
- 停止コード: **なし**（撮ったすべての画面で BSOD は無し。ただし 06:02:40 〜 06:06:06 の間は画面を撮れていない。§5 参照）
- 再起動: **2 回**（ログ `warm reset #1` / `#2`。どちらも `PSCI SYSTEM_RESET`）
- 再起動のあと: #1 のあとは NVMe の Windows Boot Manager が直接起動（`Press any key` は出ず、キーは送っていない）。#2 のあとは「お待ちください」→ Windows のロゴ → OOBE。
- 仮想ディスクの使用量: `du -h` で **15G**（見かけ 64G）
- `git status --short`（worktree `wt-win2/vmm_research`）: `?? external`（作業前から存在。変更なし）。HEAD は `841441b`

## 1. 環境

- `swift build`（wt-win2）: `Build complete! (7.31s)`
- 起動引数: `run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme scratchpad/v4f-install7-nvme.img --usb-cdrom <ISO 読み取りのみ> --usb-input --screenshot scratchpad/v4f-install7.png`
- 仮想ディスク: `v4f-install7-nvme.img`（`truncate -s 64g`、新規）。変数: `v4f-install7-vars.fd`（新規、786432 バイト）
- 画面の読み: **すべて Qwen（logfare/qwen-3.8-27b）の答えだけを根拠にした**（前回ノートは PNG を自分で読んだ記載があったが、今回はそうしていない）
- 起動スクリプト: `v4f-install7-start.sh`（前回の install6 から名前を変えたもの）、キー送り `v4f-install7-send.sh`、撮影 `v4f-install7-shoot.sh`、画面読み `v4f-install7-look.sh` / `v4f-install7-prog.sh`、連続撮影 `v4f-install7-watch.sh`
- 前回のディスク `v4f-install6-nvme.img` と変数 `v4f-install6-vars.fd` には触れていない

### 起動の失敗（記録）
- 05:23:05 の最初の起動（PID 84323）は、ビルドの後に VMM の出力が出ないまま消えた（ログは `Build complete!` で終わる。`vars` も作られていない）。原因は特定していない。Bash の呼び出しが終わった直後だった可能性がある。
- 05:24:59 に同じスクリプトで起動し直した（PID 84769）。こちらは最後まで動いた。
- 途中で、VMM の起動確認のため 25 秒だけ別の VMM（PID 84584）を同じ NVMe 画像で動かした（`NVMe Not Found` で起動。すぐに SIGTERM で停止し、その変数ファイルは削除）。

## 2. 画面ごとの時刻と Qwen の読みの要点

| 時刻 | 画面（Qwen の読みの要点） | 送ったキー |
| --- | --- | --- |
| 05:24:59 | 起動（PID 84769）。cdboot 用に CR を 45 秒 | CR ×90（0.5 秒おき） |
| 05:26:17 | `言語設定を選択`（日本語 (日本) ×2、次へ(N) フォーカス） | — |
| 05:28:20 | cmd が 2 枚（`X:\sources>`） | Shift+F10 ×3（3 秒おき） |
| 05:28:49 | `reg add` 3 行すべて `この操作を正しく終了しました。` | reg add BypassTPMCheck / BypassSecureBootCheck / BypassRAMCheck |
| 05:30:51 | cmd は残っていない。`言語設定を選択` に戻った | exit ×3 |
| 05:31:12 | `キーボード設定を選択`（Microsoft IME、PC/AT 101/102） | Enter |
| 05:31:36 | `セットアップ オプションの選択`（Windows 11 のインストール、同意 ☐） | Enter |
| 05:33:18 | 同意が ☑。次へ(N) は Qwen では灰色 | Tab → Space |
| 05:34:27 〜 05:36:02 | フォーカスが 詳細 → 戻る → 次へ と進むのを Qwen で確認（Tab の順序が画面ごとに一定しない） | Tab ×3 |
| 05:37:07 | `プロダクト キーを入力してください`（空） | Tab（フォーカス移動）、Shift+Tab、Tab、Enter（プロダクト キーがありません） |
| 05:39:55 | `イメージの選択`（Windows 11 Home が選択） | ↓ で Home のまま（フォーカスが違った） |
| 05:51:43 | `イメージの選択`、**Windows 11 Pro** が選択（Qwen） | Shift+Tab ×3、↓（Pro に変わった） |
| 05:53:07 | `適用される通知とライセンス条項`（同意する(A) にフォーカス） | Enter（次へ） |
| 05:53:20 | `Windows 11 をインストールする場所の選択`（ディスク 0 の未割り当て領域 64.0 GB 選択） | — |
| 05:55 〜 05:59 | Enter で `法的情報のリンク`（`リンクを開けません`）の画面が出た（フォーカスが 法的事項 のリンクにあった）。Esc で閉じた | Enter ×2、Esc |
| 06:01:51 | `インストール準備完了`（Windows 11 Pro、何も引き継がない。インストール(I) にフォーカス） | Tab → Enter（次へ） |
| 06:02:40 | `Windows 11 をインストールしています` 15% | Enter（インストール） |
| 06:02:40 〜 06:06:06 | **画面は撮れていない**（watch が動いていなかった。§5） | — |
| 06:06:06 | 黒背景、TianoCore、`Start boot option`。ログには `BdsDxe: Boot0004 "Windows Boot Manager"` | — |
| 06:07:19 | `インストール中 42%`（黒、白いスピナー） | — |
| 06:07:25 | 同上（42%） | — |
| 06:07:37 | `Start boot option`（TianoCore）。reset #2 のあと | — |
| 06:07:49 | `インストール中 88%`（スピナー） | — |
| 06:08:01 | `お待ちください…`（スピナー、ロゴなし） | — |
| 06:08:14 | 白背景に小さい Windows のロゴ | — |
| 06:08:22 | **OOBE の最初の画面**: `国または地域を選択してください`（日本 が選ばれている、はい ボタン）。以後 6 分間この画面で変わらなかった（md5 同一、06:17:04 に撮影） | — |
| 06:10:42 | 同じ画面（Qwen で確認） | — |
| 06:17:04 | 停止前の撮影（同じ画面） | — |
| 06:17:10 | VMM を停止（SIGTERM、PID 84769） | — |

## 3. 再起動のあとの様子

- reset #1（ログ `[v4e] warm reset #1`）のあと、ファームウェアは `BdsDxe: loading Boot0004 "Windows Boot Manager" from HD(1,GPT,...)\EFI\Microsoft\Boot\bootmgfw.efi` を直接起動した。`Press any key` は出ていない。キーは一度も送っていない。
- reset #1 の直前の % は撮れていない。reset #1 のあとの最初の Setup の画面は 42%（06:07:19）。
- reset #2（ログ `[v4e] warm reset #2`）は 88% の直前ではなく、42% と 88% の間（06:07:25 〜 06:07:37 の間）に起きた。ファームウェアの `Start boot option` のあと、Setup は 88% で再開した（Qwen の読み）。
- reset #2 のあと、「お待ちください…」→ Windows のロゴ → OOBE の順。10 分以上止まることは無かった（reset #2 から OOBE まで約 1 分）。
- 前回（作業 P）との違い: 前回は 77% で reset #1、その後 OOBE まで約 9 分。今回は reset #1 の直前が撮れていないため、前回と同じ位置の比較はできない。

## 4. 前回（作業 P、v4f-install6-draft.md）との比較

| 項目 | 前回（作業 P） | 今回（作業 Q） |
| --- | --- | --- |
| VMM | 841441b（同じ） | 841441b（同じ） |
| 仮想ディスク | 新規 64G | 新規 64G |
| 起動 | 04:39:59 | 05:24:59（最初の 05:23:05 は消えた。§1） |
| 言語設定の画面 | 04:40:39（起動から約 40 秒） | 05:26:17（起動から約 80 秒。Qwen の確認が遅れた） |
| インストール開始（13〜15%） | 04:46:25 | 06:02:40（Setup の画面の操作に約 35 分。Qwen の応答が遅かった） |
| 最大の % | 77% | 88%（1 枚の読み） |
| 0x133 | 無し | 無し（撮った範囲では） |
| 再起動の回数 | 2 回 | 2 回 |
| reset #1 の位置 | 77% | 不明（撮れていない。42% の前） |
| OOBE 到達 | 04:55:18（インストール開始から約 9 分） | 06:08:22（インストール開始から約 6 分） |
| 仮想ディスク使用量 | 14G | 15G |
| VMM の稼働時間 | 926 s | 3118.85 s |
| 停止（OOBE で） | 04:55:38 | 06:17:10 |
| ログの `variable store` | 248 commits (3 erases), 817792 bytes | 同じ（248 commits、3 erases、817792 bytes） |

## 5. 観測の欠け（正直に）

1. **06:02:40 〜 06:06:06 の画面が無い。** 連続撮影の `v4f-install7-watch.sh` が最初の起動の後で止まっていた（再起動のあとに気づいた）。その間に reset #1 が起きた。BSOD の画面が出たかどうかは、この画面の記録からは断定できない。ログに `0x133` 等の行は無い。
2. 42% の画面以降は連続撮影（06:07:17 〜 06:08:22、17 枚の異なる画面）で追えている。その間に BSOD は無かった。
3. 88% は Qwen が 1 枚から読んだ数字。その後 100% の画面は撮れていない。
4. Qwen の画面の読みに誤りが混じっていた例: 「同意にチェックが入った」の後、次へ が灰色と読まれた。Tab の先が「次へ」と読まれたのに Enter で `法的情報のリンク` が開いた（フォーカスは法的事項のリンクだった）。読みは毎回の操作の前に確かめたが、フォーカスの読みはずれることがある。

## 6. ログの要点

- `[v2] stopped after 3118.85 s: data aborts=2070478 hvc=97 sysreg traps=21 vtimer=0 wfi/wfe=0`
- `variable store: 248 commits (3 erases), 817792 bytes written`
- `unhandled` / `unexpected` / `panic` / `bugcheck` / `0x133` / `Event Ring` の行は **無し**。
- `PSCI SYSTEM_RESET`（reset #1 は vCPU 1、pc=0xfffff803f01d1804。reset #2 は vCPU 3、pc=0xfffff80171951804）。どちらも Windows のカーネルのアドレス。
- xHCI の行は起動時の 1 行のみ（`PCI slot 3, one 16384 byte BAR, MSI-X (expected vector 1, INTID 81)`）。`Event Ring Full` は出力されない作り（`v4f-install4.md` §6 と同じ制約）なので、起きなかったとは言えない。

## 7. 仮想ディスクとホスト

- `du -h v4f-install7-nvme.img` → **15G**（見かけ 64G）。`v4f-install7-vars.fd` は 786432 バイト
- `df -h /`: 開始前（05:21）は Avail 64Gi、終了後（06:17）は Avail 49Gi（Used 15Gi → 中間で増えた分はイメージの 15G）
- ExtendSSD-W へは読み取りのみ。書き込み・コピーは無し

## 8. 成果物（scratchpad の中）

- 画面: `v4f-install7-shot-01-boot1.png` 〜 `v4f-install7-shot-38-*.png`（主な画面は `-shot-03-cmd1.png`（cmd）、`-shot-07-setupopt.png`（セットアップ オプション）、`-shot-13-productkey.png`（プロダクト キー）、`-shot-23-pro6.png`（Pro 選択）、`-shot-27-disknext.png`（ディスク）、`-shot-35-p1.png`（reset #1 のあと）、`-shot-36-p2.png`（42%）、`-shot-37-p3.png`（OOBE））
- 連続撮影: `v4f-install7-w001.png` 〜 `v4f-install7-w017.png`（`v4f-install7-watch.log` に時刻と md5）。w009 が 88%、w017 が OOBE
- ログ: `v4f-install7.log`（VMM の全出力）
- 失敗ログ: 無し（BSOD が出なかったため作っていない）

## 追記（依頼側の確認）

- ログ（v4f-install7.log）で確認した:
  - warm reset #1・#2 のどちらのあとも、Boot0004「Windows Boot Manager」を NVMe（HD(1,GPT,…)）から起動している。
  - bugcheck、0x133、panic の行は 0 件。Event Ring Full も 0 件。
- 841441b で、インストールが最後まで通り OOBE に着いたのは 2 回のうち 2 回。再現した。
- 841441b のコードは、Qwen 3.8 27B のレビュー（r-imanip3）の判定も ship だった:
  - 取りこぼし・割り込みの連発・線が上がったままの経路は無い。
  - Red のテストは、修正の前のコードに当てると 9 件が失敗する。
  - 細かい指摘が 2 つある:
    - HCRST で EHB を 0 にしている。仕様 §5.4.1 では ERDP はリセットで変わらないが、0 の向きは安全。理由をコメントに残す。
    - MSI-X のマスク中に保留したメッセージが HCRST のあとも残る。マスクを外したとき、空のリングに 1 回余分な割り込みが出るだけ。
