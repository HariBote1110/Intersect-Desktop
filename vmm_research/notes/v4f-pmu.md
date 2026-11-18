# V4f 追補: ゲストに最小の PMU を見せ、Windows の cdboot を先へ進めた

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `9155191`）
観測日: 2026-11-18 / コードは**修正した**（`VirtualPMU` の追加と `main.swift` の PMU 経路。コミットは依頼側）
前回ノート: `v4f-windows-hang.md`（ハングの診断）、`v4f-windows-boot.md`（ISO の起動手順）

## 1. 目的

前回の診断で、Windows の cdboot（`BOOTAA64.EFI`）は PMU の有無を確かめずに `mrs x8, PMCR_EL0`
を実行し、VMM が `ID_AA64DFR0_EL1.PMUVer = 0` を見せていたため undefined instruction になり、
edk2 の同期例外ベクタ `b .` で永久ループしていた。診断では `PMUVer = 1` を見せると
HVF が受け付け、PMU レジスタへのアクセスがシステムレジスタのトラップとして VMM に届き、
「読むと 0・書き込みは捨てる」だけで `Press any key to boot from CD or DVD` まで進んだ。

ここでは **PMUVer = 1 を既定にし、PMU レジスタに意味のある値を返す最小のモデル**を入れて、
cdboot がどこまで進むかを見る。PMU はサイクルカウンタだけを持つ。

## 2. 変更

### 2.1 `Sources/VMMCore/VirtualPMU.swift`（新規、VMMCore の純粋な型）

vCPU ごとに 1 つ。時刻の源は `init(clock:)` で差し替えられる。

| レジスタ | 振る舞い |
| --- | --- |
| `PMCR_EL0` | E(0)/D(3)/X(4)/DP(5)/LC(6) を保持。P(1)・C(2) は書き込み専用（読むと 0）。C=1 で `PMCCNTR_EL0` を 0 に。N(15:11)・IMP/IDCODE は 0 |
| `PMCCNTR_EL0` | 64 ビット。`PMCR.E = 1` **かつ** `PMCNTENSET_EL0` bit 31 = 1 の間だけ時計に合わせて進む。止まっている間の時間は加算しない（再開時も取り戻さない）。書き込みで値を設定できる。ラップは 64 ビットで回る |
| `PMCNTENSET/CLR_EL0` | bit 31 のみ有効。SET は立て、CLR は落とす。どちらも今の値を返す |
| `PMINTENSET/CLR_EL1` | 同上（覚えるだけ。割り込みは出さない） |
| `PMOVSSET_EL0` / `PMOVSCLR_EL0` | 同上。カウンタがラップしても自動では立たない |
| `PMCCFILTR_EL0` | 64 ビット保持 |
| `PMUSERENR_EL0` | bits 3:0 だけ保持 |
| `PMSELR_EL0` | bits 4:0 だけ保持 |
| `PMXEVTYPER_EL0` / `PMXEVCNTR_EL0` | RAZ/WI |
| `PMEVCNTRn_EL0` / `PMEVTYPERn_EL0` | RAZ/WI（N = 0 なので存在しない） |
| `PMCEID0/1_EL0` | 0（実装イベント無し、N = 0 と整合） |
| `PMSWINC_EL0` | 書き込みを捨てる。読むと 0 |

- アドレスは EC 0x18 の ISS と同じ op0/op1/CRn/CRm/op2 の組で受け取る。
- **自分のものでない組は `nil` / `false` を返す**ので、呼び出し側は今まで通り処理できる。
  `S3_0_C9_C7_*`（`PMBIDR_EL1` など）とジェネリックタイマー（`C14_C0..C3`）は対象外。
- `reset()` で全部 0 に戻し、時計の基準も取り直す（止まったまま 0）。
- `C14_C15_7` は `PMCCFILTR_EL0` と `PMEVTYPER31_EL0` の重複エンコーディング。N = 0 では
  アーキテクチャ上フィルタ側の意味なので、保持する側に倒した。
- **制限（ファイル先頭にも明記）**: オーバーフロー割り込みは一切出さない。`PMINTENSET` は
  覚えるだけで、MADT の PMU 割り込み（GSIV 23）は assert しない。カウンタのラップも
  `PMOVSSET` を立てない。カウンタをプログラムするだけのゲスト（cdboot）には十分で、
  割り込みを待つゲストは待ち続ける。

### 2.2 `Sources/vmm/main.swift`

