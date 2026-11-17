# V4 設計: Windows 11 ARM の Setup の最初の画面まで

## 目的 / 仮説

自作 VMM で Windows 11 ARM64 の Setup の最初の画面（言語の選択）を出す。Windows は Device Tree を読まないので、ACPI を UEFI 経由で渡すことが中心になる。根拠は GLM 5.3 の調査（`v4-research-fwcfg-acpi.md`、`v4-research-windows.md`）。

## 段階（それぞれ単独で検証できるようにする）

| 段階 | 中身 | 検証（Windows 無しでできるもの） |
| :--- | :--- | :--- |
| V4a | fw_cfg（MMIO + DMA）、ACPI テーブルと loader スクリプト、SMBIOS、HVF の MSI 枠（GICv2m 形式） | edk2 が ACPI を入れ、Linux が ACPI だけで起動する（DT は渡らない）。MADT から 2 CPU、MCFG と DSDT から PCI、`_PRT` の INTx で virtio-blk、MADT の MSI 枠から GICv2m を認識 |
| V4b | ramfb（fw_cfg の `etc/ramfb`）と、画面の取り出し（PNG へ書き出す） | edk2 の Boot Manager が GOP に描かれ、PNG で確認できる |
| V4c | NVMe（MSI-X、管理キューと I/O キュー） | Linux の nvme ドライバで読み書きし、md5 が一致する |
| V4d | XHCI と USB（キーボード・タブレット・大容量記憶装置 = インストール媒体） | Linux で USB 機器が見え、USB メモリとしてつないだ ISO を読める |
| V4e | Windows 固有の対応: PMU（EL2 を有効にするか、トラップして模倣するか）、ID レジスタの整理、暖かい再起動（SYSTEM_RESET で VM 全体を初期化し直す） | Linux で再起動を繰り返しても壊れない |
| V4f | Windows 11 ARM の ISO（ユーザーが用意）から Setup の最初の画面 | 画面の PNG |

TPM は LabConfig の `BypassTPMCheck` / `BypassSecureBootCheck` で迂回する（swtpm とつなぐ方式は V5 以降）。メモリは 4 GiB、CPU は 2 以上にする。

## メモリ配置の追加

| 領域 | ベース | サイズ | 備考 |
| :--- | :--- | :--- | :--- |
| GICv2m 形式の MSI 枠（HVF） | 0x0802_0000 | `hv_gic_get_msi_region_size`（起動時に確かめる） | MSI の INTID は 80〜143（64 個）。配線済みの SPI（PL011 33、PL031 34、INTx 35〜38）と重ねない |
| fw_cfg | 0x0902_0000 | 0x18 | DT: `compatible = "qemu,fw-cfg-mmio"`、`dma-coherent` |

## V4a の部品

### fw_cfg（`FwCfg`）

QEMU の `docs/specs/fw_cfg.rst` の公開仕様に合わせる（コードは写さない）。

| オフセット | 幅 | 動作 |
| :--- | :--- | :--- |
| +0 データ | 1/2/4/8 | 選んだ項目の続きのバイトを順に返す（値はバイト列をリトルエンディアンで詰めたもの）。項目の末尾を過ぎたら 0。書き込みは無視 |
| +8 セレクタ | 2 | ビッグエンディアン。ゲストのストアを受けた値を `byteSwapped` したものが項目番号。書くとデータの位置が 0 に戻る |
| +16 DMA アドレス | 8、または 4 + 4 | ビッグエンディアン。読むとバイト列 "QEMU CFG"（64 ビットのロードで `0x4746_4320_554D_4551`）。8 バイトの書き込み 1 回か、+16（上位）と +20（下位）への 4 バイトずつの書き込みで受け取る。**下位の書き込みで実行する** |

項目:

- `0x0000` 署名: "QEMU"
- `0x0001` 機能: u32 リトルエンディアン 3（従来のインターフェースと DMA）
- `0x0019` ファイル一覧: u32 BE の件数のあとに 64 バイトの項目（u32 BE の大きさ、u16 BE のセレクタ、u16 予約、56 バイトの名前を NUL で詰めたもの）
- ファイルは足した順に 0x0020 から

DMA は、ゲスト RAM 上の 16 バイトの構造（すべて BE: u32 control、u32 length、u64 address）で受ける。

- control のビット: 0 ERROR、1 READ、2 SKIP、3 SELECT（上位 16 ビットが項目番号）、4 WRITE。処理は SELECT → READ / SKIP / WRITE の順。
- 終わったら control を 0 に書き戻す。**無い項目の READ は宛先を 0 で埋めて成功扱いにする**（QEMU と同じ。edk2 は ERROR を受けると `CpuDeadLoop` で止まる。QemuKernelLoaderFsDxe が無い項目 0x17 = FW_CFG_SETUP_SIZE などを読むため。2026-11-17 の統合で判明）。無い項目の SKIP も成功。ERROR（1）にするのは、ゲスト RAM の範囲外と、書き込めない項目への WRITE だけ。
- WRITE は書き込み可のファイルにだけ効き、今の位置から length バイトを書き換える。項目の末尾を超える部分は切り捨てる。書き換えたら、そのファイルの `onWrite` を呼ぶ。

### ACPI（`buildACPI`）

edk2 は loader の命令を処理し、葉のテーブルを `EFI_ACPI_TABLE_PROTOCOL` に入れ直す（RSDP と XSDT は edk2 が作り直す）。VMM が用意するのは fw_cfg のファイル 3 つ。

