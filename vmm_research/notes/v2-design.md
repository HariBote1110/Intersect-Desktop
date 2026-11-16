# V2 設計: PCIe + virtio-blk でディスクを読み書きする

## 目的 / 仮説

自作 VMM に PCIe（ECAM のホストブリッジ）と、modern virtio-pci 上の virtio-blk を足し、Linux がディスクを `/dev/vda` として読み書きできるようにする。

- 検証: 中身が既知のファイル（ホストで作る 64 MiB の乱数ファイル）を `--disk` で渡し、ゲスト内で `modprobe virtio_blk; busybox md5sum /dev/vda` を実行して、ホストの md5 と一致すること。書き込み（`busybox dd` で先頭に書いて読み戻す）も確認する。
- PCIe を選ぶ理由: Windows は virtio-mmio に対応しない。V3 以降の NVMe・XHCI も PCI デバイスなので、ここで PCIe の土台を作る。

## メモリ配置（V2 で改訂。V1 の redistributor の重なりを解消）

| 領域 | ベース | サイズ | 備考 |
| :--- | :--- | :--- | :--- |
| GIC distributor | 0x0800_0000 | 64 KiB | |
| PL011 UART | 0x0900_0000 | 4 KiB | SPI 1 |
| GIC redistributor | 0x0A00_0000 | 32 MiB（`hv_gic_get_redistributor_region_size`） | 〜0x0C00_0000。サイズが 32 MiB を超えたら起動時にエラー |
| PCI MMIO ウィンドウ（32 ビット） | 0x1000_0000 | 0x2F00_0000 | 〜0x3EFF_FFFF。BAR はゲスト（Linux）が割り当てる |
| PCIe ECAM | 0x3F00_0000 | 16 MiB | バス 0〜15（1 バス 1 MiB） |
| RAM | 0x4000_0000 | 既定 1 GiB | |

I/O ポート空間と 64 ビット MMIO ウィンドウは V2 では用意しない（modern virtio-pci は I/O 空間を使わない）。

## 割り込み

- INTx（レベルトリガ）を使う。MSI は V3 以降（Windows の前に HVF の MSI 領域を調べる）。
- スロット `s` のピン `p`（1=INTA … 4=INTD）は SPI `3 + ((s + p - 1) % 4)`（INTID 35〜38）。一般的な PCI のスウィズル。
- 同じ SPI を複数デバイスが共有しうるので、ホストブリッジが SPI ごとに「アサート中のデバイス数」を数え、0 ↔ 1 以上の変化のときだけ `hv_gic_set_spi` を呼ぶ。

## Device Tree の追加・変更

- GIC ノードに `#address-cells` = 2、`#size-cells` = 2 を追加（`interrupt-map` の親ユニットアドレスが 2 セルになる）。reg は redistributor の新しいベース。
- `/pcie@3f000000`:
  - `compatible` = "pci-host-ecam-generic"、`device_type` = "pci"
  - `#address-cells` = 3、`#size-cells` = 2、`#interrupt-cells` = 1
  - `reg` = <ECAM ベース, 16 MiB>（u64s）
  - `bus-range` = <0 15>
  - `ranges` = 32 ビット MMIO の 1 組: `[0x0200_0000, 0, 0x1000_0000, 0, 0x1000_0000, 0, 0x2F00_0000]`（u32s。子アドレス 3 セル、親アドレス 2 セル、サイズ 2 セル）
  - `interrupt-map-mask` = `[0x1800, 0, 0, 7]`
  - `interrupt-map`: スロット 0〜3 × ピン 1〜4 の 16 組。各組 `[s << 11, 0, 0, p, GIC の phandle, 0, 0, 0（SPI）, spi, 4（レベル High）]`
  - `dma-coherent`（値なし）
- スロットのスウィズルは 4 周期なので、16 組でどのスロット番号にも対応できる（`interrupt-map-mask` がスロットの下位 2 ビットだけを見る）。

## PCI デバイスの配置

