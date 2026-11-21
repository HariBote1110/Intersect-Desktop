# V4f 作業 P: 割り込みの取りこぼしの修正（841441b）を入れた VMM で Windows 11 のインストールが最後まで進むか

作業ディレクトリ: `scratchpad/wt-win2/vmm_research/tools/vmm`（HEAD `841441b`、main と同じ内容）
観測日: 2026-11-22（JST 04:39:59 起動 〜 04:55:38 停止）
関連: `v4f-install5-draft.md`（c69677a は言語設定の手前で止まっていた）、`v4f-install4.md`（6b2f70e でも 0x133）、`v4f-lostcsw.md`

## 0. 結論

**0x133（DPC_WATCHDOG_VIOLATION）は出なかった。** 1〜28% の範囲を含めて 0 回の BSOD。
インストールは 77% まで進み、ゲストが 2 回再起動した。その後 Windows の起動を経て、
**OOBE の最初の画面（国または地域の選択）に到達した。** OOBE は進めず、そこで VMM を止めた。

- 到達した最大の %: **77%**（「Windows 11 をインストールしています」画面、Setup の表示）
- 停止コード: **なし**（BSOD は一度も出ていない）
- 再起動: **2 回**（ログ `warm reset #1` / `#2`。どちらも `PSCI SYSTEM_RESET`）
- 再起動の後は NVMe から Windows Boot Manager が直接起動した（CD の「Press any key」は出ず、キーは一度も送っていない）
- 仮想ディスクの使用量: `du -h` で **14G**（見かけは 64G、作成直後は 0B だった）
- `git status --short`（worktree）: `?? vmm_research/external`（作業前から存在。変更なし）

**注意（観測の欠け）**: 77% のあと 100% の画面は撮れていない。reset #1 と #2 の間、および #2 の後に
Setup の 100% の表示を見ていない。2 回目の再起動が Setup の完了後の再起動かどうかは、この記録からは断定できない。
撮影は 04:50:35（77%）→ 04:50:56（reset #1 の後の画面）→ 04:53:08（Windows の起動スピナー）→ 04:55:18（OOBE）の間隔で、途中は約 2 分間隔の空白がある。

## 1. 環境

- VMM: `swift build` → `Build complete! (5.70s)`（HEAD 841441b、コード変更なし）
- 起動引数: `run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme scratchpad/v4f-install6-nvme.img --usb-cdrom <ISO> --usb-input --screenshot <png>`
- 仮想ディスク: `scratchpad/v4f-install6-nvme.img`（`truncate -s 64g`、新規。ISO の読み取りのみ。ExtendSSD-W には書いていない）
- 変数ファイル: `scratchpad/v4f-install6-vars.fd`（新規）
- ISO: 読み取り専用で開いただけ
- 起動: `os.setsid()` + `start_new_session=True` で切り離し。FIFO に常時書き込み側を 1 本
- 画面の読み: **Kimi は使わず、PNG を Read で自分で見て読んだ**（指示の上書きどおり）。読めなかったものは「読めない」と書いた
- VMM の PID: 74068（`run-firmware.sh` が exec した vmm。停止は PID へ SIGTERM）

## 2. 画面ごとの時刻と読みの要点

