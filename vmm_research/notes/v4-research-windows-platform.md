# V4 調査ノート: Windows 11 ARM64 (build 26300) がプラットフォームに要求するもので、まだ提供していないもの

日付: 2026-11-18。前段の調査（`v4-research-windows.md`、`v4a-acpi-boot.md`、`v4-design.md`）を前提とし、
「Setup の最初の画面 → 完全インストール → インストール後の起動」の各区間で Windows が要るが
VMM がまだ出していないものに絞って洗い出した。本文の英語識別子は綴りを維持。

## 目的

- Windows 11 ARM64 (26300) の Setup とインストール後のシステムがプラットフォームに要求するが、
  VMM がまだ提供していないものを列挙する。
- それぞれについて、必要か・今の状態・最も安い対処・出典をまとめる。
- 対応に BLOCKER / LIKELY / NICE の優先度を付ける。

前提の現状（コードから確認したもの）:

- ACPI（`tools/vmm/Sources/VMMCore/ACPI.swift`）: RSDP / XSDT / FADT（rev 6、HW_REDUCED、
  PSCI_COMPLIANT|PSCI_USE_HVC、minor 3）/ MADT（rev 5、GICC×N・GICD version=3・GICR・GIC MSI Frame
  type 0xD、SPI base 80 / 64 個）/ GTDT（rev 3、GSIV 29/30/27/26、level・active high・always-on）/
  MCFG（0x3F00_0000、bus 0-15）/ SPCR（PL011）。
- DSDT（`AML.swift`）: C000..（ACPI0007）、COM0（ARMH0011）、PCI0（PNP0A08/0A03、`_SEG`/`_BBN`/`_UID`/
  `_CCA=1`/`_CBA`/`_CRS`/`_PRT` 128 項目/最小 `_OSC`）、RES0（PNP0C02、ECAM 予約）。
  電源ボタン・RTC デバイス・TPM・GED は無し。
- デバイス: ramfb（V4b、PNG 出力まで動作）、NVMe（V4c、MSI-X が GICv2m 経由で動作）、
  XHCI + USB キーボード/タブレット + USB 大容量記憶 + SCSI CD-ROM（V4d）、PL011、PL031、fw_cfg。
  ネットワークデバイスは無し。TPM は無し。
- HVF: `hv_gic_create`（GICv3、MSI 領域 0x0802_0000、INTID 80-143）、PSCI 0.2 over HVC、
  MPIDR_EL1 = 0x8000_0000|i、PMUVer=0 を告知して PMU レジスタのトラップを模倣（読み 0・書き捨て）、
  `SYSTEM_RESET` はプロセス停止（再初期化ではない）。

## 調べたこと

### 1. ACPI の表

#### 1a. PPTT（Processor Properties Topology Table）— まだ出していない

- 必要か: **おそらく必要（SBBR では必須、実運用では曖昧）**。Arm BBR (SBBR recipe) は PPTT を
  必須表のリストに載せる（DEN0044H §7.3.1.10 "PPTT … mandatory" の並び、Linux の文書も PPTT を
  「期待される表」として列挙: docs.kernel.org/arch/arm64/arm-acpi.html）。ただし QEMU `virt` が PPTT を
  出し始めたのは 6.2（2022 年）で、それ以前から Windows 11 ARM64 は QEMU `virt` にインストールできて
  いる——この実績から「Setup の起動自体には不要」と推定できる（**UNVERIFIED**: 当時のビルドと
  現行 26300 の差分は検証していない）。
- 今の状態: 出していない（`v4a-acpi-boot.md` の未検証事項にもある通り）。
- 最も安い対処: CPU 数ぶんの leaf ノードだけの最小 PPTT（キャッシュ構造なし、1 ノード = 40 バイト
  程度）を `ACPI.swift` に足す。QEMU `hw/arm/virt-acpi-build.c` の `build_pptt` が写すべき形。
- 出典: Arm DEN0044H §7.3.1.10（documentation-service.arm.com/static/661e74f45d66282bc2cf9cbc）、
  Linux docs.kernel.org/arch/arm64/arm-acpi.html、QEMU `hw/arm/virt-acpi-build.c`、
  QEMU PPTT 導入歴（**UNVERIFIED** 推定）。