| スロット | デバイス |
| :--- | :--- |
| 0 | ホストブリッジ（class 0x060000。vendor 0x1AF4 / device 0x1100 を仮に使う） |
| 1 | virtio-blk（`--disk` があるとき） |

> vendor ID について: virtio デバイスの 0x1AF4 は virtio 仕様 4.1.2 の規定値。ホストブリッジの ID は研究用の仮の値で、本線に昇格させるときに正式な ID を決める。

## virtio-pci（virtio 1.2 仕様 4.1、modern のみ）

- vendor 0x1AF4、device 0x1040 + デバイス種別（block = 2 → 0x1042）、revision 1、subsystem vendor 0x1AF4、subsystem 0x0040 以上（0x1100 を使う）、class 0x018000
- BAR 0: 32 ビット MMIO、16 KiB、非プリフェッチ。中の配置:
  - 0x0000: common configuration（`virtio_pci_common_cfg`、0x38 バイト）
  - 0x1000: ISR status（1 バイト。読むとクリアされ、INTx をデアサート）
  - 0x2000: device-specific configuration
  - 0x3000: notification（`notify_off_multiplier` = 4、キュー i の `queue_notify_off` = i）
- PCI capability（vendor-specific、ID 0x09）を 4 つ: COMMON(1) / NOTIFY(2、multiplier 付き) / ISR(3) / DEVICE(4)。MSI-X は持たない（`config_msix_vector` などは 0xFFFF = NO_VECTOR を返す）
- 機能ビット: `VIRTIO_F_VERSION_1`（bit 32）を必ず提示。他はバックエンドの提示分のみ
- ステータス 0 の書き込みでリセット（全キュー無効化、ISR クリア、INTx デアサート）

## virtqueue（split、virtio 1.2 仕様 2.7）

- 記述子テーブル / available ring / used ring のアドレスは common cfg の `queue_desc` / `queue_driver` / `queue_device`
- `VIRTIO_F_EVENT_IDX` と `VIRTIO_F_INDIRECT_DESC` は提示しない（V2 では扱わない）
- 割り込みは used ring に積んだ後、available ring の `flags` に `VIRTQ_AVAIL_F_NO_INTERRUPT` が無ければ ISR bit 0 を立てて INTx をアサート
- 記述子チェーンが壊れている（範囲外、ループ = チェーン長がキューサイズを超える）場合はそのキューを止めて警告

## virtio-blk（virtio 1.2 仕様 5.2）

- 機能: `VIRTIO_BLK_F_FLUSH`（bit 9）、読み取り専用なら `VIRTIO_BLK_F_RO`（bit 5）
- 設定空間: `capacity`（u64、512 バイトセクタ数）のみ意味を持つ（他は 0）
- 要求: ヘッダ（type u32、reserved u32、sector u64）→ データ → 状態 1 バイト（デバイスが書く）
  - IN(0): 読み出し、OUT(1): 書き込み（RO なら状態 IOERR）、FLUSH(4): `fsync`、GET_ID(8): 20 バイトの ID 文字列（"intersect-vmm-disk" を NUL 詰め）
  - それ以外: 状態 UNSUPP(2)。範囲外アクセス: IOERR(1)
- I/O は `pread` / `pwrite`。used ring の長さはデバイスが書いたバイト数（データ + 状態 1 バイト）
- キューは 1 本、最大サイズ 256

## 処理の流れ（V2 は単純化）

- キューの処理は、vCPU スレッドで notify への書き込みを受けた時点で同期的に行う（I/O スレッドは V3 以降）。

## WFI / アイドル時の CPU 使用率（V1 からの宿題）

V1 では WFI の exit が 0 回、データアボートが 39 秒で 3 万回超だった。V2 の統合担当が、シェル待機中に何の MMIO アクセスが多いか（アドレス別の回数）を `--trace-mmio-stats` で出し、WFI が HVF 内部で処理されているのか、ゲストが UART をポーリングしているのかを報告する。
