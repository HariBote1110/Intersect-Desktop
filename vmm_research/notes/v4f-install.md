# V4f: 自作 VMM（Secant Engine）で Windows 11 arm64 を仮想ディスクへインストールした記録

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `9dca791`、main と同じ内容）
観測日: 2026-11-19 / **コードは一切変更していない**（`git status --short` は既存の `?? vmm_research/external` のみ）
関連ノート: `v4f-bsod.md`、`v4f-bigread.md`、`v4f-pmu.md`、`v4f-windows-hang.md`
直前の実行スクリプト: `scratchpad/v4f-bsod2-run.sh`（キーの送り方・Shift+F10・SIGUSR1 の撮影を踏襲）

## 1. 目的

これまでは Setup の**言語選択の画面まで**しか到達していなかった（`v4f-bigread.md` §4.3、
`v4f-bsod.md`）。今回はじめて **Setup のボタンを実際に押して**、Windows 11 arm64 を
64 GiB の NVMe 仮想ディスクへインストールし、**どこまで進むか**を記録する。
OOBE は進めない。途中で失敗したら、その画面と文言・ログを残して止める（コードは直さない）。

## 2. 環境

### 2.1 ホスト

- Mac16,10 / macOS 26.6.2 (25G83) / RAM 32 GiB / 本体ディスクの空き 25 GiB
- VMM: `swift build` → `Build complete!`（`run-firmware.sh` が毎回ビルドと codesign を行う）
- ファームウェア: `external/aavmf-0.0.202605/usr/share/AAVMF/QEMU_EFI.fd`
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  （ログに `4246045 sectors of 2048 bytes, read-only`。**読み取り専用で開いただけ**、
  mtime は `Nov 17 16:39` のまま変わっていない）

### 2.2 仮想ディスクと変数ファイル（指示どおり `/Volumes/ExtendSSD-W/Secant-Engine-test/` の中だけ）

```
/Volumes/ExtendSSD-W/Secant-Engine-test/
  win11-nvme.img   68719476736 バイト（64 GiB）
```

変数ファイルは毎回新規（`run-firmware.sh` が `786432 bytes of 0xFF` で作る）:
`scratchpad/v4f-install-vars.fd`。

> **注意（観測された事実）**: 指示は「truncate や mkfile -n で中身を書かずに作る（スパース）」だったが、
> **ExtendSSD-W は exFAT（`fskit`）でスパースファイルを作れない**。
> `mkfile -n 64g` は 120 秒でタイムアウトし、0 バイトのファイルが残っただけだった。
> `truncate -s 64g` は 0.07 秒で終わるが、**実体 64 GiB を確保してしまう**
> （`ls -ls` が `134217728` ブロック、`du -h` が `64G`。ボリュームの空きは 284 GiB → 220 GiB に減った）。
> このため「スパース」にはできていない。**この点だけ指示と違う。**
> （`du -h` が 64G なのは、インストールで書けた量ではなく**確保済みの実体**である。
>  実際にゲストが書いたのは §5.3 のとおり。）

### 2.3 起動引数（2 回とも同一）

```
./run-firmware.sh scratchpad/v4f-install-vars.fd \
    --memory-mib 4096 --cpus 4 \
    --nvme /Volumes/ExtendSSD-W/Secant-Engine-test/win11-nvme.img \
    --usb-cdrom /Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso \
    --usb-input --screenshot <scratchpad>/v4f-install.png
```

ログの該当行（ディスクと ISO の開き方）:

```
[v2] nvme: /Volumes/ExtendSSD-W/Secant-Engine-test/win11-nvme.img 65536 MiB (134217728 blocks, serial win11-nvme.img, read-write), slot 2, MSI-X
[v2] usb-cdrom: /Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso 8492090 KiB (4246045 sectors of 2048 bytes, read-only), port 3
[v2] RAM 0x40000000..0x140000000 (4096 MiB)
[v2] vCPUs: 4 (hypervisor maximum 64, GIC room 256)
```

### 2.4 操作方法

- 標準入力は FIFO。**起動直後から 0.5 秒ごとに `\r` を 60 秒**送り、そのあとは 1 つも送らない
  （`scratchpad/v4f-install2-start.sh`。Enter は cdboot の窓に間に合わせるためだけ）。
- 撮影は `kill -USR1 <PID>` → 1 秒待って `v4f-install.png` を `v4f-install-shot-N.png` にコピー
  （`scratchpad/v4f-install-shoot.sh`）。
