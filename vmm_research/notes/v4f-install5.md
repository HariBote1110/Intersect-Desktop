# V4f 作業 N: 割り込みの取りこぼしの修正（c69677a）を入れた VMM で Windows 11 のインストールが最後まで進むか

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win2`、HEAD `c69677a`）
観測日: 2026-11-20 17:20〜18:53（JST）
関連: `v4f-lostcsw.md`（ERDP 書き込みが IMAN.IP を消す取りこぼし）、`v4f-install4.md`（0x133 は 6b2f70e でも出る）、
`v4f-install3.md`、`v4f-reset.md`（キー送り 60 秒の落とし穴）

## 0. 結論

**インストールは始まらなかった。0x133 は出ていない。それ以前の段階で止まっている。**

- **c69677a（HEAD）では、Windows の Setup が「ハードウェアを表示するにはドライバーをインストールしてください」
  （メディア ドライバーがありません）のダイアログから先へ一度も進まない。**
  言語設定の画面にも到達しない。7 回試して 7 回とも同じ（md5 `38995087…`）。
- **同じディスク・同じ ISO・同じキー送りで、親コミット 6b2f70e のバイナリは言語設定の画面
  （`言語設定を選択`）に到達する**（md5 `b08d65ca…`、3 回中 3 回）。**差はバイナリだけ。**
- この状態ではキー入力がゲストに届かない（Space・Tab・Esc・↓・Shift+F10 のどれも画面を変えない）。
  ファームウェア（edk2）の段階ではキーは届く（Boot Manager のメニューを動かせる）ので、
  **キーが効かなくなるのは Windows の USB スタックが動き出した後**。
- 到達した最大の % は **0%**（インストール画面そのものに入っていない）。停止コード **なし**（BSOD ではない）。
- ディスクの使用量は 16 KiB（Setup はディスクに 1 バイトも書いていない）。

つまり **c69677a は 0x133 を消したのではなく、その手前で止まる回帰を入れた**。
0x133 が出なくなったのは「インストールが進まないから」であって、修正が効いた証拠にはならない。

## 1. 環境

- VMM: `scratchpad/wt-win2/vmm_research/tools/vmm`、HEAD `c69677a`。`swift build` → `Build complete! (6.49s)`。
- 起動引数: `run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <img> --usb-cdrom <ISO> --usb-input --screenshot <png>`
- 仮想ディスク: `v4f-install5-nvme.img`（`truncate -s 64g`、作るたびに削除して作り直した。作成直後 `du` 0B）
- 変数ファイル: 実行ごとに新規（`v4f-install5-vars.fd` / `v4f-ab6b-vars.fd` / `v4f-head5-vars.fd` / `v4f-head6-vars.fd`）
- ISO: 読み取り専用で開いただけ。ExtendSSD-W には何も書いていない。
- デタッチ起動（`os.setsid()` + `start_new_session=True`）、FIFO に常時オープンの読み手 1 本
- **コード変更なし。一時の観測用の変更もなし。`VMM_FREEZE_ON_RESET` は使っていない。**
  A/B の親コミットは `git archive 6b2f70e` を `/private/tmp/opencode/ab6b` に展開してビルドしただけで、
  作業ツリーには触れていない（`git status --short` は `?? ../../external` のみ）。
- 画面の読み: すべて `opencode run --archived -m logfare/kimi-k2.7-code … --file <png>` の答えのみ。

## 2. 画面ごとの時刻と Kimi の読み（HEAD c69677a、代表的な 1 回 = 18:34:46 開始）

| 時刻 | 画面（Kimi の読みの要点） | 送ったキー |
| --- | --- | --- |
| 18:34:57 | TianoCore ロゴ（`f49f07c2…`） | CR 連打（cdboot 用） |
| 18:35:01 | `Press any key to boot from CD or DVD` 相当（`787fa479…`） | CR 連打 |
| 18:35:05 | `Windows 11 セットアップ` / `お待ちください`（スピナー、`c74cce1d…`） | — |
| 18:35:09 | Setup がディスクを探している画面（`c78bcbf7…`） | — |
| **18:35:13** | **`ハードウェアを表示するにはドライバーをインストールしてください`**（`38995087…`） | — |
| 18:36:36 | 同上（Esc・Tab・Shift+F10 を送った後も**同じ md5**） | Esc / Tab / Shift+F10 |
| 18:41:29 | 同上（4 分無操作でも同じ） | — |
| 18:41:45 | 同上（Enter を送っても同じ） | Enter |

同じダイアログの文言（Kimi の書き起こし、18:36 の `v4f-install5-shot-02-31-check.png`）:

```
Windows 11 セットアップ
ハードウェアを表示するにはドライバーをインストールしてください
ハードウェアを検出できるようにするには、インストールするドライバーを選択してください
ドライバーを含むフォルダーの参照 / 参照
コンピューターに必要なメディア ドライバーがありません。DVD、USB、またはハード ディスク
ドライバーである可能性があります。ドライバーが搭載された CD、DVD、または USB フラッシュ
ドライブがある場合は、今すぐ挿入してください。
戻る(B) / インストール(I)（インストール(I) は淡色）
```

**このダイアログは今回のノートで初出ではない。** `v4f-toc1.md` §4.2・`v4f-bulked.md` §4.4・
`v4f-usbstor.md` に同じ画面が記録されている（当時は UDF の READ TOC を返していなかったため）。
今回は READ TOC 形式 1 が入った後なので、**別の理由で同じダイアログが出ている**。

## 3. A/B（差はバイナリだけ）

`v4f-install5-ab.sh <name> <vmm-dir>` で、**同じ形の新しい 64 GiB ディスク・新しい vars・同じ ISO・
同じ 90 回の CR 連打（起動直後 45 秒）**を与えて 2 つのバイナリを比べた。

| ビルド | 実行 | 起動 | 75〜80 秒後の画面（Kimi の読み） | md5 |
| --- | --- | --- | --- | --- |
| 親 `6b2f70e`（`/private/tmp/opencode/ab6b`） | `v4f-ab6b` | 18:46:58 | **`言語設定を選択` / `次へ(N)`** | `b08d65cac7a03f93e523713763ce8392` |
| 親 `6b2f70e`（同じ） | 同上 | 18:48〜18:51 も同じ | 同じ（`r3`・`r4` も同一 md5） | `b08d65ca…` |
| **HEAD `c69677a`**（作業ツリー） | `v4f-head5` | 18:48:43 | **`ハードウェアを表示するには…`（ドライバーのダイアログ）** | `389950874bc7e1389566030c515e5c4b` |
| **HEAD `c69677a`**（同じ） | `v4f-head6` | 18:51:39 | 同上 | `38995087…` |

- 親ビルドの画面 md5 `b08d65ca…` は、**`v4f-install4-shot-04-04-lang.png`（10:18、6b2f70e の実行）と完全に一致**する。
  つまり「6b2f70e なら言語設定に来る」は今回の再現だけでなく、前回の記録とも一致している。
- HEAD の画面 md5 `38995087…` は、**`v4f-toc1b-3.png` など過去の「メディア ドライバー」ダイアログと同一**。
- 両方とも同じディスクイメージの作り方・同じ vars の作り方・同じキー送り。**違うのは VMM のバイナリだけ。**

## 4. 停止コード

**なし。** BSOD は一度も出ていない。0x133 も出ていない。
今回観測できたのは「Setup がドライバーのダイアログで止まったまま」という状態だけ。

## 5. 再起動の回数とその後の画面

- **再起動 0 回。** ログに `warm reset` も `PSCI SYSTEM_RESET` も無い。
- したがって「100% のあとの再起動 → NVMe から起動 → OOBE」の経路には一度も入っていない。
- ファームウェアで 10 分以上止まる場面も無い（Setup まで到達してそこで止まっている）。

## 6. 仮想ディスクの使用量

```
$ du -h v4f-install5-nvme.img
 16K	v4f-install5-nvme.img
