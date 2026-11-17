# vmm_research ノート索引

- [v4-design.md](v4-design.md) — V4 設計: Windows Setup までの段階（V4a fw_cfg+ACPI+SMBIOS+MSI 〜 V4f）
- [v4-interfaces.md](v4-interfaces.md) — V4a 部品間インターフェース（固定）
- [v4b-ramfb.md](v4b-ramfb.md) — V4b 設計: ramfb（GOP フレームバッファ）と PNG 書き出し
- [v4c-nvme.md](v4c-nvme.md) — V4c 設計: NVMe コントローラと PCI の MSI-X
- [v4-research-fwcfg-acpi.md](v4-research-fwcfg-acpi.md) — 調査原文: fw_cfg・ACPI loader・ramfb・SMBIOS
- [v4-research-windows.md](v4-research-windows.md) — 調査原文: Windows ARM64 の ACPI・MSI（HVF は GICv2m 形式）・PMU・既知の問題
- [v4-smp.md](v4-smp.md) — V4 準備: 複数 vCPU（成功）
- [v3-uefi-boot.md](v3-uefi-boot.md) — V3 成功: edk2 が起動、変数が残り、EFI 経由で Linux がシェルまで。第 2 判断点（Windows までの残り）
- [v3-design.md](v3-design.md) — V3 設計: edk2 ArmVirtQemu を自作 VMM で起動（cfi-flash・PL031・ファームウェア起動モード）
- [v3-interfaces.md](v3-interfaces.md) — V3 部品間インターフェース（固定）
- [v2-pcie-virtio-blk.md](v2-pcie-virtio-blk.md) — V2 成功: PCIe + virtio-blk で md5 一致・書き込み確認、WFI は HVF 内で処理（アイドル時の CPU 使用率 0.1%）
- [v2-design.md](v2-design.md) — V2 設計: PCIe（ECAM）+ virtio-pci + virtio-blk、メモリ配置の改訂
- [v2-interfaces.md](v2-interfaces.md) — V2 部品間インターフェース（固定）
- [v1-linux-boot.md](v1-linux-boot.md) — V1 成功: 自作 VMM で Linux 6.18 がシェルまで起動（委託 1 回・差し戻し 0）
- [v1-design.md](v1-design.md) — V1 設計: メモリ配置・Device Tree・PSCI・部品分割
- [v1-interfaces.md](v1-interfaces.md) — V1 部品間インターフェース（固定）
- [v0-hvf-minimal-vcpu.md](v0-hvf-minimal-vcpu.md) — V0 成功: HVF で vCPU 実行・MMIO/HVC の exit を確認、GICv3 は HVF 提供
- [plan.md](plan.md) — 自作 VMM 研究計画（段階 V0〜V4 と判断基準）
