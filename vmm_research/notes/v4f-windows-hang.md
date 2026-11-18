# V4f 追補: Windows の `BOOTAA64.EFI` 直後のハングは「cdboot の PMU 初期化で undefined instruction、
# その同期例外ベクタの `b .` で永久ループ」だった

作業ディレクトリ: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win`、HEAD `d6b61a6`）
観測日: 2026-11-18 / **コードは無修正**（サンプラーは環境変数で切替の一時的な観測コード。`git diff` は最後に 0 行へ戻した）
前回ノート: `vmm_research/notes/v4f-windows-boot.md`（同じ起動手順・同じ引数）

## 1. 目的

Windows 11 ARM64 の ISO を USB CD-ROM として edk2（AAVMF）から起動したとき、
`BdsDxe: starting Boot0002 …` の直後から画面が変わらず vCPU 0 が 100 % で回り続ける。
前回は MMIO で exit した PC（`0x13f2f37c8` = USBSTS 読み）しか見えていなかったため、
「CPU が実際にどこで回っているか」を直接採取し、**何を待って止まっているのか**を決める。
修正はしない（直し方の案を書くだけ）。

## 2. 環境

- VMM: HEAD `d6b61a6`。ゲスト・ファームウェア・引数は前回と同一。
- 起動: `./run-firmware.sh <vars> --memory-mib 4096 --cpus 4 --nvme <64 GiB sparse> --usb-cdrom <ISO> --usb-input --screenshot …`
  （`scratchpad/v4f-hang-run.sh`。vars は毎回新規、NVMe は `scratchpad/v4f-nvme.img`）
- ISO: `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`
  - **読み取り専用でのみ開いた**。ログに `(4246045 sectors of 2048 bytes, read-only)`。
    コピー・移動・変更はしていない。
- 停止は自分が起こした PID への `SIGTERM`。`pkill -f` / `pgrep -f` は使っていない。
  実行のたびに `pgrep -x vmm` が 0 件であることを確認した。

### 2.1 サンプラー（`v4f-sampler.patch`）

HVF の制約で「レジスタを読めるのは vCPU を所有するスレッドだけ」（`hv_vcpu.h` の
"Must be called by the owning thread"）なので、**別スレッドから読む設計は取れない**。
そこで次の形にした。

1. サンプラースレッドが 100 ms ごとに `hv_vcpus_exit` で全 vCPU を蹴る（`Control.beginSampleRound`）。
2. 各 vCPU は自分の `HV_EXIT_REASON_CANCELED` の分岐で、**自分のスレッド上で** PC・LR(X30)・
   SP（SPSel に応じて SP_EL1 / SP_EL0）・CPSR・ELR_EL1・ESR_EL1・SPSR_EL1・VBAR_EL1・
   CNTV_CTL_EL0・CNTV_CVAL_EL0・CNTVCT 相当（`mach_absolute_time() - vtimer_offset`）と、
   GICR の `ISPENDR0` / `ISACTIVER0` / `ISENABLER0` / `IPRIORITYR0`、`ICC_PMR_EL1` を読む。
3. `recordSample` が true を返した CANCELED は**何もせず即再開**する（warm reset の蹴りと区別）。
4. 窓は `VMM_SAMPLE_START` / `VMM_SAMPLE_SECONDS`（今回は 55 s 後から 60 s）。

`VMM_PMU_VER` は診断のための実験スイッチ（後述）。既定では何も変えない。

実行した観測:

| 実行 | 設定 | 目的 |
| --- | --- | --- |
| `v4f-hang` | 窓 55 s / 60 s | 本命。PC 頻度表とイメージ同定 |
| `v4f-hang3` | 窓 50 s / 25 s | イメージ同定の修正後、短時間で再確認 |
| `v4f-baseline` | 窓 55 s / 20 s | 再現性の確認（サンプラーが挙動を変えないこと） |
| `v4f-hang4` | `VMM_PMU_VER` 無し＋PMU 実験 | HVF が PMU を広告できるかの確認 |
| `v4f-pmu1`〜`4` | `VMM_PMU_VER=1` | 仮説の検証（PMU を広告したら直るか） |

## 3. 結果

### 3.1 ホットな PC は「分岐先が自分自身」の 1 命令だけ

`v4f-hang`（561 サンプル / 561 ラウンド、**全サンプルが同じ PC**）:

| 項目 | 値 |
| --- | --- |
| PC 頻度 1 位 | `0x13e60e200` — **561 / 561 = 100.0 %** |
| 命令 | `14000000` = `b 0x13e60e200` （**自分自身への分岐**） |
| LR (X30) | `0x13e6c25d4` — 561 / 561（同じく 100 %） |
| 所属イメージ | `cdboot.pdb`（= `EFI/BOOT/BOOTAA64.EFI`、base `0x13e60b000`, size `0x12c000`, subsystem 10） |
| PC のオフセット | `cdboot.pdb+0x3200` |
| VBAR_EL1 | `0x13e60e000` = base+`0x3000` → **PC − VBAR = `0x200`** |
| 実行 vCPU | vCPU 0 のみ（1〜3 は OFF のまま） |
| CPSR / SPSR_EL1 | `0x600003c5` / `0x60000385` → M=`0x5`（EL1h）、**I=1（IRQ マスク）**、D=1、A=1 |
| ELR_EL1 | `0x13e6c25e8` = `cdboot.pdb+0xb75e8` |
| ESR_EL1 | `0x02000000` → **EC=`0x00`（Unknown reason / undefined instruction）**, IL=1, ISS=0 |

**ループの中身**: 待ちループではない。`b .`（自分自身への無条件分岐）で、**割り込みもマスクされたまま**
永久に回る。つまり「何かを待っている」のではなく、**ゲスト自身の致命的例外ハンドラが用意した
「止まれ」の実装**に落ちている。

### 3.2 そのアドレスは AArch64 の例外ベクタ表の「同期例外（現 EL, SP_ELx）」スロット

VBAR を基準にしたベクタ表（実測、16 スロット × `0x80`）:

```
VBAR+0x000  b .              ← Current EL with SP_EL0, Synchronous
VBAR+0x080  stp x29, x30,…   ← Current EL with SP_EL0, IRQ
VBAR+0x100  stp x29, x30,…   ← Current EL with SP_EL0, FIQ
VBAR+0x180  b .              ← Current EL with SP_EL0, SError
VBAR+0x200  b .              ← Current EL with SP_ELx, Synchronous   ← ★ 落ちた先
VBAR+0x280  stp x29, x30,…   ← Current EL with SP_ELx, IRQ
VBAR+0x300  stp x29, x30,…   ← Current EL with SP_ELx, FIQ
VBAR+0x380  b .              ← Current EL with SP_ELx, SError
VBAR+0x400  b 0x10003874     ← Lower EL (AArch64), Synchronous
```

`SPSR_EL1` の M が `0x5`（EL1h = SP_ELx）なので、落ちた先は `+0x200` で一致する。
cdboot の（初期の）ベクタ表は、**現 EL の同期例外と SError のスロットを `b .` のスタブ**にしており、
下位 EL のスロットだけ実ハンドラへ飛ぶ。つまり「回復不能なプログラム例外が起きた」という意味になる。

### 3.3 例外を起こした命令は `PMCR_EL0` の読み出し

ELR_EL1（`cdboot.pdb+0xb75e8`）の逆アセンブル:

```
13e6c25d4:  bl    0x13e676b18
13e6c25d8:  …
13e6c25e4:  str   w8, [x24, #0x758]
13e6c25e8:  mrs   x8, PMCR_EL0        ← ★ ESR EC=0 でここにトラップした
13e6c25ec:  orr   x9, x8, #0x10
13e6c25f0:  tbnz  w9, #0x0, …
13e6c2600:  msr   PMCNTENCLR_EL0, x8
13e6c2608:  msr   PMOVSCLR_EL0, x8
13e6c2610:  msr   PMINTENCLR_EL1, x8
13e6c261c:  msr   PMCR_EL0, x8
```

LR が `+0xb75d4`（`bl` の直後）なのも整合する。cdboot は **PMU（Performance Monitor）を
初期化しようとして `PMCR_EL0` を読んだ**。

### 3.4 なぜ `mrs PMCR_EL0` が undefined instruction になったか

VMM は V4e の決定で `ID_AA64DFR0_EL1.PMUVer`（bits 11:8）を 0 に落としてゲストに渡している
（`main.swift` の「V4e decision (c)」）。PMUVer=0 は「PMU は実装されていない」の意味なので、
ゲストの `mrs PMCR_EL0` は **undefined instruction** になる。これは仕様どおりの正しい挙動で、
ゲスト側（cdboot）が「PMU が無い」ことを想定していないのが直接の原因。

前回の記録で「システムレジスタのトラップ 0 件」だったのは、**トラップ（EC=0x18）ではなく
undefined instruction（EC=0x00）として上がってくる**ため。VMM の `handleException` は EC=0x00 を
`default:` で受け、「unhandled exception」を出して `.stop` を返す設計だったが、
今回は**ゲストが自分で例外を取って**（HVF はゲストの VBAR に配送する）`b .` に落ちたので、
VMM からは何も見えず「ハング」に見えていた。

### 3.5 仮説の採否

| 仮説 | 判定 | 根拠（実測値） |
| --- | --- | --- |
| (a) 仮想タイマー（PPI 27）が届いていない／止まっている | **棄却** | `CNTV_CTL_EL0 = 0x5` → ENABLE=1, **IMASK=0**, ISTATUS=1。`CNTV_CVAL − CNTVCT` は **−1.04e9 〜 −2.48e9**（常に負＝期限切れ）。GICR `ISPENDR0 = 0x08000000`（**PPI 27 が pending**）、`ISACTIVER0 = 0`（未処理）、`ISENABLER0 = 0x6c000000`（PPI 26/27/29/30 有効）、`ICC_PMR_EL1 = 0xf8`（マスクしていない）。**タイマーは鳴っており、GIC も保留している。** 届かないのは `SPSR_EL1.I = 1`（IRQ マスク）で `b .` を回っているから。 |
| (b) bootmgr がプロトコル（SimpleTextInputEx 等）を待つビジーループ | **棄却** | 100 % の PC が `b .` 1 命令で、メモリもレジスタも読まない。プロトコル待ちなら `ldr`/`cmp`/`b.ne` の列になる。`ESR EC=0x00` という「例外が起きた」証拠とも合わない。 |
| (c) xHCI の非同期割り込み転送のせいで edk2 のタイマー処理が戻らない | **棄却** | ハング中、USBSTS/ERDP/DB へのアクセスは**サンプル窓で 0 回**（MMIO 統計でも上位は前回と同じ値で頭打ち）。ホット PC は cdboot の PMU 初期化であって xHCI ではない。 |
| **(d) PMU を広告していないための undefined instruction（新規）** | **採用** | 上記 3.1〜3.4。さらに `VMM_PMU_VER=1`（PMUVer を 1 に）で**ハングが消え**、cdboot が戻って edk2 の BDS に帰り、**`Press any key to boot from CD or DVD......` が出た**（`v4f-pmu1.png`）。 |

### 3.6 PMUVer=1 にすると何が変わるか（対照実験）

`v4f-pmu1`（`VMM_PMU_VER=1`）:

- ID_AA64DFR0_EL1 は `0x10305006` → `0x10305106`（PMUVer 1）。HVF は**受け付けた**。
- PC は分散し（413 サンプルで 17 種類）、最多でも `ArmCpuDxe.dll+0x3a04` の 92.3 %
  （381 / 413）。**`b .` は 0 件で、`cdboot.pdb` の PC は 1 件も出ない**。
  cdboot のイメージ自体は RAM に残っている（`base=0x13e60a000`）が、
  **そのコードはもう走っていない**（＝実行を終えて edk2 に返った）。
- 画面は `Press any key to boot from CD or DVD......`（`v4f-pmu1.png`）。
  前回ノートで「出ない」と記録されていたまさにその画面である。
- タイマー: `CNTV_CTL=0x1`（ISTATUS=0）、`delta` が**正**（+3.2e4 〜 +1.3e5）で
  「次に来る予定」の状態に戻り、`ISPENDR0=0`。**タイマーは正常に回っている。**
- キーを送らずに待つと 5 秒でタイムアウトし `BdsDxe: No bootable option or device was found.`
  → `Boot Manager Menu` に落ちる。つまり cdboot は「キーが押されなかった」と正しく判断して戻っている。

> 注: 「Press any key」にキーを間に合わせる実験（`v4f-pmu2`〜`4`）は、
> 窓が 5 秒しかなく送信が間に合わず、いずれもタイムアウト後のメニューに落ちた。
> **cdboot が動き出したこと**の確認が目的なので、ここでは深追いしない。

### 3.7 前回の MMIO の PC は何だったか

`0x13f2f37c8` / `0x13f2f37d8` は `CpuMmio2Dxe.dll`（base `0x13f2f2000`, size `0x4000`）の
`+0x17c8` / `+0x17d8` だった。これは cdboot ではなく **edk2 の DXE ドライバ**で、
`VMM_PMU_VER=1` の実行でも 2.2 % だけ現れる（`ArmCpuDxe` と並ぶ通常の DXE 活動）。
前回「USBSTS を読み続けている」と読めたのは、**ハング地点ではなく、ハングとは別の
DXE の活動が MMIO で可視化されていただけ**だった。サンプラーを入れて初めて、
ハングの実体（`b .`）が見えた。

## 4. 結論

- ハングの実体は **cdboot（`BOOTAA64.EFI`）の `mrs x8, PMCR_EL0` が undefined instruction になり、
  その同期例外が edk2 の `b .` スタブ（VBAR+0x200）に落ちて、IRQ マスクのまま永久ループ**している状態。
- 引き金は VMM が **`ID_AA64DFR0_EL1.PMUVer = 0`（PMU 無し）を広告している**こと。
  cdboot は PMU の有無を確認せずに `PMCR_EL0` を触る。
- これは「待ち」ではなく「死」。タイマーも GIC も正常（PPI 27 pending、IMASK=0、PMR=0xf8）で、
  IRQ マスクのせいで届いていないだけ。
- **PMUVer を 1 にするとハングは消え、cdboot は `Press any key to boot from CD or DVD` を出す。**

## 5. 直し方の案（実装はしない）

### 案 1（推奨）: PMU を広告し、PMU レジスタを実装する

`Sources/vmm/main.swift` の「V4e decision (c)」（`runVirtualCPU` 内、`ID_AA64DFR0_EL1.PMUVer` を
0 に落としている箇所）を、**PMUVer=1 を広告する**ように変える。

- HVF は `hv_vcpu_set_sys_reg(ID_AA64DFR0_EL1, …PMUVer=1…)` を受け付ける（実測）。
- ただし広告した以上、`PMCR_EL0` / `PMCNTENCLR_EL0` / `PMOVSCLR_EL0` / `PMINTENCLR_EL1` /
  `PMCCNTR_EL0` などを**トラップして意味のある値を返す**必要がある。
  現状の `handleSystemRegisterTrap` は「reads return 0, writes are ignored」なので、
  `PMCR_EL0` に E ビット（enable）を立てても 0 に戻り、cdboot が別の理由で止まる可能性がある。
  → `vmm_research/notes/` の PMU 節に、`PMCR_EL0` のビット（E/D/C/P/X/DP/LC/NT）と
  `PMCCNTR_EL0` の進み方（`CNTVCT_EL0` と同じ時間ベースでよい）を決めて書く。
- `CpuExceptionHandlerLib` の `b .` に落ちる経路そのものは残るので、
  **EC=0x00 をログに出す**（下の案 3）のも併せて行う。

### 案 2（最小）: PMUVer=0 のまま、`PMCR_EL0` だけ「読める」ようにする

PMUVer=0 を保ちつつ、`HCR_EL2.TPM` / `MDCR_EL2.TPMCR` の設定で `PMCR_EL0` へのアクセスを
**EC=0x18 のシステムレジスタトラップに変える**（undefined instruction にしない）。

- `handleSystemRegisterTrap` の `isPerformanceMonitorRegister` は既に PMU レジスタを認識して
  0 を返す実装なので、トラップにできれば**そのまま動く**。
- 変更点は `runVirtualCPU` の初期化で `HV_SYS_REG_HCR_EL2` / `HV_SYS_REG_MDCR_EL2` を書くこと
  （`hv_vcpu_types.h` に両方ある）。
- リスク: EL2 を有効にしないと `HCR_EL2` / `MDCR_EL2` が効かない可能性がある。
  V4e は「EL2 stays disabled」と決めているので、その決定と衝突する。**要検証**。

### 案 3（必須の観測改善）: EC=0x00 を「ゲストの例外」として記録する

`handleException` の `default:` が `unhandled exception … .stop` を出すのは、
HVF がゲストへ配送せず VMM に上げた場合だけ。今回はゲストが自分で取ったので VMM からは
見えなかった。**ゲストが `b .` に落ちたことを検出できるようにする**には、たとえば
`VMM_TRACE_PC` 相当の軽い巡回（一定間隔で PC が同じ値のまま動かない vCPU を報告）を
常設の診断として残すのが有効。今回のサンプラーはそのまま流用できる。

## 6. 次の一手

1. 案 1 を実装する場合、まず `PMCR_EL0` の読み書きを「E ビットを保持する」形にし、
   `PMCCNTR_EL0` を `CNTVCT_EL0` と同じレートで進める。cdboot が PMU を初期化し終えるかを見る。
2. `Press any key to boot from CD or DVD` にキーを間に合わせる仕組み（起動直後から
   0.5 秒間隔でスペースを送り続ける）を用意し、Windows のブートローダが次にどこまで行くかを見る。
3. 案 2 を試す場合は、`HCR_EL2` / `MDCR_EL2` が EL2 無効のまま効くかを先に確かめる
   （効かなければ案 1 に一本化）。
4. サンプラーは `v4f-sampler.patch` として保存した。`VMM_SAMPLE_START` / `VMM_SAMPLE_SECONDS`
   で窓を切り、`VMM_PMU_VER` で比較実験ができる。

## 7. 成果物

- この文書: `scratchpad/v4f-windows-hang-draft.md`
- サンプラーのパッチ: `scratchpad/v4f-sampler.patch`（`git diff` の出力、655 行）
- 実行スクリプト: `scratchpad/v4f-hang-run.sh`
- ログ: `v4f-hang.log`（本命, 561 サンプル）、`v4f-hang3.log`（イメージ同定の最終確認）、
  `v4f-baseline.log`（再現性）、`v4f-hang4.log`（PMU 広告の可否）、
  `v4f-pmu1.log` / `v4f-pmu2.log` / `v4f-pmu3.log` / `v4f-pmu4.log`（PMUVer=1 の対照実験）
- 画面: `v4f-pmu1.png`（`Press any key to boot from CD or DVD......` が出た証拠）