- 画面の読み取りは**すべて**次のコマンドの答えだけを根拠にした（推測は書かない）:
  ```
  ~/.opencode/bin/opencode run --archived -m logfare/kimi-k2.7-code "<英語の指示>" --file <png>
  ```
- キーの送り方:
  | キー | 送ったバイト |
  | --- | --- |
  | Enter | `\r` |
  | Tab | `\t` |
  | Space | `' '` |
  | ↓ / ↑ | `ESC [ B` / `ESC [ A` |
  | Alt+N / Alt+A / Alt+I | `ESC [ 1 ; 2 N` / `A` / `I`（`TerminalKeyDecoder` の修飾形） |
  | Shift+F10 | `ESC [ 21 ; 2 ~`（3 回、3 秒間隔。1 回では開かない回があったため） |

## 3. 手順

指示の 1〜8 をそのまま実行した。実際の順序は次のとおり。

1. 起動直後 60 秒は 0.5 秒ごとに Enter（CD から起動させるため）
2. 言語選択 → Shift+F10 → `reg add` 3 回（LabConfig の Bypass 3 種）→ 画面を保存して Kimi に確認 →
   `exit` で cmd を閉じる
3. Setup をキーボードだけで進める（各画面で撮影 → Kimi に画面とフォーカスを確認 → 次のキー）
4. ファイルのコピー中は数分ごとに撮影して進捗を確認
5. 再起動のあとは**キーを 1 つも送らない**（NVMe から起動させる）
6. 止めるときは PID へ `SIGTERM`（出なければ `SIGKILL`）。`pkill -f` / `pgrep -f` は使っていない
7. 失敗時は画面とログ末尾 200 行を残す
8. このノートを書く

## 4. 結果（先に）

**Setup は最後まで操作でき、インストールは開始された（`インストールするファイルの準備中 (3%)`）。
しかし Windows（WinPE のカーネル）が自分から `PSCI SYSTEM_RESET` を出して再起動し、
再起動後のファームウェアが `Start boot option` の画面で約 30 分まったく進まずに止まった。**

- 画面は `TianoCore / Open Platform Firmware Development / Start boot option`。
  Kimi の読みでも**エラーも停止コードも進捗も出ていない**。
- 再起動後、ログには `UEFI firmware (version …)` のバナーと端末制御コードの後が**何も出ていない**。
  **`BdsDxe: loading Boot0003 "UEFI Intersect NVMe …"` の行が 1 行も無い。**
  つまり止まったのは **BDS が NVMe のブート項目を読みに行く前**。
- フレームバッファは 14:26:17 から 14:54:03 まで**バイト単位で同一**
  （`md5 865bbb4d8612a1d2aaf3c316e305d94c` が 9 枚連続）。ディスク I/O も 0。
- 進捗が 20 分以上変わらないので、指示の失敗条件に該当。ここで止めた。

## 5. 画面ごとの記録

### 5.1 1 回目の実行（13:24:03 開始、13:32:45 に VMM が消えた）

言語選択 → Shift+F10 → `reg add` 3 回（`この操作を正しく終了しました。` が 3 回、Kimi 確認済み）→
`exit` → Setup オプション → 同意チェック → までは 1 回目でも到達した。
**13:32:45 に VMM がログ 1 行も残さずに消えた**（クラッシュレポートなし、`[v2] stopped after` も無し）。
同時刻に私のシェル呼び出し（FIFO への書き込みでハングしたもの）がタイムアウトで SIGTERM を受けており、
**同一プロセスグループだった VMM が巻き込まれて殺された**と判断した。
2 回目は `os.setsid()` で別セッションに切り離し（`start_new_session=True`）、
FIFO には常時オープンの書き込み側を 1 本置いた（書き込みでブロックしないため）。以後は落ちていない。

**1 回目のデータはこのノートの結論には使わない**（画面の読みの裏取りだけに使う）。

### 5.2 2 回目の実行（13:41:07 開始、14:54 に停止）