$ du -h v4f-head5-nvme.img v4f-ab6b-nvme.img
 16K	v4f-head5-nvme.img
 16K	v4f-ab6b-nvme.img
```

見かけは 64G、実体は 16 KiB。**Setup はディスクに書き込んでいない**（パーティションも作っていない）。
前回まで（0x133 で落ちた回）は 500〜660 MB 書かれていたので、この差自体が
「インストール段階に入っていない」ことの裏付けになる。

## 7. ログの要点

- **xHCI の Event Ring Full のイベントはログに出ない。** `XHCIController.swift` に `print` が 0 個で、
  リングの満杯・上書き・Event Ring Full の発行はログに出ない作り（`v4f-install4.md` §6 と同じ制約）。
  今回も「修正が効いた」とも「まだ満杯になる」とも**ログからは言えない**。
- ログ中の `xhci` の行は起動時の 1 行だけ（PCI slot 3、MSI-X、4 USB 2 ポート）。
- 停止時の集計（HEAD、`v4f-head5.log` の末尾）:

```
[v2] stopped after 156.99 s: data aborts=318865 hvc=31 sysreg traps=7 vtimer=0 wfi/wfe=0
[v2] vCPU 0 (MPIDR 0x80000000): data aborts=317505 hvc=16 sysreg traps=1 ...
[v2] vCPU 1..3: data aborts=643 / 347 / 370, hvc=2 / 11 / 2, sysreg traps=2
[v2] variable store: 119 commits (2 erases), 539264 bytes written
```

- 親ビルド（`v4f-ab6b.log`、265.24 s で停止）も `hvc=31` / `sysreg traps=7` で**同じ形**。
  vCPU 0 の `last=CANCELED`、`vtimer=0`、`wfi/wfe=0` も同じ。**ログの形では区別が付かない。**
- `unhandled MMIO`・`unexpected exit`・パニックは両方とも無し。
- ログ末尾 200 行: HEAD の失敗は無い（BSOD ではないので `v4f-install5-fail.log` は作っていない）。
  比較用に `v4f-head5.log`・`v4f-ab6b.log` をそのまま残した。

## 8. わかったこと

1. **c69677a は 0x133 を消していない。その手前で止まる回帰を入れている。**
   Windows の Setup が「メディア ドライバーがありません」のダイアログから進まない（7/7 回）。
   親 `6b2f70e` は同じ条件で言語設定に来る（3/3 回）。差はバイナリだけ。
2. **キー入力がゲストに届かない。** ダイアログで Esc・Tab・↓・Shift+F10・Enter のどれも効かない。
   ファームウェアの段階（Boot Manager）ではキーは効くので、**Windows の USB スタックが
   動き出した後だけキーが死んでいる**。usbxhci 側の何かが止まっていると読める。
3. **0x133 が出ないことは、この修正の成功を意味しない。** インストールが 0% で止まっているため、
   DPC が問題になる段階に一度も入っていない。**0x133 の有無で修正を評価できない。**
4. 前回（`v4f-install4.md`）は 6b2f70e で 10% まで行って 0x133 になった。今回 6b2f70e で
   言語設定まで来たのは、その回のキー送り（CR 45 秒）と同じ条件なので、**再現性のある比較**になっている。
5. この先を見るには、まず c69677a の回帰を直す必要がある。疑わしいのは
   §5.5.2 の割り込み再送（`raiseInterruptForUnreadEventsLocked` が `eventHandlerBusy` を立てる経路）と、
   IMAN.IP の ACK で保留を立て直す経路。**Windows の USB スタックは「IP を消したら終わり」という
   前提で ISR を書いている可能性があり、そこで保留を立て直すと ISR が回り続けて止まる**、
   という筋が考えられるが、これは仮説で、今回の観測だけでは決められない。

## 9. 成果物

- スクリプト: `v4f-install5-start.sh`（CR 90 回）/ `-send.sh` / `-shoot.sh` / `-watch.sh` /
  `v4f-install5-ab.sh`（A/B 用、同じキー送り）/ `v4f-install5-abshoot.sh`
- HEAD の画面: `v4f-install5-w001..w005.png`、`v4f-install5-shot-01-30-dialog.png`、
  `-shot-02-31-check.png`、`v4f-head5-shot-h1/h2.png`、`v4f-head6-shot-f1.png`
- 親の画面: `v4f-ab6b-shot-r2/r3/r4.png`（言語設定）
- ログ: `v4f-head5.log`、`v4f-head6.log`、`v4f-ab6b.log`、`v4f-install5.log`
- ディスク: `v4f-install5-nvme.img`、`v4f-head5-nvme.img`、`v4f-head6-nvme.img`、`v4f-ab6b-nvme.img`
- A/B の親ビルド: `/private/tmp/opencode/ab6b/vmm_research/tools/vmm`（`git archive 6b2f70e`、作業ツリー外）

## 追記（依頼側の判断）

- 回帰の原因: xHCI 1.2 §5.5.2.1 では、MSI / MSI-X が有効なとき IMAN.IP はメッセージを送った時点で自動的に 0 になる。Windows は MSI-X を使い、IMAN.IP を自分で消さない。c69677a は IP を IMAN への 1 書きでしか消さないようにしたので、最初の割り込みのあと IP が 1 のまま残り、2 回目からの割り込みが出なくなった。
- c69677a と ad93851 は main で取り消した（ee8753b、5a033f9）。MSI-X の自動クリア、EHB の間は割り込みを止めること、EHB を消したとき未読が残れば知らせ直すこと、の規則で作り直す（作業 O）。確かめに Windows の Setup の言語選択の画面までの起動を必須にした。
- Kimi のレビュー（r-imanip）は「出してよい」だったが、§5.5.2.1 の MSI の自動クリアに触れておらず、この回帰を見逃した。