#### 1b. DBG2（Debug Port Table 2）— まだ出していない

- 必要か: SBBR の必須リストに入る（Linux 文書も期待表として列挙）。ただし必要になるのは KD
  （カーネルデバッガ）接続時で、Setup の通常経路では読まれないと見られる（**UNVERIFIED**: Setup が
  DBG2 を読むという報告は見つかっていない）。
- 今の状態: 出していない。
- 最も安い対処: QEMU `build_dbg2` と同じ 1 エントリ（PL011、namespace `\\_SB.COM0`）の表を足す。
  数十行。
- 出典: Arm DEN0044H §7.3.1.10、QEMU `hw/arm/virt-acpi-build.c` (`build_dbg2`)、
  Linux docs.kernel.org/arch/arm64/arm-acpi.html。

#### 1c. IORT（IO Remapping Table）— まだ出していない

- 必要か: **GICv2m で MSI を配るなら厳密には不要、しかし実機 WoA は常に IORT を持つ**。
  IORT の ID マッピング（RC→ITS）が要るのは ITS 経路だけ。GICv2m の MSI は MADT type 0xD だけで
  記述される（ACPI 6.5 §5.2.12.16）。QEMU は `msi=gicv2m` のときでも RC ノード 1 個だけの縮退 IORT
  （COHACC=1 完全コヒーレント、Memory address size limit 64、ID マッピング 0 個）を出す
  （`hw/arm/virt-acpi-build.c` `build_iort`、`nb_nodes = 1; rc_mapping_count = 0`）。
  Windows が IORT 完全不在を許すかは **UNVERIFIED**。「QEMU と同じ形が出せば実績のある形」。
- 今の状態: 出していない（`v4-design.md` は V4a で意図的に外した）。
- 最も安い対処: QEMU 縮退形の IORT（ヘッダ + RC ノード 1 個、マッピングなし）を足す。50 行程度。
- 出典: QEMU `hw/arm/virt-acpi-build.c`（`build_iort`）、ACPI 6.5 §5.2.12.16、
  Arm DEN0049（IORT 仕様）。

#### 1d. FADT のフラグ — 既に満たしている

- 必要か: HW_REDUCED_ACPI（bit 20）と ARM Boot Architecture Flags の PSCI_COMPLIANT|PSCI_USE_HVC
  が必須（Microsoft "Hardware Requirements for SoC-based Platforms"、SBBR）。
- 今の状態: 両方入っている（`ACPI.swift` `fadtTable`）。`Preferred_PM_Profile` は 0。
- 最も安い対処: 不要。追加するとすれば `IAPC_BOOT_ARCH` の "VGA Not Present" だが ARM64 では
  VGA の概念が無く不要（MS の headless 文書は x86 向けの話）。
- 出典: learn.microsoft.com/windows-hardware/drivers/bringup/hardware-requirements-for-soc-based-platforms、
  Arm DEN0044H §7。

#### 1e. MADT / GIC のバージョン — GICv3 で正しい。GICv2 は論点外

- 必要か: Windows ARM64 の HAL は MADT を解析して GICv3 として初期化する
  （`nt!HalpInitializeInterrupts` → `nt!HalpGic3Discover`、McGarr 2026-01-02）。
  **Windows 11 ARM64 が GICv2 をサポートするか**: HAL には古い GIC（v1/v2 系）のフォールバック
  経路が残ると McGarr は書くが（"will default to checking if GICv1 is available"）、26300 で
  GICv2-only 機が動くかは **UNVERIFIED**。いずれにせよ HVF が `hv_gic_create` で提供するのは
  GICv3 だけ（GICC の Physical Base/GICV/GICH は 0、GICR 構造で redistributor を記述）で、
  VMM に GICv2 を選ぶ選択肢は無い。QEMU でも HVF は歴史的に「GICv3 + ITS 無し」であり、
  QEMU 11.x は HVF/WHPX 向けのデフォルト MSI 実装を GICv2m に切り替えた
  （qemu-arm 2025-09/11 のシリーズ、`msi=` tri-state。Maydell の投稿では
  "On Hypervisor.framework for macOS and WHPX for Windows, the provided environment
  is a GICv3 without ITS"）。