| # | 時刻 | 画面（Kimi の読みの要点） | 送ったキー |
| --- | --- | --- | --- |
| 14 | 13:42:49 | `言語設定を選択`／`インストールする言語 日本語 (日本)`／`時刻と通貨の形式 日本語 (日本)`／`戻る(B) 次へ(N)`、フォーカスは `次へ(N)` | Shift+F10 ×3（13:47:51 に cmd を確認） |
| 15 | 13:47:51 | `管理者: X:\windows\system32\cmd.exe`、`Microsoft Windows [Version 10.0.26100.9457]`、`X:\sources>`（コマンド未入力） | — |
| 16 | 13:50:06 | `reg add … BypassTPMCheck` / `BypassSecureBootCheck` / `BypassRAMCheck` の 3 行と、**`この操作を正しく終了しました。` が 3 回** | `exit`（2 回） |
| 17 | 13:51:45 | cmd がまだ開いたまま（`X:\sources>_`）。1 回目の `exit` では閉じなかった | `exit` |
| 18 | 13:54:32 | cmd が閉じ、`言語設定を選択` に戻った（フォーカス `次へ(N)`） | Enter ×2 |
| 19 | 13:58:02 | `セットアップ オプションの選択`／`● Windows 11 のインストール`／`○ PC を修復する`／`☐ ファイル、アプリ、設定など、すべてが削除されることに同意します(A)`、フォーカスはラジオ | Tab → Space |
| 20 | 13:59:19 | 同意チェックが **☑ に変わった**（Kimi「チェック済み」） | Tab ×2 |
| 21 | 14:00:07 | フォーカスが `セットアップの以前のバージョン` に移った | Alt+N |
| 22 | 14:00:57 | 変化なし。フォーカスが `次へ(N)` に戻った | Enter |
| 23 | 14:02:14 | **旧 UI の `Windows` ダイアログ**（`インストールする言語(E)` / `時刻と通貨の形式(T)` / `キーボードまたは入力方式(K)` / `キーボードの種類(K) 日本語キーボード (106/109 キー)` / `次へ(N)`） | Tab ×4 |
| 24 | 14:03:29 | 同じダイアログ（フォーカスは言語ドロップダウン） | Tab ×4 |
| 25 | 14:05:27 | 同じダイアログ、フォーカスが `次へ(N)` | Enter |
| 26 | 14:06:42 | `今すぐインストール(I)` と `コンピューターを修復する(R)`、フォーカスは `今すぐインストール(I)` | Enter |
| 27 | 14:07:28 | `Windows のライセンス認証`（プロダクト キー入力欄、空。`プロダクト キーがありません(I)`、`次へ(N)`、`1 情報の収集 / 2 Windows をインストールしています`） | Alt+I |
| 28 | 14:08:49 | 同じ画面（Alt+I では進まず、入力欄がアクティブのまま） | Tab |
| 29 | 14:09:42 | フォーカスが `プライバシーに関する声明(P)` | Tab |
| 30 | 14:10:31 | フォーカスが **`プロダクト キーがありません(I)`** | Enter |
| 31 | 14:11:24 | `インストールするオペレーティング システムを選んでください(S)`／`Windows 11 Home` と `Windows 11 Pro`（`2026/09/13`）／`説明: Windows 11 Home`、**選択は Home** | ↓ |
| 32 | 14:12:07 | **選択が `Windows 11 Pro`**、`説明: Windows 11 Pro` | Enter |
| 33 | 14:12:59 | ライセンス条項（`最終更新: 2024 年 4 月`／`マイクロソフト ソフトウェア ライセンス条項`／`Windows オペレーティング システム`）、同意チェックは **未チェック**、フォーカスはチェックボックス | Space |
| 34 | 14:14:07 | 同意チェックが **チェック済み**、フォーカスは `次へ(N)` | Enter |
| 35 | 14:14:57 | `インストールの種類を選んでください`／`アップグレード…(U)`（選択中）と `カスタム: Windows のみをインストールする (詳細設定)(C)` | ↓ |
| 36 | 14:16:03 | **`カスタム…(C)` が選択された** | Enter |
| 37 | 14:17:13 | `Windows のインストール場所を選んでください。`／**`ドライブ 0 の割り当てられていない領域` 64.0 GB / 空き領域 64.0 GB**（選択中）／`最新の情報に更新(R) 削除(D) フォーマット(F) 新規(E) ドライバーの読み込み(L) 拡張(X)`／フォーカス `次へ(N)` | Enter（1 回では進まず）→ Alt+N（14:18:49, 14:20:24 も同じ画面） |
| 38 | 14:20:24 | 同じ画面（64.0 GB の未割り当て領域が選択されたまま） | Enter |
| 39 | — | （37〜38 の間、進まなかったのはキーが届いていない時間帯があったため） | — |
| 40 | 14:21:55 | **`Windows をインストールしています`**／`PC は数回再起動します。少しお待ちください。`／`Windows ファイルのコピー中`・**`インストールするファイルの準備中 (3%)`**・`機能をインストールしています`・`更新プログラムをインストールしています`・`処理が完了しました` | （送らない） |
| 41 | 14:26:17 | **`TianoCore / Open Platform Firmware Development / Start boot option`**（再起動後） | （送らない） |
| 42 | 14:28:03 | 同じ | — |
| 43 | 14:31:18 | 同じ | — |
| 44–49 | 14:33:40 / 14:37:32 / 14:41:08 / 14:45:18 / 14:50:12 / 14:54:03 | **すべて同じ（md5 一致）**、エラー・停止コード・進捗なし | — |