- `etc/acpi/rsdp`: RSDP v2（36 バイト）
- `etc/acpi/tables`: XSDT、FADT、DSDT、MADT、GTDT、MCFG、SPCR を 8 バイト境界で連結したもの（IORT は V4a では入れない。Windows が要るかは未確認なので、Setup で問題が出たら足す）
- `etc/table-loader`: 128 バイトの命令（u32 LE の型 + 本体）の列
  - ALLOCATE(1) を 2 つ: rsdp と tables。整列 16、zone 1
  - ADD_POINTER(2): RSDP+24 → XSDT、XSDT の各項目 → 各テーブル、FADT の X_DSDT（+140）→ DSDT。どれも 8 バイト。ポインタの位置にはあらかじめ tables 内のオフセットを入れておく
  - ADD_CHECKSUM(3): RSDP（+8 の 20 バイトの v1 チェックサムと、+32 の拡張チェックサムの 2 つ）と、各テーブル（+9）。**ファイル内のチェックサムのバイトは 0 のままにしておく**（edk2 は範囲の和をそのまま書き込むため）

テーブルの中身:

- **FADT**（rev 6、276 バイト）
  - Flags の bit 20 `HW_REDUCED_ACPI`
  - ARM Boot Architecture Flags（+129、u16）に `PSCI_COMPLIANT | PSCI_USE_HVC` = 3
  - FADT Minor Version（+131）= 3
  - X_DSDT（+140）は loader で埋める
  - DSDT（32 ビット、+40）と FACS 系は 0
- **MADT**（rev 5）
  - GICC（type 0xB、80 バイト）を CPU ごとに 1 つ: UID = i、Flags = 1、Performance Interrupt = 23、MPIDR = `0x8000_0000 | i` の affinity 部分（= i）、ベースアドレス類は 0
  - GICD（0xC、24 バイト）: ベース 0x0800_0000、GIC Version = 3
  - GICR（0xE、16 バイト）: 0x0A00_0000、長さ = 0x20000 × CPU 数
  - GIC MSI Frame（0xD、24 バイト）: ID 0、ベース = MSI 枠、Flags = 1、SPI Count = 64、SPI Base = 80
- **GTDT**（rev 3、ACPI 6.5 §5.2.24）
  - CntControlBase と CntReadBase は 0xFFFF_FFFF_FFFF_FFFF（無し）
  - 非セキュア EL1 物理 = 30、仮想 = 27、セキュア EL1 = 29、EL2 = 26。どれもレベルトリガ、active high
  - フラグ値の正確な位置は ACPI 6.5 の表で確かめる
  - プラットフォームタイマは 0 個
- **MCFG**: ECAM 0x3F00_0000、セグメント 0、バス 0〜15
- **SPCR**（rev 2）: インターフェース型 0x03（ARM PL011）、ベース 0x0900_0000、割り込み 33、115200 baud
- **DSDT**（AML。最小のエンコーダを自前で書く）
  - `\_SB.C000`〜: `_HID "ACPI0007"`、`_UID i`
  - `\_SB.COM0`: `_HID "ARMH0011"`、`_UID 0`、`_CRS` = Memory32Fixed(0x0900_0000, 0x1000) と Interrupt(Level, ActiveHigh, Exclusive){33}
  - `\_SB.PCI0`: `_HID` EISAID("PNP0A08")、`_CID` EISAID("PNP0A03")、`_SEG 0`、`_BBN 0`、`_UID 0`、`_CCA 1`、`_CBA` = 0x3F00_0000
    - `_CRS` = WordBusNumber(0〜15) と DWordMemory(0x1000_0000〜0x3EFF_FFFF、Cacheable の型は NonCacheable)
    - `_PRT` = スロット 0〜31 × ピン 0〜3 の 128 項目。各項目は `Package{ (slot << 16) | 0xFFFF, pin, Zero, GSI }`、GSI = 35 + ((slot + pin) % 4)。GSI を直接書く形で、リンクデバイスは使わない
  - `\_SB.RES0`: `_HID` EISAID("PNP0C02")、`_CRS` = Memory32Fixed(0x3F00_0000, 0x0100_0000)（ECAM を BAR の割り当てから外す）
  - `_OSC` は V4a では入れない（Windows も Linux も無しで起動する。必要になったら足す）
- OEM ID は "INTRSC"、OEM Table ID は "INTRSCVM"、Creator ID は "INTR"、OEM Revision と Creator Revision は 1

### SMBIOS（`buildSMBIOS`）

- `etc/smbios/smbios-anchor`: 64 ビットの入口構造 "_SM3_"（24 バイト、版 3.4）
- `etc/smbios/smbios-tables`: 構造体を連結したもの
  - 型 0: ベンダ "Intersect"、版 "0.1"、日付 "11/17/2026"
  - 型 1: 製造元 "Intersect"、製品 "Intersect VM"、UUID は引数
  - 型 2、型 3
  - 型 4: プロセッサ。コア数 = CPU 数
  - 型 16、型 17（容量 = RAM）、型 19（0x4000_0000〜）
  - 型 32、型 127
- 文字列表は DSP0134 のとおり（各構造の後ろに NUL 区切りの文字列、最後に NUL をもう 1 つ）

## V4a の統合（部品ができてから）

- `--firmware` のとき fw_cfg を 0x0902_0000 に置き、DT にノードを足す。ACPI と SMBIOS のファイルを登録する
- HVF の GIC 設定に MSI 枠（`hv_gic_config_set_msi_region_base`、`hv_gic_config_set_msi_interrupt_range(80, 64)`）を足す。大きさと整列は起動時に問い合わせ、0x0802_0000 に収まらなければエラーにする
- MSI 枠への MMIO は HVF が処理する（データアボートが来たら、そのアドレスと値をログに出して報告する）
- 検証: Linux の `dmesg` で ACPI のテーブル一覧、`ACPI: PCI Root Bridge [PCI0]`、MADT の 2 CPU、`GICv2m` の認識、virtio-blk の読み出し（V2 の md5）を確かめる