- 今の状態: GICD version=3、GICR、GICC（MPIDR=i、Performance Interrupt 23、ベース類 0）。
  `MPIDR_EL1` は `hv_vcpu_set_sys_reg` で 0x8000_0000|i、GICC の MPIDR フィールドは affinity 部の i
  だけ——ACPI の定義通り（ACPI 6.5 §5.2.12.14、ビット 31 の U は含めない）。
- 最も安い対処: 不要。GICv3+v2m の構成は Windows が実際に動く形（下記 3 参照）。
- 出典: connormcgarr.github.io/windows-arm64-interrupts、
  lists.gnu.org/archive/html/qemu-arm/2025-09/msg01148.html（Maydell）、
  lists.gnu.org/archive/html/qemu-arm/2025-07/msg01377.html（Mediouni）、ACPI 6.5 §5.2.12.14。

#### 1f. GTDT — 既に満たしている（フラグ値の再確認だけ残る）

- 必要か: EL1 物理 GSIV 30 と EL1 仮想 GSIV 27 が要る（SBBR 必須、ACPI 6.5 §5.2.24）。
  Windows は EL2 を持たないゲストとして EL1 タイマーを使う。頻度は ACPI に存在しない——
  Windows は `CNTFRQ_EL0` を読む。
- 今の状態: 4 エントリー（29/30/27/26）、flags=4（level・active high・always-on bit 2）。
  QEMU `build_gtdt` は flags=0 で NS-EL1 にだけ bit 2 を足す。フラグの正確なビット配置は
  実装時に ACPI 6.5 §5.2.24 の表で再確認する（既存の未検証事項のまま）。
- 最も安い対処: そのまま。プラットフォームタイマー（SBSA ウォッチドッグ）のエントリーは不要。
- 出典: ACPI 6.5 §5.2.24、QEMU `hw/arm/virt-acpi-build.c` (`build_gtdt`)、Arm DEN0044H。

#### 1g. SPCR — 出している（Windows には不活性）

- 必要か: Windows on Arm には PL011 のインボックスドライバが無く、SPCR を出しても COM ポートが
  生まれない（Vogtinator、v4-research §1.4）。SBBR 的には必須表だが Windows 側は読み飛ばす。
- 今の状態: rev 2 で PL011 を記述済み。Linux の earlycon には効いている。
- 最も安い対処: 不要（このままで害が無い）。
- 出典: Vogtinator の gist、Arm DEN0044H、`v4-research-windows.md` §1.4。

#### 1h. BGRT / CSRT / FPPT / WDAT — 不要

- 必要か: BGRT（ブートロゴ）・CSRT・WDAT（ウォッチドッグ）は Setup・OS 起動に要らない
  （v4-research §1.4。Microsoft は SoC 向けに CSRT を「オプション」と記載）。
- 最も安い対処: 何もしない。
- 出典: learn.microsoft.com/windows-hardware/drivers/bringup/acpi-system-description-tables、
  `v4-research-windows.md` §1.4。

#### 1i. DSDT の機器: 電源ボタン・RTC・`_OSC`・`_CCA`

- 電源ボタン（PNP0C0C）: QEMU `virt` は `_SB.PWRB` を出す（`acpi_dsdt_add_power_button`）。
  VM で Setup/OOBE に必須という報告は無い。**NICE**: 10 行の AML で足せる。
- RTC PL031: **Windows は PL031 にドライバを結び付けない**。QEMU は明示的に「UEFI ブートでは
  RTC の ACPI デバイスを意図的に作らない。UEFI が GetTime を持っているから」（`build_dsdt`
  のコメント）。Windows はブート時に UEFI の時刻を種にし、以後は自身のタイムサービス（既定では
  ネットワーク時刻同期）を使う。後述 4 参照。今の状態（DSDT に RTC 無し・PL031 は edk2 が使う）
  は QEMU と同じで正しい。
- `_OSC`: 既に最小版（Arg3 をそのまま返す）がある。Linux は `AE_NOT_FOUND` も許すが Windows の
  維持を推奨（v4a 追記）。