| 時刻 | 画面（自分で読んだ要点） | 送ったキー |
| --- | --- | --- |
| 04:39:59 | 起動（PID 74068） | CR を 0.5 秒おきに 45 秒（cdboot 用） |
| 04:40:11 | 真っ黒 | — |
| 04:40:21 | TianoCore ロゴ | CR |
| 04:40:27 | 一様な濃い藍色の画面（文字なし。Setup の窓はまだ描かれていない） | — |
| 04:40:39 | `言語設定を選択`（日本語 (日本) ×2、次へ(N) フォーカス） | — |
| 04:40:50 | Shift+F10 を 3 回 | Shift+F10 ×3 |
| 04:41:04 | cmd が 2 枚（`X:\sources>`） | — |
| 04:41:24 | `reg add` ×3 の 3 行すべて `この操作を正しく終了しました。` | reg add BypassTPMCheck / BypassSecureBootCheck / BypassRAMCheck |
| 04:41:45 | cmd が閉じ、`言語設定を選択` に戻る | exit ×3 |
| 04:41:58 | `キーボード設定を選択`（Microsoft IME、PC/AT 101/102） | Enter |
| 04:42:14 | `セットアップ オプションの選択`（Windows 11 のインストール） | Enter |
| 04:42:25 | 同意のチェックが入った | Tab、Space |
| 04:42:51 | 次へ(N) にフォーカス | Tab ×3 |
| 04:43:08 | `プロダクト キーを入力してください`（空） | Enter（次へ） |
| 04:43:34 | `イメージの選択`（Home が選ばれている） | Tab 等でフォーカス移動 |
| 04:44:01 | `Windows 11 Pro` を選択 | Shift+Tab、↓ |
| 04:44:33 | `適用される通知とライセンス条項`（同意する(A) フォーカス） | Enter（次へ） |
| 04:44:51 | `Windows 11 をインストールする場所の選択`（ディスク 0 の未割り当て領域 64.0 GB が選択） | Enter（同意） |
| 04:45:54 | `インストール準備完了`（Windows 11 Pro をインストール、何も引き継がない。インストール(I) フォーカス） | Tab ×4 → Enter |
| 04:46:25 | `Windows 11 をインストールしています` 13% | Enter（インストール） |
| 04:46:36 | 17% | — |
| 04:46:43 | 20% | — |
| 04:47:03 | 24% | — |
| 04:47:10 | 26% | — |
| 04:47:21 | 29% | — |
| 04:47:32 | 30% | — |
| 04:47:39 | 32% | — |
| 04:47:46 | 35% | — |
| 04:47:54 | 36% | — |
| 04:48:01 | 38% | — |
| 04:48:08 | 39% | — |
| 04:48:15 | 41% | — |
| 04:48:23 | 44% | — |
| 04:48:30 | 45% | — |
| 04:48:37 | 47% | — |
| 04:48:44 | 48% | — |
| 04:48:51 | 49% | — |
| 04:48:58 | 50% | — |
| 04:49:12 | 51% | — |
| 04:49:19 | 52% | — |
| 04:49:25 | 53% | — |
| 04:49:38 | 54% | — |
| 04:49:45 | 55% | — |
| 04:49:52 | 57% | — |
| 04:49:59 | 75%（57% から一気に跳んだ） | — |
| 04:50:06 | 77% | — |
| 04:50:13〜04:50:35 | 77%（5 枚とも 77% のまま。スピナーだけ動いた） | — |
| 04:50:4x | **reset #1**（ログ行 176〜177。`PSCI SYSTEM_RESET`、`[v4e] warm reset #1`） | — |
| 04:50:56 | 再起動後のファームウェア。`BdsDxe: loading/starting Boot0004 "Windows Boot Manager" from HD(1,GPT,...)/\EFI\Microsoft\Boot\bootmgfw.efi`（TianoCore ロゴとスピナー、`Start boot option`） | — |
| 04:52 ごろ | **reset #2**（ログ行 189〜190。`[v4e] warm reset #2`）。その後 Boot0004 を再び起動 | — |
| 04:53:08 | 黒背景に白いスピナーと `お待ちください...` | — |
| 04:55:18 | **OOBE の最初の画面**: `国または地域を選択してください`（日本 が選ばれている、はい ボタン） | — |
| 04:55:38 | VMM を停止（SIGTERM、PID 74068） | — |

## 3. 再起動のあとの様子

- reset #1 のあと、ファームウェアは **NVMe の `Windows Boot Manager` を直接起動した**。CD の `Press any key` は出ていない（ログに `Press any key` の行は無い）。
- reset #2 のあとも同じ。キーは送っていない（指示どおり）。
- `Start boot option` の画面で 10 分以上止まることは無かった（reset #1 から OOBE の画面まで約 4 分）。
- 前回（`v4f-install.md` §4、3% での再起動後に約 30 分止まった）とは違い、今回は NVMe からそのまま起動した。

