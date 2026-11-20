# V4f 作業 K: 書き換え中の TRB の読み直し（6b2f70e）を入れた VMM で Windows 11 のインストールが最後まで進むか

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `6b2f70e`）
観測日: 2026-11-20 10:12〜10:46（JST）
関連: `v4f-install3.md`（イベントリング修正 4cd7647 でも 0x133）、`v4f-install2.md`、
`v4f-reset.md`（キー送り 60 秒の落とし穴、cdboot の「Press any key」）

## 0. 結論

**書き換え中の TRB の読み直し（6b2f70e）を入れても `DPC_WATCHDOG_VIOLATION (0x133)` は出る。
インストールは最後まで進まなかった。OOBE には到達していない。**

- インストール開始（10:44:11、9%）→ **10:46:21 に 0x133**。表示は 10% のまま。
- BSOD の画面は**前回までと 1 ピクセルも違わない**（md5 `8690b229844e8bc8839acc37bf6e8b11`。
  `v4f-install3b-w037.png` / `v4f-install3e-w042.png` / `v4f-install2-bsod.png` と同一）。
- リセット PC も同じ下位ニブル `…d1804`（`0xfffff802e40d1804`）。
- 到達した最大 % は **10%**。前回の最良 28% より低いが、同じバイナリで 6% / 10% も出ているので
  ばらつきの範囲と読む。

## 1. 環境

- VMM: `scratchpad/wt-win/vmm_research/tools/vmm`、HEAD `6b2f70e`。`swift build` → `Build complete! 0.17s`。
  `git status --short` は `?? vmm_research/external` のみ（ビルド前から在る未追跡物。触っていない）。
- 起動引数: `run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <img> --usb-cdrom <ISO> --usb-input --screenshot <png>`
- 仮想ディスク: `v4f-install4-nvme.img`（`truncate -s 64g`、APFS スパース、作成直後 `du` 0B）
- 変数ファイル: 新規 `v4f-install4-vars.fd`
- ISO: 読み取り専用で開いただけ（ExtendSSD-W には何も書いていない）
- デタッチ起動（`os.setsid()` + `start_new_session=True`）、FIFO に常時オープンの書き込み側 1 本
- **コード変更なし。一時の観測用の変更もなし。`VMM_FREEZE_ON_RESET` は使っていない。**
- 画面の読み: すべて `opencode run --archived -m logfare/kimi-k2.7-code … --file <png>` の答えのみ

## 2. 画面ごとの時刻と Kimi の読み

| 時刻 | 画面（Kimi の読みの要点） | 送ったキー |
| --- | --- | --- |
| 10:15:05 | `言語設定を選択`、日本語 (日本)、フォーカス `次へ(N)` | Shift+F10 ×3 |
| 10:15:34 | `管理者: X:\windows\system32\cmd.exe`、`X:\sources>`、cmd **2 枚** | `reg add` ×3 |
| 10:17:25 | 3 行とも `この操作を正しく終了しました。`（エラーなし） | `exit` ×3 |
| 10:18:06 | 言語設定に戻る（md5 が 10:15:05 と同一） | 次へ |
| 10:20:39 | `キーボード設定を選択`、フォーカス `次へ(N)` | 次へ |
| 10:23:21 | `セットアップ オプションの選択`、同意 **☐**、フォーカスは「Windows 11 のインストール」 | Shift+Tab ×5 → Space → Tab ×5 |
| 10:23:50 | 同意 **☑**、フォーカス `次へ(N)` | Enter |
| 10:28:13 | `プロダクト キーを入力してください`、入力欄にフォーカス | Tab → Enter |
| 10:28:50 | `イメージの選択`／**Windows 11 Home** が選択 | ↓ ×2 |
| 10:30:19 | **Windows 11 Pro** が選択 | Enter |
| 10:30:47 | `適用される通知とライセンス条項`、フォーカス `同意する(A)` | Enter |
| 10:37:07 | `Windows 11 をインストールする場所の選択`／`ディスク 0 の未割り当て領域 64.0 GB` が選択 | Enter |
| 10:37:37 | `インストール準備完了`／`Windows 11 Pro をインストール`、フォーカス `インストール(I)` | Enter |
| 10:44:36 | `Windows 11 をインストールしています`／**9%**、エラー・ダイアログなし | （送らない） |
| 10:45:xx | **10%**（`w050`・`w051` で確認） | — |
| **10:46:21** | **BSOD `0x133`**（`w052` → `v4f-install4-bsod.png`） | — |
| 10:46:33 | TianoCore ロゴ＋`Start boot option`（`w053`、リセット後） | — |