- `_CCA`: PCI0 に `_CCA=1` がある（v4a の調査で `_CCA=0` の巻き戻し済み）。Microsoft の
  `AllocateCommonBufferEx` の文書通り、`_CCA=0` は共通バッファを Device メモリにして
  stornvme を壊す可能性があるため、1 が正。
- 出典: QEMU `hw/arm/virt-acpi-build.c`（`build_dsdt` の RTC コメント、`acpi_dsdt_add_power_button`）、
  learn.microsoft.com/windows-hardware/drivers/ddl/wdm/nf-wdm-allocatecommonbufferex
  （v4a の引用）、`v4a-acpi-boot.md`。

### 2. TPM 2.0 と Secure Boot

- 必要か: **Setup 26300 は TPM 2.0 無しで互換性スキャンを hard-block する**。Microsoft の
  「Windows 11 requirements」は VM に対し「Secure boot capable / virtual TPM enabled」を要求と
  して書く（learn.microsoft.com/windows/whats-new/windows-11-requirements）。TPM は
  WinPE の setup UI 内のチェックであり、UEFI セキュアブートは「有効」ではなく
  「対応（capable）」でよい。
- バイパス（`HKLM\SYSTEM\Setup\LabConfig` の `BypassTPMCheck`/`BypassSecureBootCheck`/
  `BypassRAMCheck`/`BypassCPUCheck`/`BypassStorageCheck` = 1、Shift+F10 → reg add）:
  **24H2/25H2 でも機能する**という複数の 2025-2026 年の追試がある（下記出典）。ただし:
  - 25H2 の setup UI は autounattend の windowsPE パスが走る前に TPM のゲートを出す場合があり、
    自動化するなら boot.wim の SYSTEM ハイブへのオフライン注入が必要という報告がある
    （cwfrazier 2026-05）。
  - 手動（Shift+F10）なら現行でも通用する（windiskwriter #54、winkey.pro の 25H2 実測 2026-07）。
  - ARM64 での実績: Hyper-V ARM64（vTPM 未対応のため Microsoft 自身が LabConfig を案内）、
    UTM 公式ドキュメント、Vogtinator の gist、virtio-win の KB——いずれも ARM64 QEMU/UTM で
    動作済み。
- swtpm/libtpms で TPM CRB を作る場合の大まかな大きさ: QEMU の `hw/tpm/tpm_crb.c` は約 350 行
  （レジスタモデルのみ）。自作 VMM では (1) CRB の MMIO レジスタモデル（~400 行）、
  (2) swtpm への ctrl/data ソケット接着（~300-600 行）、(3) TPM2 ACPI 表（~80 バイト）と DSDT の
  TPM0（`_HID "MSFT0101"`、`_CRS`、`_STA 0xF`）、(4) edk2 側は ArmVirtQemu が `etc/tpm/config` を
  読む fw_cfg エントリで TPM を見つける（QEMU TPM 仕様書 docs/specs/tpm）。
  注意: Apple Silicon では Windows が CRB MMIO に LDP（ペアロード）を出し、この例外はハードウェア
  でデコードされずトラップできない——UTM は「読みはメモリ、書き込みは MMIO トラップ」の単一
  マッピングで解決した（j@getutm.app の qemu-devel 2023-07 パッチ）。VMM では CRB 領域を
  ゲスト RAM にマップして書き込みだけハンドルすれば同じ解決がとれる。
  合計 ~1,000 行 + 外部プロセス (swtpm) 依存。
- 最も安い対処: **LabConfig バイパスを既定経路とする（0 行）**。設計通り V5 以降に CRB+swtpm を
  回す。自動化 (autounattend) が要るなら boot.wim ハイブ注入の手順も文档化しておく。
- 出典: learn.microsoft.com/windows/whats-new/windows-11-requirements、
  learn.microsoft.com/windows-hardware/manufacture/desktop/windows-setup-command-line-options、
  github.com/TechUnRestricted/windiskwriter/issues/54（2025-12、25H2 で動作）、
  winkey.pro/old-pc-bypass-tpm-install（2026-07 実測）、cwfrazier.com（2026-05、25H2 の
  autounattend 問題）、joji.me（Hyper-V ARM64 で LabConfig）、docs.getutm.app/guides/windows、
  gist.github.com/Vogtinator、QEMU `hw/tpm/tpm_crb.c`、QEMU docs/specs/tpm、
  qemu-devel 2023-07（lists.nongnu.org/archive/html/qemu-devel/2023-07/msg02920.html）。