- `runVirtualCPU` で vCPU ごとに `VirtualPMU()` を作り、`runVirtualCPUBoots` へ渡す。
- 「V4e decision (c)」（`PMUVer` を 0 に落とす）を **PMUVer = 1 を広告する**に変更（コメントも更新）。
  実測で `ID_AA64DFR0_EL1` は `0x10305006 -> 0x10305106`。
- `handleSystemRegisterTrap(..., pmu:)`: まず `pmu.read` / `pmu.write` に回し、扱えたらその値で
  Rt を書き換える／書き込みを受ける。扱えない組だけ従来の「読むと 0・書き込みは捨てる」。
- ウォームリセットは vCPU のレジスタ再初期化（`reset(to:x0:)`）の中で `pmu.reset()` を呼ぶ。
  PMU の状態は HVF ではなく VMM 側にあるので、HVF は戻してくれない。
- PMU レジスタの初回トラップは `VirtualPMU` が扱ったかどうか込みで 1 行だけログに出す。

### 2.3 `Tests/VMMCoreTests/VirtualPMUTests.swift`（新規）

偽の時計で、PMCR の保持ビットと書き込み専用ビット、C によるカウンタのクリア、
E と PMCNTEN の両方が立っているときだけ進むこと（片方ずつの負のケースと、
止まっていた時間を数えないこと）、SET/CLR の対（3 組）、bit 31 以外が効かないこと、
RAZ/WI の各レジスタ、持続するレジスタのマスク、知らないレジスタが「自分のものではない」こと、
`reset()`、を確かめる。

## 3. 手順

- 起動は前回と同じ: `./run-firmware.sh <新しい vars> --memory-mib 4096 --cpus 4 --nvme <sparse 64 GiB> --usb-cdrom <ISO> --usb-input --screenshot …`
- ISO は `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`。**読み取り専用でしか開いていない**
  （ログに `(4246045 sectors of 2048 bytes, read-only)`）。コピー・移動・変更はしていない。
- 標準入力は FIFO。起動直後から 0.5 秒ごとに `\r` を 60 秒間送り、その後は送らない
  （`scratchpad/v4f-pmu-run.sh`、`v4f-pmu2-run.sh`、`v4f-pmu3-run.sh`）。
- 15 s（2 本目は 5 s）ごとに `SIGUSR1` で ramfb を落とし、段階ごとにコピーを残した。
- 停止はすべて自分が起こした PID への `SIGTERM`。`pkill -f` / `pgrep -f` は使っていない。
  各実行のあと `pgrep -x vmm` が 0 件。

| 実行 | 内容 | 長さ |
| --- | --- | --- |
| `v4f-pmu` | 本命。15 s ごとに撮影 | 607 s（10 分） |
| `v4f-pmu2` | SCSI/MMIO 統計つき、5 s ごとに撮影 | 432 s |
| `v4f-pmu3` | 診断のサンプラーを一時的に当てて PC/ESR/ELR（窓 100 s から 25 s） | 186 s |
| `v4f-pmu-final` | 実装を最後まで直したあとの再確認（5 s ごとに撮影、SCSI/MMIO 統計） | 204 s |

サンプラー（`scratchpad/v4f-sampler.patch`）は観測のあと**外した**。最後の `git diff` に
サンプラーのコードは入っていない（`git diff | grep -c "sample\|VMM_SAMPLE"` が 0）。

## 4. 結果

### 4.1 到達した段階（画像）

再取得した 4 枚（`v4f-pmu-shots2`、2 秒ごとに撮影した実行から）。

| 画像 | 段階 | 時刻 |
| --- | --- | --- |
| `v4f-pmu-stage1.png` | `Press any key to boot from CD or DVD.`（cdboot が動いている） | 9 s |
| `v4f-pmu-stage2.png` | TianoCore のロゴとスピナー（ISO のブートアプリから WinPE へ） | 16 s |
| `v4f-pmu-stage3.png` | Windows 11 セットアップのスプラッシュ「お待ちください」（WinPE 起動） | 22 s |
| `v4f-pmu-stage4.png` | 「ハードウェアを表示するにはドライバーをインストールしてください」 | 25 s |

前回のノートで「出ない」とされていた `Press any key` が出て、**Enter が窓に間に合って
cdboot が ISO のブートアプリを起動した**。そのあと WinPE（Windows のカーネル）が立ち上がり、
Setup の GUI が描画されるところまで一気に進んだ。つまり PMU の問題は解消している。

（最初の本命実行 `v4f-pmu` でも同じ 3 段階を 11 s / 22 s / 33 s で通っており、
`v4f-pmu-final` でも同じ md5 の画像が出ている。）