キー送りが画面ごとに遅いのは、Kimi の応答が `Service temporarily unavailable` で
何度も再試行し、1 回に 4〜7 分かかったため。Setup 側はキーを待つだけで、状態は変わっていない
（言語設定に戻った画面の md5 が元と同一であることで確認）。

## 3. 停止コードと画面（Kimi の読み）

```
Your device ran into a problem and needs to restart.
We'll restart for you.
Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

Kimi に聞いた答え: 「はい（BSOD）」「`Stop code: DPC_WATCHDOG_VIOLATION (0x133)`」
「その下にテキストは無い」。

- 画面の md5 は `8690b229844e8bc8839acc37bf6e8b11`。
  `v4f-install3b-bsod.png`・`v4f-install3e-bsod.png`・`v4f-install2-bsod.png` と**同一**。
- 停止の 4 秒前（10:46:17、`w051`）は **10%** の正常な進捗画面だった。
  つまり **10% の表示から 4 秒以内に 0x133**。

## 4. 再起動の回数とその後の画面

- **再起動は 1 回**（ログに `warm reset #1` が 1 行）。
  インストール中のリセットで、100% に達したあとの正規の再起動ではない。**OOBE は出ていない。**
- リセット後の画面は TianoCore ロゴ＋`Start boot option`。指示どおり**キーは送っていない**。
- 10:57:11 まで撮り続けたが画面は変わらず（md5 `865bbb4d…` が `w053` から連続）。
  リセット（10:46:21）から**約 11 分**変化なし。指示の「10 分以上変わらないなら記録して止める」に該当。

## 5. 仮想ディスクの使用量

```
$ du -h v4f-install4-nvme.img
502M	v4f-install4-nvme.img
```

見かけは 64G（`ls -lsh`）、実体 502M。10% で停止した前回（`v4f-install3e` 660M）と同水準。

## 6. ログの要点

```
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff802e40d1804 (resetting)
[v4e] warm reset #1
[v4e] vCPU 0: restarted at PC=0x0 (reset vector)
UEFI firmware (version  built at 07:19:16 on May 28 2026)
```

- リセットの前にパニック・`unhandled MMIO`・`unexpected exit` は出ていない。
- 停止時（PID を止めた時点）: `stopped after 3226.81 s: data aborts=393850 hvc=35 sysreg traps=7 vtimer=0 wfi/wfe=0`
  - vCPU 0 の最後の PC は `0x13ebdf50c`（`v4f-reset.md` の「Press any key 待ちのポーリング」と同じ値）
- **xHCI の Event Ring Full はログに出ない。** `XHCIController.swift` には `print` が 0 個で、
  リングの満杯・上書き・Event Ring Full の発行はログに出ない作り。今回も
  「修正が効いた」とも「まだ満杯になる」とも**ログからは言えない**（前回 §6.2 と同じ制約）。
  ログ中の `xhci` の行は起動時の 1 行（PCI slot 3、MSI-X、4 USB 2 ポート）だけ。
- ログ末尾 200 行は `v4f-install4-fail.log` に保存（`\0` 除去済み）。

## 7. わかったこと

1. **6b2f70e（書き換え中の TRB の読み直し）を入れても 0x133 は出る。**
   落ちる場所（`…d1804`）も画面（md5 同一）も前回・前々回と変わらない。
2. 0x133 は**ファイル展開のごく早い段階（9〜10%）**で出る。10% 表示から 4 秒以内という例を今回も撮れた。
3. 3 つの修正（イベントリング 4cd7647、TRB の読み直し 6b2f70e、
   Configure Endpoint の予約取り消し）を入れても、usbxhci.sys の DPC が待つ完了が来ない経路は残っている。
4. 進捗の上限は 5〜28% でばらつく。**単発の % を改善の指標にはできない。**
5. キーを送らない運用では、リセット後は必ずファームウェアで止まる（既知の経路）。今回はその手前で 0x133。

## 8. 成果物

- スクリプト: `v4f-install4-start.sh` / `-shoot.sh` / `-send.sh` / `-watch.sh`
- 画面: `v4f-install4-shot-01..15-*.png`、`v4f-install4-w001..w053.png`
- BSOD: `v4f-install4-bsod.png`（= `w052`、md5 `8690b229…`）
- ログ: `v4f-install4.log`、`v4f-install4-fail.log`（末尾 200 行）、`v4f-install4-watch.log`
- ディスク: `v4f-install4-nvme.img`（502M）