### 3. 割り込み: stornvme / usbxhci の MSI と GICv2m（MADT type 0xD）

- 必要か: **Windows ARM64 は GICv2m MSI フレーム（MADT type 0xD）をサポートする**。根拠は 2 つ:
  (a) 実機 WoA の Hyper-V ルートパーティションが GICv3 + GIC MSI Frame (type 0xD) で ITS 無し
  （McGarr の `!mapic`: MSI Frame 0xeffe8000、SpiBase 0x39d、SpiCount 0x24、OEMID VRTUAL）——
  動いているカーネルの HAL がこれを消費している。(b) QEMU 11.x が HVF/WHPX 向けに
  「GICv3 + GICv2m」を Windows 起動のためにデフォルト化した（qemu-arm 2025-09/11 のシリーズ、
  `msi=auto` は ITS が無いとき GICv2m に落ちる）。
  NVMe はアーキテクチャ上 MSI/MSI-X が必須で INTx は必須機能ではないため、stornvme 用には
  MSI 経路が要る（`v4-research-windows.md` §2.1。INTx 専用の NVMe を stornvme が開始するかは
  **UNVERIFIED**、頼らない）。xHCI は INTx でも動く。
- 今の状態: 全部出来ている。MADT type 0xD（base 0x0802_0000、SPI 80-143）、
  `hv_gic_config_set_msi_region_base` + `_set_msi_interrupt_range`、NVMe の MSI-X が Linux で
  `GICv2m-PCI-MSIX` として動作（`v4a-acpi-boot.md` のログ）。配線済み SPI（PL011 33、PL031 34、
  INTx 35-38）は MSI 範囲と重ならない。
- 最も安い対処: 不要。リスクは「stornvme が v2m を HAL でどう扱うか」の直接検証のみ
  （Linux で同じ経路が動いている以上、構成の誤りは無いはず）。
- 出典: connormcgarr.github.io/windows-arm64-interrupts（`!mapic` ダンプ）、
  lists.gnu.org/archive/html/qemu-arm/2025-09/msg01148.html、
  lists.gnu.org/archive/html/qemu-devel/2026-01/msg03316.html（`msi=` 導入）、
  QEMU `hw/arm/virt-acpi-build.c`（`build_madt` の type 0xD 生成）、ACPI 6.5 §5.2.12.16、
  `v4a-acpi-boot.md`（MSI-X の実測ログ）。

### 4. タイマーと時計

- 必要か:
  - `CNTFRQ_EL0`: Windows はレジスタから読む。ACPI に周波数を書く場所は無い。QEMU の HVF は
    ホストの周波度を読む時期を誤って 1GHz と 24MHz の食い違いを起こしたことがある
    （v4-research §5.1）——VMM 側で周波数を決め打ちしないことが全て。
  - GTDT の GSIV 27/30: 出している（1f）。
  - RTC: **Windows はブート後にファームウェアの時刻を使い、PL031 にドライバを結び付けない**。
    edk2（ArmVirtQemu）の `PL031RealTimeClockLib` が UEFI `GetTime` を実装し、Windows のローダーが
    それを種にする。UEFI ブートでは QEMU は意図的に RTC の ACPI デバイスを作らない（1i）。
    OS 起動後の実時刻は Windows のタイムサービス（NTP）が持つ。
  - ACPI000E（Time and Alarm Device）は、OS が RTC ハードを直接使いたい場合の ACPI の枠で、
    WoA BSP では UEFI GetTime/SetTime と `_GCP`/`_SRT`/`_GRT` を揃えて実装する
    （NXP の WoA ガイド）。VM では不要。
- 今の状態: PL031 は edk2 用に存在し動作。DSDT に RTC デバイス無し（正しい）。CNTFRQ は HVF 由来。
- 最も安い対処: 何もしない。NTP が使えるまで時計が 1970/2000 年台に見えても Setup は止まらない
  （証明書の検証でだけ影響が出る可能性はある: **UNVERIFIED**）。