> 37→38 で Enter が効かなかった理由は特定していない（キーは FIFO に書けている）。
> 14:21:55 の Enter で先へ進んだので、フォーカスが `次へ(N)` に無かった時間があったとみられる。

### 5.3 ディスクに実際に書かれたもの（インストール先の状態）

停止後にイメージを読み取り専用で解析した結果。

**GPT（LBA 1 の `EFI PART` は有効、ヘッダ CRC・エントリ CRC とも一致する範囲）**

| # | 種類 | 開始 LBA | 終了 LBA | サイズ |
| --- | --- | --- | --- | --- |
| 0 | EFI system partition (`c12a7328-…`) | 2048 | 411647 | 200 MiB |
| 1 | Microsoft reserved (`e3c9e316-…`) | 411648 | 444415 | 16 MiB |
| 2 | Basic data partition (`ebd0a0a2-…`) | 444416 | 134215679 | 65,318 MiB |

**ESP（FAT32、`MSDOS5.0`）の中身** — 確保済みクラスタは 12 個（約 0.02 MiB）だけ:

```
/EFI/Microsoft/Boot/BCD        12,288 バイト
/EFI/Microsoft/Boot/BCD.LOG    16,384 バイト
```

**`bootmgfw.efi` は無い。** BCD と BCD.LOG しか書き込まれていない
（Setup は BCD を先に書き、ブートファイルのコピーはコピー工程の後半で行うため、3% で止まったことと整合する）。

**データ パーティション（NTFS、OEM `NTFS    `、シリアル `d50b634a30634a56`、総 133,771,263 セクタ）**

- `$MFT` は LCN 786,432 に置かれ、先頭レコードのシグネチャは `FILE`。
- MFT の先頭 120,000 レコードを走査して有効な `FILE` レコードはごく少数
  （`$Mft` / `$MftMirr` / `$LogFile` / `$Volume` / `$AttrDef` / `.` / `$Bitmap` / `$Boot` /
  `$BadClus` / `$Secure` / `$UpCase` / `$Extend` のあと、レコード 16 以降は**ほぼゼロ**）。
  **`Windows` フォルダは作られていない。**
- イメージ全体を 4 MiB ずつ走査した UTF-16LE の出現数（参考。ISO 由来の文字列が混ざるので
  ファイルの存在証明にはならない）: `bootmgfw.efi` 128 / `winload.efi` 9 / `ntoskrnl.exe` 11 /
  `setupact.log` 3。

### 5.4 VMM のログ（決め手の行）

起動から 3% まで（`v4f-install.log`）:

```
BdsDxe: loading Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0)
BdsDxe: starting Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0)
[v2] vCPU 0: PSCI CPU_ON MPIDR 0x1 -> vCPU 1, PC=0x10e2f1010 context=0x40030000
[v2] vCPU 0: PSCI CPU_ON MPIDR 0x2 -> vCPU 2, PC=0x10e2f1010 context=0x40031000
[v2] vCPU 0: PSCI CPU_ON MPIDR 0x3 -> vCPU 3, PC=0x10e2f1010 context=0x40032000
...
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff800b58d1804 (resetting)
[v4e] warm reset #1
[v4e] vCPU 0: restarted at PC=0x0 (reset vector)
UEFI firmware (version  built at 07:19:16 on May 28 2026)
```

**これ以降、ログにはファームウェアの端末制御コードしか無い。`BdsDxe:` の行は 1 行も出ない。**

停止時のサマリ（14:54、`SIGTERM` 後の正常終了。`[v2] stopped after` が出ている＝VMM は落ちていない）:

