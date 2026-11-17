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
- DSDT の `_CCA` は **1（コヒーレント）**で正しい（下の追記。`_CCA=0` にした 6212e27 は不要だった）

## 追記（2026-11-17 夜）: PCI0 の `_CCA` は 1 に戻した

### ことの経緯

NVMe（V4c）の統合で Linux の `nvme` が `Identify Controller failed (2)` で落ちたとき、6212e27 で DSDT の `PCI0` を `_CCA=0`（非コヒーレント）に変えた。同じコミットで admin キュー（キュー 0）の完了割り込みを出す修正も入っており、**両者を取り違えていた**。

`_CCA` の調査（`r-cca.out`）の結論:

- **`_CCA=0` の変更は不要だった。** 真因は admin キューの割り込みが無かったこと。admin キューの修正を入れたまま `_CCA` だけを 1 に戻す実験で NVMe は正常に動いた（その状態が e29747e、テストは 4a63a89）
- **棄却済み: 「`_CCA=0` でキャッシュの古い値を読んだ」**（HVF はゲスト RAM を通常のキャッシュ可能メモリとして同じコヒーレントな CPU 上にマップするので、VMM がゲスト RAM を読む経路はコヒーレント。実際 `_CCA=1` で stale なゼロは出ない）

### 失敗時のログ（6212e27 より前。`_CCA=1` で admin キューの割り込み無し）

```
[   70.640377] nvme nvme0: I/O tag 20 (1014) QID 0 timeout, completion polled
[   70.640377] nvme nvme0: Identify Controller failed (2)
[   70.650382] nvme 0000:00:02.0: probe with driver nvme failed with error -5
```

`QID 0 timeout` は admin キュー（キュー 0）のタイムアウト。ドライバから見ると Identify は最後まで完了せず、MSI-X のベクタ 0 を有効にしたのに割り込みが来ないまま待ち切って、ポーリングに落ちた形（調査報告の表現: "Identify never completed from the driver's point of view"）。古いデータを読んだ症状ではない。

ただし、この失敗時のログ（`nvme-boot4.log`）には別の実験も混ざっている。MSI のアドレスに +80 して INTID 160 を送る版で、`hv_gic_send_msi(address 0x8020040, intid 160) failed with 0xfae94003`（MSI の範囲は 80〜143 なので 160 は外）を出していた。だからこの 1 本だけでは切り分けが弱い。

同じ症状は、その実験を入れていない修正前のログにも、`intid 160` の行なしで出ている（`nvme-boot2.log` は `[   91.122864] nvme nvme0: I/O tag 8 (1008) QID 0 timeout, completion polled`、`nvme-boot3.log` は `[   70.642184] nvme nvme0: I/O tag 16 (1010) QID 0 timeout, completion polled`。どちらも直後に `Identify Controller failed (2)`）。決め手は、admin キューの修正だけを入れて `_CCA` を 1 に戻した下の A/B（成功）と、管理キューがベクタ 0 を叩くことの単体テスト（`adminCompletionSignalsVectorZero`）。

### `_CCA=1` に戻した状態のログ（e29747e、admin キューの修正あり）

```
[   50.766496] nvme nvme0: pci function 0000:00:02.0
[   50.772534] nvme nvme0: 2/0/0 default/read/poll queues
 15:          9    0   GICv2m-PCI-MSIX-0000:00:02.0   0 Edge   nvme0q0
 16:          1    0   GICv2m-PCI-MSIX-0000:00:02.0   1 Edge   nvme0q1
 17:          0    0   GICv2m-PCI-MSIX-0000:00:02.0   2 Edge   nvme0q2
~ # busybox dd if=/dev/nvme0n1 bs=1M count=64 2>/dev/null | busybox md5sum
78a0a646ed42539d9a5d2bce4ef0c9af  -    <- ホストの md5 -q と一致
```

64 MiB の読み出しがホストのファイルとバイト単位で一致し、`dmesg` に `Identify Controller failed` は 1 行も無い。

### `_CCA` は 1 が正しい理由

- **Linux arm64**: `_CCA` はバスマスタに対して必須で、実態（この VM の DMA はコヒーレント）どおり 1 を宣言する。QEMU の `virt` も PCIe ルートに `_CCA=1` を出す
- **Windows ARM64**: `AllocateCommonBufferEx` の資料が明示するとおり、`_CCA=0` だと OS はドライバが要求したキャッシュ設定より ACPI を優先し、共通バッファを**キャッシュ無効の Device メモリ**にする。Device メモリは整列していないアクセスを受け付けず、多くのカーネルルーチンが入力に取れない。stornvme の管理キュー・I/O キューは storport の共通バッファなので、`_CCA=0` は遅く、互換性の危険もある
- VMM 側で DMA のためにやることは無い（キャッシュ維持も stage-2 の属性操作も不要）

## 次の一手 / 未検証事項

- virtio-blk はまだ INTx（ドライバが MSI-X を有効にしていない。virtio-pci に MSI-X が無いため）。NVMe（V4c）で MSI-X を使う（済み。`v4c-nvme.md`）
- DSDT に `_OSC` が無い（`platform retains control of PCIe features (AE_NOT_FOUND)`）。Windows のために足す
- PPTT が無い（CPU とキャッシュの構成は不正確でよい）
- `.build/debug/vmm` を直接起動すると、`swift build` が entitlement 無しで署名し直すので `hv_vm_create` が失敗する。必ず `run-firmware.sh` を使う