### 4.2 止まった場所: Setup の「メディア用ドライバーがありません」

`v4f-pmu-stage4.png` のダイアログから **10 分間まったく動かない**（`v4f-pmu` は 607 s、
`v4f-pmu2` は 432 s 観測して同じ画像）。文言は
「コンピューターに必要なメディア ドライバーが見つかりません。DVD、USB、またはハード ディスク
ドライバーである可能性があります。」

サンプラー（`v4f-pmu3`、936 サンプル / 234 ラウンド）:

| 項目 | 値 |
| --- | --- |
| PC | `0xfffff801a4c7fe4c` が **923 / 936 = 98.6 %** |
| LR | `0xfffff801a4c7fe40` が 923 / 936（PC の 12 バイト手前） |
| CPSR / SPSR_EL1 | `0x600001c4` / `0x60000144` → EL1h、**I=1・D=1・A=1（IRQ マスク）** |
| ELR_EL1 | `0xfffff801a4d0b578`（vCPU 0/2）と `0x7ffa4e1a9044`（vCPU 3、EL0） |
| vCPU | 0〜3 すべて生きたまま。vCPU 3 は EL0（`spsr=0x40000040`）でユーザーモードのコードも走っている |
| vtimer | exit 0 回。`CNTV_CTL_EL0` は 1 か 2、`cval-now` は ±数十 µs〜数 ms で**動いている** |
| GIC | `ISPENDR0 = 0`、`ISACTIVER0 = 0`、`ISENABLER0 = 0x8000007`、`ICC_PMR_EL1 = 0xf0` |
| イメージ名 | **同定できず** |

イメージ名が取れない理由: サンプラーは物理 RAM を PE ヘッダで走査するが、この PC は
`0xfffff801…` の**カーネル仮想アドレス**で、物理に落とせない。物理側の候補は
`base=0x10116b000 size=0x3e7000 subsystem=1`（PDB 名なし）で、これが WinPE の
`ntoskrnl.exe`（約 4 MiB、サブシステム 1 = ネイティブ）と考えられる。PC の下位 24 ビット
`0xa4c7fe4c` をカーネル基底 `0xfffff801a4a00000` とみなすと `ntoskrnl+0x27fe4c` で、
イメージサイズに収まる。**推定であって同定ではない。**

### 4.3 何を待っているか（推測の範囲）

- IRQ マスクのまま 1 か所で回っているので、**割り込み待ちではない**。ポーリングかスピンロック。
- vtimer は鳴っており、GIC も保留していない。タイマーは正常。
- ダイアログの文言どおり、Setup は「インストールメディア（install.wim）を持つデバイス」を
  列挙できていない。WinPE 自体は同じ USB CD-ROM から `boot.wim` を読んで起動しているので、
  **起動時の経路では読めている**。列挙のやり直し（新しいドライバーの読み込みパス）で
  落ちている、というのが素直な読み。
- xHCI は生きたまま: MMIO 統計で `0x10000044`（USBSTS）**137 074 回読み**、
  `0x10001038/0x1000103c`（ERDP）各 34 468 回読み / 34 093 回書き、`0x1000200c`（DB3）34 040 回書き。
  Windows の USB スタックはポーリングを続けている（前回の `0x13f2f37c8` と同じレジスタ）。
- `usbxhci.pdb`・`usbstor.pdb`・`usbhub3.pdb`・`cdrom.pdb`・`storport.pdb` は RAM に載っている
  （＝ドライバーは読み込まれている）。

### 4.4 PMU レジスタのトラップは 1 件も来なかった

今回の起動で VMM が受けたシステムレジスタのトラップは合計 7 件で、内訳は
`S2_0_C1_C1_4`（CPTR_EL2 系の書き込み 1 件）と、それ以外は初期化時の数件。
**`PMCR_EL0` などの PMU レジスタのトラップは 0 件**だった
（`trapped performance monitor register` の行が無い）。

前回の診断（`VMM_PMU_VER=1`）でも `sysreg traps=0` だったので、これは再現性のある観測。
つまり **EL2 無効でも、PMUVer が非 0 なら HVF が PMU レジスタを自分で処理している**
（`hv_vm_config.h` の「EL2 無効なら必ず VMM にトラップ」という記述より広い）。
`VirtualPMU` は今回の起動では一度も呼ばれていない。それでも入れておく理由は、
HVF のバージョンやホストで挙動が変わったときに、トラップが来ても意味のある値が返るようにするため。

### 4.5 edk2 と Linux（回帰）

PMU を見せたことで他が壊れていないか。