```
[v2] vCPU 2 last exit: CANCELED pc=0xfffff800aad04998 esr=0x6230e51b far=0x0 ipa=0x0
[v2] vCPU 3 last exit: CANCELED pc=0xfffff800aad04998 esr=0x6230e51b far=0x0 ipa=0x0
[v2] vCPU 1 last exit: CANCELED pc=0xfffff800ac242aec esr=0x6230e51b far=0x0 ipa=0x0
[v2] vCPU 0 last exit: CANCELED pc=0x13ebdf50c esr=0x7e00000 far=0x0 ipa=0x0
[v2] vars flash mapping: 686 map, 684 unmap, 0 out-of-order notifications, 10088 aborts on the bank (9413 writes, 9413 with ISV=1)
[v2] stopped after 4398.58 s: data aborts=587616 hvc=35 sysreg traps=7 vtimer=0 wfi/wfe=0
[v2] vCPU 0 (MPIDR 0x80000000): data aborts=454650 hvc=20 sysreg traps=1 vtimer=0 wfi/wfe=0 exit=0 last=CANCELED pc=0x13ebdf50c
[v2] vCPU 1 (MPIDR 0x80000001): data aborts=45783 hvc=2 sysreg traps=2 vtimer=0 wfi/wfe=0 exit=0 last=CANCELED pc=0xfffff800ac242aec
[v2] vCPU 2 (MPIDR 0x80000002): data aborts=43980 hvc=2 sysreg traps=2 vtimer=0 wfi/wfe=0 exit=0 last=CANCELED pc=0xfffff800aad04998
[v2] vCPU 3 (MPIDR 0x80000003): data aborts=43203 hvc=11 sysreg traps=2 vtimer=0 wfi/wfe=0 exit=0 last=CANCELED pc=0xfffff800aad04998
[v2] variable store: 238 commits (2 erases), 554496 bytes written
```

読み方（**観測できたことだけ**）:

- **vCPU 0 の PC は `0x13ebdf50c`**（`0x13e…` は edk2 の DXE イメージが載る領域。`v4f-windows-hang.md` の
  cdboot は `0x13e60b000`）。＝ ファームウェアのコードの中で回っている。
  4398 秒のあいだに data abort が **454,650 回**（vCPU 0）。**止まって待っているのではなく回っている**。
- **vCPU 1〜3 の PC は `0xfffff800…`**（Windows カーネルのアドレス）。
  **再起動のあとも 3 つの vCPU が前のブートの Windows のコードに居たまま**である。
  （`awaitResetBarrier` で park されるはずだが、少なくとも「PC がリセットベクタや PSCI 待ちの
   アドレスに無い」ことは確か。どこで止まっているかはサンプラー無しでは決められない。）
- `vtimer=0`（仮想タイマーによる exit が 1 回も無い）、`wfi/wfe=0`。

### 5.5 ホスト側のサンプリング（`sample`、コード変更なしで使える範囲）

`sample <PID> 1` を 3 回（14:52 前後、各 5 秒間隔）。8 スレッドすべてが同じ形:

```
827 Thread_…  runVirtualCPUBoots(...)  main.swift:2849
       838 Hv::Vcpu::run()  (in Hypervisor) + 140
       ! 838 hv_trap  (in Hypervisor) + 8,4          ← vCPU はハイパーバイザの中でゲストを走らせ続けている
       + 19 Hv::Vcpu::run()  (in Hypervisor) + 72    ← GIC の状態同期など
827 Thread_…  readStandardInput(pl011:keyboard:)  main.swift:2594 → poll   ← 入力待ち
827 Thread_…  main()  main.swift:2471 → usleep                             ← オーケストレータ
```

`hv_trap` に 838/874 が集中し、`Hv::Vcpu::run()` が戻ってこない＝**ゲストが動き続けている**。
VMM 側は固まっていない（`[v2] stopped after` も正常に出た）。

## 6. 失敗として記録すること

指示の 7（「進捗が 20 分以上変わらない」）に該当したので、ここで止めた。

