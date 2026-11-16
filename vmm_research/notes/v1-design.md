# V1 設計: 自作 VMM で Linux を起動する

## 目的 / 仮説

自作 VMM（HVF + HVF の GICv3）で Alpine 3.24.4 の Linux 6.18.60（arm64 Image）を起動し、PL011 UART に busybox シェルのプロンプトを出す。

## 外部バイナリ（`vmm_research/external/alpine-3.24.4-netboot/`、git 管理外）

| ファイル | 入手元 | SHA-256 |
| :--- | :--- | :--- |
| `vmlinuz-virt` | https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/aarch64/netboot-3.24.4/vmlinuz-virt | `cd05fed9e617b5df93dc62ece9b78c422fd94e9b432a2f7c092714b139d5eef4` |
| `initramfs-virt` | 同ディレクトリ | `189402937646965374ef2df5d37f76467135179ae168c88175df2fe3e264a0b0` |
| `Image` | `vmlinuz-virt`（EFI zboot、ヘッダ 8 バイト目からの payload を gzip 展開） | 36,306,944 バイト、`text_offset` 0、`image_size` 0x22a0000 |

## メモリ配置（ゲスト物理アドレス）

| 領域 | ベース | サイズ | 備考 |
| :--- | :--- | :--- | :--- |
| GIC distributor | 0x0800_0000 | `hv_gic_get_distributor_size` | 配置の境界は `hv_gic_get_distributor_base_alignment` で確認 |
| GIC redistributor | 0x080A_0000 | `hv_gic_get_redistributor_region_size` | 境界は同様に確認。合わなければ起動時に異常終了して値を表示 |
| PL011 UART | 0x0900_0000 | 0x1000 | SPI 1（INTID 33）、レベルトリガ |
| RAM | 0x4000_0000 | 既定 1 GiB（`--memory-mib`） | |
| カーネル | RAM + 0x20_0000 | Image の `image_size` | 2 MiB 境界 + `text_offset` |
| initramfs | カーネルの後ろ、2 MiB 境界 | ファイルサイズ | |
| DTB | RAM の末尾 2 MiB の先頭 | 2 MiB 以下 | 8 バイト境界 |

## 起動時の vCPU 状態

`x0` = DTB のアドレス、`x1`〜`x3` = 0、PC = カーネルの先頭、CPSR = 0x3C5（EL1h、DAIF マスク）。vCPU は 1 つ。

## Device Tree

- `/`: `#address-cells` = 2、`#size-cells` = 2、`compatible` = "linux,dummy-virt"、`interrupt-parent` = GIC の phandle
- `/chosen`: `bootargs`、`stdout-path` = "/pl011@9000000"、`linux,initrd-start` / `linux,initrd-end`（u64）
- `/memory@40000000`: `device_type` = "memory"、`reg`
- `/cpus`: `#address-cells` = 1、`#size-cells` = 0。`cpu@0`: `device_type` = "cpu"、`compatible` = "arm,arm-v8"、`reg` = 0、`enable-method` = "psci"
- `/psci`: `compatible` = ["arm,psci-1.0", "arm,psci-0.2"]、`method` = "hvc"
- `/timer`: `compatible` = "arm,armv8-timer"、`interrupts` = 4 組（PPI 13, 14, 11, 10、フラグ 0xF04）、`always-on`
- `/intc@8000000`: `compatible` = "arm,gic-v3"、`#interrupt-cells` = 3、`interrupt-controller`、`reg` = distributor と redistributor の 2 組、`phandle`
- `/apb-pclk`: `compatible` = "fixed-clock"、`#clock-cells` = 0、`clock-frequency` = 24000000、`clock-output-names` = "clk24mhz"、`phandle`
- `/pl011@9000000`: `compatible` = ["arm,pl011", "arm,primecell"]、`reg`、`interrupts` = <0 1 4>、`clocks` = <clk clk>、`clock-names` = ["uartclk", "apb_pclk"]

根拠: Devicetree Specification v0.4、Linux の bindings（`arm,gic-v3`、`arm,armv8-timer`、`arm,pl011`、`arm,psci`）。

## PSCI（HVC、SMC Calling Convention の関数 ID は x0）

| 関数 | ID | 戻り値（x0） |
| :--- | :--- | :--- |
| PSCI_VERSION | 0x8400_0000 | 0x0001_0000（1.0） |
| CPU_SUSPEND | 0xC400_0001 | 0（何もしない） |
| CPU_OFF | 0x8400_0002 | VMM を終了 |
| CPU_ON | 0xC400_0003 | -2（INVALID_PARAMETERS。V1 は 1 CPU） |
| AFFINITY_INFO | 0xC400_0004 | 0（ON） |
| MIGRATE_INFO_TYPE | 0x8400_0006 | 2（移行不要） |
| SYSTEM_OFF | 0x8400_0008 | VMM を終了（終了コード 0） |
| SYSTEM_RESET | 0x8400_0009 | VMM を終了（終了コード 0、「reset」と表示） |
| PSCI_FEATURES | 0x8400_000A | 対応する ID なら 0、それ以外は -1 |
| その他 | | -1（NOT_SUPPORTED） |

HVC の exit では PC は既に次の命令を指している（V0 で確認）。

## 部品とファイル（並列に作る）

| ファイル | 中身 |
| :--- | :--- |
| `Sources/V1Core/FDT.swift` | 汎用の FDT（DTB）ビルダ |
| `Sources/V1Core/DeviceTree.swift` | 上の Device Tree を作る関数 |
| `Sources/V1Core/PL011.swift` | PL011 UART のレジスタモデル |
| `Sources/v1/main.swift` | HVF・GIC・メモリ・読み込み・vCPU ループ・標準入力 |

インターフェースは各ワーカーへの指示書（`vmm_research/notes/v1-interfaces.md`）で固定する。