- edk2 だけ（ISO なし、1024 MiB）: `BdsDxe: No bootable option or device was found.`
  → `BdsDxe: Press any key to enter the Boot Manager Menu.` まで**前回どおり**（`v4f-pmu-edk2.png`）。
  45 s で停止、`sysreg traps=0`、exit=0。
- Linux（`run.sh --cpus 2`）: `Run /bin/sh as init process` まで**前回どおり**（`v4f-pmu-linux.log`）。
  シェルのプロンプトが出て、vCPU 1 も動いている。`sysreg traps=4`（うち 2 件は Linux が
  起動時に触る `S2_0_C1_C3_4` で、従来どおり 0 を返している）。exit=0。
- どちらの実行も終了後 `pgrep -x vmm` は 0 件。

なお、実装を最後まで直したあと（PMU でないレジスタの読み出しで Rt に 0 を書き戻す経路を
元に戻したあと）に、edk2・Linux の回帰と Windows の起動（`v4f-pmu-final`、204 s）を
やり直した。Linux は `sysreg traps=4`（`S2_0_C1_C3_4` に 0 を返す）、edk2 は `sysreg traps=0`、
Windows は同じ 3 段階（`Press any key` →「お待ちください」→ メディアドライバーのダイアログ）を
同じ時刻で通った。画像の md5 も上記 3 枚と一致している。

## 5. 結論

- `PMUVer = 1` を広告し、PMU レジスタに最小の意味のある値を返す `VirtualPMU` を入れた。
- **Windows 11 の cdboot は通り抜け、WinPE が起動し、Setup の GUI（言語選択を飛ばして
  ドライバー選択ダイアログ）まで到達した。** 前回の「`b .` で永久ループ」は再現しない。
- 次の壁は PMU ではなく **Setup がインストールメディアを列挙できないこと**
  （「メディア ドライバーが見つかりません」）。10 分動かなくても状態は変わらず、
  カーネル（推定 `ntoskrnl`）の中で IRQ マスクのまま 1 か所を回っている。
- PMU レジスタのトラップは実測 0 件で、HVF が自分で処理している。`VirtualPMU` は
  保険として残す（トラップが来るホストでも動く）。

## 6. 次の一手

1. **Setup のメディア列挙を追う**。ダイアログの時点で xHCI のどのレジスタが動いているか、
   `usbxhci` がポートを Reset / Address Device し直しているかを `VMM_TRACE_XHCI` で見る。
   既存の xHCI モデルが「2 回目の Reset Device / 新しいスロット割り当て」で詰まる可能性がある。
2. NVMe（64 GiB、未フォーマット）をインストール先として認識しているかも同じ経路で確認する。
   ダイアログが「DVD、USB、またはハード ディスク」と言っているので、NVMe 側も同時に見る。
3. カーネル仮想アドレスからイメージを引けるようにする（ページテーブルを歩くか、
   `ntoskrnl` の物理ベースを既知として VA の下位を対応づける）と、次に詰まったときに
   「どのイメージのどの関数か」まで言える。今回のサンプラーは物理走査だけなので届かなかった。
4. PMU は今回の範囲では完了。オーバーフロー割り込みが要るゲストが出てきたら、
   `PMOVSSET` の自動セットと MADT GSIV 23 の assert を足す。

## 7. 成果物

- コード: `Sources/VMMCore/VirtualPMU.swift`（新規）、`Sources/vmm/main.swift`（PMU 経路）、
  `Tests/VMMCoreTests/VirtualPMUTests.swift`（新規）
- この文書: `scratchpad/v4f-pmu-draft.md`
- 画像: `v4f-pmu-stage1.png`（Press any key）、`v4f-pmu-stage2.png`（TianoCore のロゴ）、
  `v4f-pmu-stage3.png`（お待ちください）、`v4f-pmu-stage4.png`（メディアドライバーのダイアログ＝停止点）、
  回帰の `v4f-pmu-edk2.png`
- ログ: `v4f-pmu.log`（10 分）、`v4f-pmu2.log`（SCSI/MMIO 統計）、`v4f-pmu3.log`（サンプラー）、
  `v4f-pmu-edk2.log`、`v4f-pmu-linux.log`
- 実行スクリプト: `v4f-pmu-run.sh`、`v4f-pmu2-run.sh`、`v4f-pmu3-run.sh`、`v4f-pmu-regress.sh`、
  `v4f-pmu-final.sh`、`v4f-pmu-shots2.sh`（画像の再取得）
- サンプラー: `v4f-sampler.patch`（当てたあと外した。`git diff` には入っていない）