| 項目 | 内容 |
| --- | --- |
| 停止コード / エラー文言 | **無し。** BSOD もダイアログもエラーも出ていない（Kimi も「no error message, stop code, dialog」と読んだ） |
| 止まった画面 | `TianoCore / Open Platform Firmware Development / Start boot option`（14:26:17〜14:54:03、md5 `865bbb4d…` で不変） |
| Windows 側の最後の状態 | `Windows をインストールしています` / `インストールするファイルの準備中 (3%)` |
| 再起動の起こし手 | **ゲスト自身**（`PSCI SYSTEM_RESET at pc=0xfffff800b58d1804`＝Windows カーネル内のコード）。VMM や私の操作ではない |
| 止まった場所（ログ） | `UEFI firmware (version …)` のバナー直後。**`BdsDxe:` の行が 1 行も無い**＝BDS が NVMe のブート項目を読む前 |
| ゲストの状態 | vCPU 0 はファームウェア内（`0x13ebdf50c`）で回り続け、data abort 454,650 回。vCPU 1〜3 は Windows カーネルのアドレスに居たまま |
| ホスト | VMM は正常（`sample` で `hv_trap` に集中、`stopped after 4398.58 s` も正常出力） |
| ログ末尾 200 行 | `scratchpad/v4f-install-fail.log`（160 行、`\0` を除去して保存） |

## 7. 結論

1. **Setup の UI は最後まで操作できた。** 言語 → キーボード → Setup オプション → 同意 →
   旧 UI の言語ダイアログ → 今すぐインストール → プロダクト キー（ありません）→
   **Windows 11 Pro** → ライセンス同意 → カスタム → **`ドライブ 0 の割り当てられていない領域` 64.0 GB** →
   インストール開始、まで**キーボードだけで到達**した。
   `v4f-bigread.md` §4.3 の「言語選択まで」から大きく前進した。
2. **LabConfig の Bypass 3 種は有効に働いた。** TPM もセキュアブートも無いこの VMM で、
   「この PC では Windows 11 を実行できません」の種類の画面は**一度も出ていない**。
   （`この操作を正しく終了しました。` 3 回を Kimi が画面から確認。）
3. **パーティションは正常に作られた。** GPT で ESP 200 MiB / MSR 16 MiB / データ 65,318 MiB、
   ESP は FAT32 で `BCD` と `BCD.LOG` が書かれ、データ側は NTFS の `$MFT` まで出来ている。
   **ディスク側の破壊や不整合は見つかっていない。**
4. **止まったのは「初回のゲスト主導リブートのあとのファームウェア」**であって、
   Setup の UI でも USB でも NVMe の読み書きでもない。
   再起動後にファームウェアはバナーを出したきり `BdsDxe:` に到達せず、
   vCPU 0 がファームウェア内で回り続け、vCPU 1〜3 は前のブートの Windows のアドレスに残っていた。
5. **これは既知の症状と一致する。** `v4-research-windows.md` §5/§6 に
   「**install hangs at "starting BootXXXX" on the first guest-initiated reboot**
   （UTM #7850、KVM でも dockur/windows #1548 で同一症状）」と記録されているものと同じ形。
   このノートの時点で「V4 では warm reset を一級市民として扱え」と書かれていて、
   `v4e-warm-reset.md` で実装済みだが、**Windows のインストール中の再起動では足りていない**ことが
   今回の実測で分かった。
6. **今回の再起動が「正常な phase-1 の再起動」かどうかは決められない。**
   3%（`インストールするファイルの準備中`）での再起動は、コピー完了後の通常の再起動としては早すぎる。
   一方で ESP に `BCD` が書かれているので Setup はフェーズを進めている。
   **この 2 つを分けるには、`setupact.log` を読むか、再起動の直前の画面をもっと細かく撮る必要がある。**

## 8. 次の一手

1. **warm reset のあと vCPU 1〜3 がどこに居るのかを測る。** 今回 `sample` では
   「Windows のアドレスに居た」ところまでしか分からない。`v4f-windows-hang.md` のサンプラー
   （`v4f-sampler.patch`、`VMM_SAMPLE_START` / `VMM_SAMPLE_SECONDS`）を当てれば、
   再起動後の 4 つの vCPU の PC・CPSR・ELR を採取できる。**今回はコードを変えない指示なので当てていない。**
2. **`BdsDxe:` に到達しない理由を切り分ける。** 候補は 2 つ:
   (a) ファームウェア自体が warm reset 後に詰まっている（`0x13ebdf50c` のイメージを同定する）、
   (b) BDS まで行っているが `Boot0003` の `BdsDxe: loading` を出す前にデバイス初期化で詰まっている。
   VMM 側の MMIO 統計（`--verbose` 相当の出力）で、NVMe の BAR と xHCI の BAR のどちらが
   叩かれているかを見れば即断できる。
