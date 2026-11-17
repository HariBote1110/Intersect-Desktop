# V4a 結果: fw_cfg + ACPI + SMBIOS + HVF の MSI 領域で、edk2 から ACPI で Linux が起動

## 目的 / 仮説

edk2（ArmVirtQemu、stable202605）が fw_cfg から ACPI と SMBIOS の表を読み込み、Linux（と後の Windows）が DT ではなく ACPI でマシンを知る。HVF の GICv2m 形式の MSI 領域を有効にしても起動が壊れない。

## 環境

- Apple M4（32 GB）、macOS 26.6.2、Xcode 26.5（Swift 6.3.2）
- ファームウェア: Alpine aavmf-0.0.202605 の `QEMU_EFI.fd`
- ディスク: V3 の ESP（chain.efi を BOOTAA64.EFI に。カーネル + initramfs、`rdinit=/bin/sh`）

## 手順

```
cd vmm_research/tools/vmm
./run-firmware.sh <vars.fd> --cpus 2 --disk <disk.img>            # ACPI
./run-firmware.sh <vars.fd> --cpus 2 --disk <disk.img> --no-acpi  # DT（fw_cfg を出さない）
```

## 結果（2026-11-17、Claude が再現を確認）

| 項目 | ACPI | `--no-acpi` |
| :--- | :--- | :--- |
| BdsDxe からカーネル起動 | ○ | ○ |
| ACPI 表 | XSDT, FACP, DSDT, APIC, GTDT, MCFG, SPCR | 無し（`ACPI: Interpreter disabled`） |
| コンソール | SPCR（pl011,mmio32,0x9000000） | DT |
| CPU | `smp: Brought up 1 node, 2 CPUs` | 同じ |
| PCI | `ACPI: PCI Root Bridge [PCI0] (domain 0000 [bus 00-0f])` | DT の ECAM |
| MSI | `GICv2m: range[mem 0x08020000-0x08020fff], SPI[80:143]` | — |
| SMBIOS | `DMI: Intersect Intersect VM/Intersect VM, BIOS 0.1 11/17/2026` | — |
| virtio-blk | `[vda] 262144 512-byte logical blocks`（INTx、INTID 36） | 同じ |

## 原因と直したこと（GLM 5.3 の調査 + Claude の確認）

1. **edk2 が BDS に届かない**: 存在しない fw_cfg 項目（selector 0x17 = FW_CFG_SETUP_SIZE）の DMA 読み出しに ERROR を返していた。edk2 の QemuFwCfgLib は ERROR で止まる（pc 0x7ed304cc で回り続ける）。読み出しと飛ばしは 0 埋めの成功に改めた（書き込みと RAM 外は ERROR のまま）。**MSI 領域は無関係だった**（実験の切り替えが MSI と fw_cfg を同じ組で有効にしていたため取り違えた。棄却済み: 「HVF の MSI 領域を設定すると edk2 が止まる」）
2. **edk2 が fw_cfg を見つける**: DT に `/fw-cfg@9020000`（`qemu,fw-cfg-mmio`、`dma-coherent`）を出す
3. **Linux が何も出さない**: chain.efi のカーネル引数に `earlycon=pl011,0x09000000` を足した（ACPI では SPCR のコンソールは pl011 のドライバが DSDT の COM0 を見つけてから有効になる）
4. **DSDT の `_CRS` がすべて壊れていた**: AML のラージリソース記述子の長さが 1 バイト（上位バイトが抜けていた）。ACPICA は `AE_AML_BAD_RESOURCE_LENGTH` で `_CRS` を読めず、ECAM の予約・コンソールが失敗して init が死んでいた。Kimi のレビューの検証中に Claude が見つけて直した（b9c3f7a）

## 結論

- V4a は達成。ACPI でも DT でも起動する
- 棄却済み: 「HVF の MSI 領域を設定すると edk2 が止まる」（原因は fw_cfg の DMA の ERROR）

## 次の一手 / 未検証事項

- virtio-blk はまだ INTx（ドライバが MSI-X を有効にしていない。virtio-pci に MSI-X が無いため）。NVMe（V4c）で MSI-X を初めて使う
- DSDT に `_OSC` が無い（`platform retains control of PCIe features (AE_NOT_FOUND)`）。Windows のために足す
- PPTT が無い（CPU とキャッシュの構成は不正確でよい）
- `.build/debug/vmm` を直接起動すると、`swift build` が entitlement 無しで署名し直すので `hv_vm_create` が失敗する。必ず `run-firmware.sh` を使う