## 4. ログの要点

- `[v2] stopped after 926.14 s: data aborts=1983600 hvc=97 sysreg traps=21 vtimer=0 wfi/wfe=0`
- `variable store: 248 commits (3 erases), 817792 bytes written`
- `unhandled`・`unexpected`・`panic`・`bugcheck`・`0x133` の行は **無し**。
- `Event Ring Full` の行は無い。ただし前回までと同じく、xHCI の Event Ring Full はログに出力されない作りなので、**「起きなかった」とは言えない**（`v4f-install4.md` §6 と同じ制約）。
- 停止時の集計で vCPU 1〜3 の `last=CANCELED`、`vtimer=0`、`wfi/wfe=0` は、前回の c69677a / 6b2f70e の記録と同じ形。

## 5. 仮想ディスクの使用量

```
$ du -h v4f-install6-nvme.img
14G	v4f-install6-nvme.img
$ ls -l v4f-install6-nvme.img
68719476736 bytes（64 GiB の見かけ）
```

作成直後は `du` 0B（sparse）。インストールで約 14 GiB が実体になった。
前回（c69677a の回）は 16 KiB のままで、インストールが始まっていなかった。今回はそれに比べて大きく書かれている。

## 6. わかったこと

1. **c69677a の回帰（言語設定の手前で止まる）は、841441b では起きない。** 言語設定 → インストール → 77% → 再起動 → OOBE まで進んだ。
2. **0x133 は今回は出なかった。** 1〜28% を通過し、77% まで進んだ。前回（6b2f70e）は 10% 台で 0x133 になっていた。
   ただし 1 回の観測。同じ条件での反復は行っていない。
3. 2 回の再起動は、Setup の途中と完了後のどちらか（断定できない。100% の画面を撮っていない）。
4. 残りの未確認: 77% 以降の進み（100% の表示）、OOBE の先（OOBE 自体は指示により進めていない）。

## 7. 成果物

- スクリプト: `v4f-install6-start.sh` / `v4f-install6-shoot.sh` / `v4f-install6-send.sh` / `v4f-install6-watch.sh`
- ログ: `v4f-install6.log`（全 203 行）
- 画面: `v4f-install6-shot-01-t01.png` 〜 `v4f-install6-shot-62-t63.png`（62 枚。主な画面は `-shot-04-t04.png`（言語）、`-shot-13-t13-pk.png`（プロダクト キー）、`-shot-16-t16-pro.png`（Pro 選択）、`-shot-21-t21-type.png`（場所の選択）、`-shot-25-t25-install-start.png`（準備完了）、`-shot-26-t26-inst.png`（13%）、`-shot-53-t53-prog.png`（75%）、`-shot-59-t59-reset.png`（reset 後）、`-shot-62-t63.png`（OOBE の最初の画面））
- ディスク: `v4f-install6-nvme.img`（14G）
- 変数: `v4f-install6-vars.fd`
- 失敗ログ: 無し（BSOD が出なかったため `v4f-install6-fail.log` は作っていない）

## 追記（依頼側の確認）

- 最後の画面（v4f-install6-shot-62-t63.png）は、Qwen 3.8 27B に別に読ませても「国または地域を選択してください」（日本、はい）の OOBE の画面だった。Haiku の読みと一致する。
- ログでも、Setup の中からのリセット（warm reset #1）のあと Boot0004「Windows Boot Manager」を NVMe から起動し、もう 1 回のリセット（#2）のあとも同じく NVMe から起動している。CD-ROM からの起動はしていない。
- **Secant Engine で Windows 11 arm64 のインストールが最後まで通り、OOBE に到達した初めての実行。** 決め手は 841441b（MSI-X の IP の自動クリアと、EHB を消したとき未読が残れば再通知する修正）。それまでは毎回 1〜28% で 0x133 だった。
- 1 回だけの結果なので、再現性は未確認。