3. **`setupact.log` を取る。** データ パーティションの NTFS に `Windows\Panther\setupact.log` が
   出来ていれば、そこに 3% で止まった理由と再起動の理由が書かれている。
   今回は `Windows` フォルダ自体が作られていなかった（§5.3）ので空振りだったが、
   次に 3% より先へ進んだらまずこれを読む。
4. **sparse なディスクが必要なら APFS 上に置く。** exFAT では `truncate` が実体 64 GiB を確保する
   （§2.2）。本体の空きが 25 GiB しかないので、`/Volumes/ExtendSSD-W` に APFS の
   コンテナ/イメージを作るか、外付けに APFS パーティションを用意する必要がある。
5. **再起動の直前に撮影を厚くする。** 3% → 再起動の間（今回は 14:21:55〜14:26:17 の 4 分強）を
   15 秒間隔で撮れば、「正常な再起動」か「エラーからの再起動」かを画面だけで分けられる。

## 9. 成果物

- この文書: `scratchpad/v4f-install-draft.md`
- 実行スクリプト: `scratchpad/v4f-install-start.sh`（1 回目）、`v4f-install2-start.sh`（2 回目、`os.setsid` で切り離し）、
  `v4f-install-shoot.sh`（SIGUSR1 撮影）
- ログ: `scratchpad/v4f-install.log`（4398.58 s、2 回目のフル）、
  `scratchpad/v4f-install-fail.log`（末尾 200 行、`\0` 除去済み）
- 画面: `scratchpad/v4f-install-shot-1.png` 〜 `v4f-install-shot-49.png`
  （14〜18 が LabConfig、19〜22 が Setup オプション、23〜25 が旧 UI の言語、26 が今すぐインストール、
   27〜30 がプロダクト キー、31〜32 がエディション、33〜34 がライセンス、
   35〜36 がインストールの種類、37〜39 がインストール先、**40 が 3%**、
   **41〜49 が再起動後の `Start boot option`（md5 一致）**）
- 変数ファイル: `scratchpad/v4f-install-vars.fd`（新規、`786432 bytes of 0xFF` から）
- 仮想ディスク: `/Volumes/ExtendSSD-W/Secant-Engine-test/win11-nvme.img`（64 GiB、実体確保済み）

## 完了報告

### どこまで進んだか

**Windows 11 Setup のインストール先の選択まで完了し、インストールを開始した（`インストールするファイルの準備中 (3%)`）。**
そのあとゲスト（Windows カーネル、`pc=0xfffff800b58d1804`）が自分から `PSCI SYSTEM_RESET` を出して再起動し、
**再起動後のファームウェアが `Start boot option` の画面で約 30 分止まった**（14:26:17〜14:54:03、
フレームバッファの md5 が 9 枚連続で同一、ディスク I/O 0）。

最後の画面と Kimi の読み:

```
TianoCore
Open Platform Firmware Development
Start boot option
```

Kimi「There is **no error message**, **stop code**, **dialog box**, or **progress percentage** shown.
This is the TianoCore / EDK II UEFI firmware boot splash screen … "Start boot option" indicates
the firmware is about to begin booting the selected boot entry.」

ログ側の決め手: 再起動のあと `UEFI firmware (version …)` のバナー以外に**何も出ていない**。
`BdsDxe: loading Boot0003 "UEFI Intersect NVMe …"` の行が**1 行も無い**＝BDS が NVMe を読む前に止まっている。

### 通った画面の一覧と時刻（2 回目の実行、13:41:07 開始）

| 時刻 | 画面 | 結果 |
| --- | --- | --- |
| 13:42:49 | `言語設定を選択`（日本語 (日本)） | 次へ |
| 13:47:51 | `管理者: X:\windows\system32\cmd.exe`（Shift+F10） | cmd 起動 |
| 13:50:06 | `reg add` ×3 → **`この操作を正しく終了しました。` が 3 回** | LabConfig の Bypass 3 種 OK |
| 13:54:32 | cmd を閉じて言語選択に戻る | 次へ |
| 13:58:02 | `セットアップ オプションの選択`（Windows 11 のインストール / PC を修復する / 全削除に同意） | 同意にチェック |
| 14:00:57 | 同画面（同意 ☑、フォーカス 次へ） | 次へ |
| 14:02:14 | 旧 UI の `Windows` ダイアログ（言語・キーボード） | 次へ |
| 14:06:42 | `今すぐインストール(I)` | インストール |
| 14:07:28 | `Windows のライセンス認証`（プロダクト キー） | `プロダクト キーがありません(I)` |
| 14:11:24 | エディション選択（Home / Pro） | ↓ で **Windows 11 Pro** |
| 14:12:59 | ライセンス条項 | 同意にチェック → 次へ |
| 14:14:57 | `インストールの種類を選んでください` | **カスタム** を選択 |
| 14:17:13 | `Windows のインストール場所を選んでください。` | **`ドライブ 0 の割り当てられていない領域` 64.0 GB** を選択（手動のパーティション作成はしていない） |
| 14:21:55 | `Windows をインストールしています` | **`インストールするファイルの準備中 (3%)`** |
| 14:26:17 | 再起動 → `Start boot option` | **ここで停止** |
| 14:28〜14:54 | 同画面（md5 一致 9 枚） | 進捗なし → 失敗と判定 |