- 出典: Arm AArch64 Programmer's Guide（Generic Timer、CNTPCT/CNTFRQ）、
  edk2 `ArmPlatformPkg/Library/PL031RealTimeClockLib/PL031RealTimeClockLib.c`、
  QEMU `build_dsdt` の RTC コメント、NXP コミュニティの WoA RTC ガイド
  （community.nxp.com/t5/i-MX-Processors/RTC-support-on-Windows-On-Arm/m-p/1823050）、
  learn.microsoft.com/windows-hardware/drivers/bringup/time-and-alarm-device（ACPI000E）。

### 5. 画面: ramfb と Windows Basic Display Driver

- 必要か: **GOP が残したリニアフレームバッファで Windows は表示を出せる**。Microsoft の文書:
  "BasicDisplay's primary purpose is to enable Windows to write to the display controller's linear
  frame buffer"、"On UEFI platforms, BasicDisplay inherits the linear frame buffer that is set
  during boot"（モード変更は不可）。Windows のブート環境は 1024x768 か 800x600・32/24 bit BGR
  を要求し、満たさない場合はテキストモード + 英語に落ちる（UEFI plugfest の Microsoft 資料）。
  画面が完全に無いと Windows は約 3.5 秒で死ぬ（mustafaakin、v4-research §3）。
- 今の状態: ramfb（V4b）が動作し、edk2 の Boot Manager が GOP に描くことを PNG で確認済み。
  edk2 の `QemuRamfbDxe` は 32bpp（XR24）で設定する。
- 最も安い対処: ramfb の解像度を **1024x768 以上** に固定する（既定が小さいなら引数か定数の
  変更だけ）。virtio-gpu は不要。
- 出典: learn.microsoft.com/windows-hardware/drivers/display/microsoft-basic-display-driver、
  uefi.org/sites/default/files/resources/UEFI-Plugfest-WindowsBootEnvironment.pdf、
  mustafaakin.dev（Windows on tart）、`v4-research-windows.md` §3。

### 6. その他の既知のブロッカー

#### 6a. 暖かい再起動（warm reset）— **未実装**

- 必要か: Setup はインストール途中に EFI `ResetSystem`（→ PSCI `SYSTEM_RESET`）で再起動する。
  ここで止まるという報告が複数ある（UTM #7850「install hangs at "starting BootXXXX" on the first
  guest-initiated reboot」、UTM #7648、dockur/windows #1548——最後のは aarch64 KVM なので
  hvf 固有では無い）。プロセスを終了する実装では Setup の第 2 フェーズが進まない。
- 今の状態: `psciSystemReset` は `stopEveryVCpu()` して `.stop` を返す（プロセス停止）。
- 最も安い対処: V4e の計画通り、`SYSTEM_RESET` で VM 全体を初期化し直す（`hv_gic_reset`、
  vCPU 破棄・再作成、デバイス再初期化）。またはランチャ（run-firmware.sh 側）でプロセスを
  再 exec する。いずれにせよ GIC・vCPU・タイマー・デバイスの完全なリセットが要る。
- 出典: github.com/utmapp/UTM/issues/7850、github.com/utmapp/UTM/issues/7648、
  dockur/windows #1548、`v4-research-windows.md` §5.5。

#### 6b. スケール（メモリ・CPU・ディスク）

- 必要か: Windows 11 は VM に 4 GB 以上の RAM、2 以上の vCPU、64 GB 以上のディスクを要求する
  （Microsoft の VM 要件ページ。RAM/ストレージは LabConfig でも迂回可能）。
- 今の状態: V3 由来の 128 MiB 既定（`v4-research-windows.md` §5.7）。CPU は 1-8 で指定可。
- 最も安い対処: 実行引数（--cpus 2 以上、メモリ 4 GiB、ディスク 64 GiB 以上）。コード変更は
  RAM 上限の確認程度。
- 出典: learn.microsoft.com/windows/whats-new/windows-11-requirements。

#### 6c. PMU