### 失敗した内容

- **停止コード / エラー文言: 無し。** BSOD もダイアログも出ていない。
- **止まった場所**: ゲスト主導の `PSCI SYSTEM_RESET`（`pc=0xfffff800b58d1804`）のあとの
  ファームウェア。`BdsDxe:` に到達していない。
- **ゲストの状態**: vCPU 0 はファームウェア内 `0x13ebdf50c` で回り続け（data abort 454,650 回 /
  4398 秒）、vCPU 1〜3 は `0xfffff800…`（前のブートの Windows のアドレス）に居たまま。
- **ホスト**: VMM は正常。`sample` で `hv_trap` に 838/874 が集中（ゲストが走り続けている）。
  `[v2] stopped after 4398.58 s` も正常に出ている（落ちていない）。
- ログ末尾 200 行: `scratchpad/v4f-install-fail.log`（160 行）。

### ディスクのイメージの使用量

```
$ du -h /Volumes/ExtendSSD-W/Secant-Engine-test/win11-nvme.img
 64G	/Volumes/ExtendSSD-W/Secant-Engine-test/win11-nvme.img
```

**これは「確保済みの実体」で、ゲストが書いた量ではない。** ExtendSSD-W は exFAT でスパースを
作れないため、`truncate -s 64g` が 64 GiB を実体で確保した（`ls -ls` が `134217728` ブロック、
ボリュームの空きは 284 GiB → 220 GiB）。**指示の「スパースに作る」は満たせていない。**
ゲストが実際に書いたのは GPT ＋ ESP の `BCD`/`BCD.LOG`（ESP の確保クラスタは 12 個 ≒ 0.02 MiB）
＋ NTFS のメタファイルまで。

### プロセス

```
$ pgrep -x vmm | wc -l
       0
```

停止は PID（21740）への `SIGTERM`。`pkill -f` / `pgrep -f` は使っていない。
補助プロセス（FIFO の書き込み側、Enter を送るループ）も PID で止め、`v4f-install.in` は削除した。

### ISO と ExtendSSD-W の他のファイル

- ISO `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso` は
  **読み取り専用で開いただけ**（ログに `read-only`、mtime は `Nov 17 16:39` のまま）。
  コピー・移動・変更はしていない。
- ExtendSSD-W で**作ったのは `/Volumes/ExtendSSD-W/Secant-Engine-test/` とその中の
  `win11-nvme.img` だけ**。他のフォルダ（`cache-offload`、`SteamLibrary` など）には触れていない。
  Mac 本体のディスクに大きなファイルは作っていない（ログとスクリプトは scratchpad のみ）。

### コードと git

- **コードは 1 行も変えていない**（一時トレースも入れていない）。
  `git status --short` は既存の `?? vmm_research/external` のみ。`git log --oneline -1` は
  `9dca791`（作業開始時と同じ）。add / commit / stash / checkout / reset は実行していない。

## 追記（依頼側）

- 「ゲスト主導の最初の再起動で止まる」症状は、既存のノート `v4-research-windows.md` §5/§6 と `v4e-warm-reset.md` に記録された既知の形と一致する（外部の issue 番号はそちらの出典による）。
- 3% での再起動は Setup の正規の再起動とは考えにくい（ESP には BCD しか書かれていない）。ゲストが落ちて自動で再起動し、その間の BSOD を撮り逃した可能性が高い。
- 仮想ディスクは exFAT の上でスパースにならず 64 GiB を実体で確保した。以後の実行は本体（APFS、スパース可）の scratchpad に置く。