- 必要か: Windows は PMU レジスタを触る。PMU をエミュレーションしない Virtualization.framework
  の VM は「1 vCPU が 100% のまま永遠にハング」する（mustafaakin）。HVF では EL2 無効の間は
  PMU アクセスが全部 VMM にトラップし、EL2 を有効にすれば HVF が PMUVer に従って模倣する
  （`hv_vm_config.h`。v4-research §5.2）。Windows は GICC の Performance Interrupt GSIV 23 を
  読む（McGarr の `!mapic`、GSI 0x17 = 23）。
- 今の状態: V4e の決定 (c) として PMUVer=0 を告知し、トラップで読み 0・書き捨てを模倣済み。
  GSIV 23 は MADT に入っている。
- 最も安い対処: このままで Windows 26300 が受け入れるかの検証のみ。ハングしたら
  「EL2 有効 + 有効な PMUVer」に切り替える（`hv_vm_config_set_el2_enabled` 系 + ID レジスタ書換）。
- 出典: `Hypervisor.framework/Headers/hv_vm_config.h`、mustafaakin.dev、
  connormcgarr.github.io/windows-arm64-interrupts、`v4-research-windows.md` §5.2。

#### 6d. ID レジスタの一貫性とスレッドの固定

- 必要か: vCPU 間で MIDR/ID レジスタが違うと Windows は起動途中で死ぬことがある
  （RK3588 の異種コアでの実績。big.LITTLE のホストで vCPU スレッドを P コアに固定するのが
  定石）。HVF がコア種に依らず安定した MIDR を見せるかは **UNVERIFIED**。
- 最も安い対処: vCPU スレッドを P コアへピン止め（`thread_policy_set` / QoS class）。
- 出典: `v4-research-windows.md` §4.7（RK3588 の言及）、HV_GIC の API 契約（`hv_gic.h`）。

#### 6e. ネットワーク（OOBE 用）

- 必要か: 最初の Setup 画面には不要。**OOBE の完走にはネットワークが要る**（build 25931 以降、
  Home では常時。Vogtinator）。26300 で `OOBE\BYPASSNRO` が効くかは **UNVERIFIED**
  （24H2 で削除されたという報告あり）。
- 今の状態: ネットワークデバイスが無い。
- 最も安い対処: (a) OOBE を諦めて WinPE/自動応答で完走させる、(b) virtio-net-pci を足して
  Setup 中に virtio-win の NetKVM (ARM64) を「ドライバーの読み込み」で入れる。
  (b) は virtio-net-pci の MMIO 経路（virtio PCI はもうあるので追加は中規模）。
- 出典: gist.github.com/Vogtinator（25931 の記述）、virtio-win の KB
  （virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu.html）。

#### 6f. QEMU `virt` が Windows のために並べているもの（対照表）

- TCG では `-cpu max,pauth-impdef=on`、HVF/KVM では `-cpu host`（UTM/virtio-win ガイド）。
- `-M virt,gic-version=3` +（QEMU 11.x 以降の HVF では）`msi=auto/gicv2m`。
- `-device ramfb` または virtio-gpu-pci、`-device qemu-xhci` + `usb-kbd` + `usb-tablet`、
  `-device usb-storage`（ISO を BOT の CD として）、NVMe または virtio-blk+viostor。
- pflash 2 枚（AAVMF_CODE + VARS）、TPM は `tpm-crb-device` + swtpm か LabConfig。
- `highmem` は既定 on（RAM が 4 GB を超えると 32 bit 超に置かれる）で、Windows はそれで動く。
  我々の 4 GiB RAM はベース 1 GiB 上に置くので上限は 5 GiB——HVF は 64 bit 物理アドレスを扱うので
  問題にならない。デバイスは 32 bit MMIO 窓（0x1000_0000-0x3EFF_FFFF）に収まるため 64 bit BAR 窓は
  不要（**UNVERIFIED**: Windows の BAR 割り当てが 32 bit 窓だけの平台を許すか。QEMU の virt も
    64 bit MMIO 窓を `_CRS` に出すが、usb/nvme の BAR は 32 bit に収まる）。
- 出典: virtio-win KB、docs.getutm.app/guides/windows、gist.github.com/Vogtinator、
  qemu.org/docs/master/system/arm/virt.html、UTM #7850（逆に「無くても動いた」の対照）。

## 優先度付きの対応一覧

| # | 項目 | 優先度 | 対処 |
| :--- | :--- | :--- | :--- |
| 1 | TPM 2.0 チェック | **BLOCKER**（無いと Setup が止まる） | 既定は LabConfig バイパスを手順書化（0 行）。unattended にするなら boot.wim ハイブ注入。CRB+swtpm は V5（~1,000 行 + swtpm） |
| 2 | 暖かい再起動（SYSTEM_RESET の完全再初期化） | **BLOCKER**（Setup の第 2 フェーズ） | VM 全体の再初期化、またはランチャで再 exec |
| 3 | 4 GiB RAM / 2 vCPU / 64 GiB ディスク | **BLOCKER**（設定のみ） | 実行引数 |
| 4 | ramfb の解像度 ≥1024x768 | **BLOCKER**（ブート環境の表示要件） | 既定解像度の確認・変更のみ |
| 5 | Secure Boot capable チェック | **BLOCKER**（TPM と同じゲート） | `BypassSecureBootCheck` を LabConfig に含める（0 行）。edk2 の SB 化は不要 |
| 6 | IORT（縮退・RC のみ） | LIKELY | `ACPI.swift` に RC ノード 1 個の IORT を追加（~50 行） |
| 7 | PPTT（leaf のみ） | LIKELY | 同上（~40 行） |
| 8 | PMU の PMUVer=0 が Windows 26300 に通じるか | LIKELY | 実機検証。ダメなら EL2 有効 + PMUVer 有効化 |
| 9 | ネットワーク（OOBE 用 virtio-net + NetKVM、または自動応答で迂回） | LIKELY | virtio-net-pci を追加、または OOBE を使わない設計 |
| 10 | ID レジスタの一貫性（P コア固定） | LIKELY | vCPU スレッドのピン止め |
| 11 | DBG2（PL011 1 エントリ） | LIKELY（安いので入れる） | 表の追加（~30 行） |
| 12 | 電源ボタン（PNP0C0C） | NICE | AML 10 行 |
| 13 | ACPI000E Time/Alarm（PL031 を OS に開放） | NICE | 不要なら省略 |
| 14 | BGRT | NICE（不要） | 省略 |
| 15 | SPCR | 提供済み・Windows には不活性 | そのまま |

## 未検証事項

- Windows 11 ARM64 26300 が PPTT 完全不在を許すか（QEMU 6.2 以前の実績からの推定のみ）。
- Windows が IORT 完全不在を許すか（QEMU の縮退形が出されている実績からの推定）。
- 26300 の HAL に GICv2 コードが残るか（HVF が GICv3 しか提供しないため実害なし）。
- `stornvme` が v2m MSI を実際に使い切るか（Linux の GICv2m-PCI-MSIX の実績はあるが
  Windows の HAL 経路の直接検証は未）。INTx 専用 NVMe を stornvme が開始するかも未検証。
- PMUVer=0 + トラップ模倣で Windows 26300 が安定するか（Virtualization.framework での
  ハング報告は HVF と仕組みが違うため、実測が必要）。
- LabConfig バイパスの 26300 での動作（24H2/25H2 の実績は豊富、26300 = 25H2 系の直接の
  報告は windiskwriter #54 など）。
- ramfb の XR24 が Windows ブート環境の「32/24 bit BGR」要件を満たすか（順序は
  `PixelBlueGreenRedReserved8BitPerColor` 相当のはず——edk2 の QemuRamfbDxe の設定要確認）。
- 32 bit MMIO 窓だけの平台で Windows の BAR 割り当てが完走するか（64 bit BAR 窓を
  `_CRS` に出す必要があるか）。
- vCPU スレッドを固定しないときの HVF の MIDR 安定性。
- `OOBE\BYPASSNRO` が 26300 で有効か。
- Windows ブート環境が UEFI 変数（BootOrder）に依存する部分で、CFI flash の vars 領域の
  永続化が十分か（インストール後の再起動で BootXXXX が見えるか——warm reset と一体で検証）。
