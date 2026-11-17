# V3 設計: edk2（ArmVirtQemu）を自作 VMM で起動する

## 目的 / 仮説

QEMU virt 用にビルドされた既製の edk2（Alpine `aavmf-0.0.202605-r0`、edk2-stable202605）を自作 VMM で動かし、PL011 に UEFI Shell（無ければ Boot Manager の画面）を出す。さらにその UEFI から、virtio-blk 上の ESP にある Linux を EFI スタブで起動する。

- 検証 1: シリアルに `Shell>` か Boot Manager の画面が出る。初回起動時に変数領域が初期化され（DEBUG ビルドなら "Installing a correct one for this volume" が出る）、2 回目の起動でも変数が残っている。
- 検証 2: ESP（FAT）に `EFI/BOOT/BOOTAA64.EFI`（Alpine の `vmlinuz-virt`。EFI zboot の PE）と `initramfs-virt` を置いたディスクを渡し、Shell から `fs0:\EFI\BOOT\BOOTAA64.EFI initrd=\initramfs-virt console=ttyAMA0 rdinit=/bin/sh` を実行して busybox のシェルまで行く。Linux には UEFI が渡す DT が届く（ACPI は無い）。

## 根拠（edk2-stable202605 のソースを GLM 5.3 が調べたもの。2026-11-17）

- **コード領域**: ゲスト物理アドレス 0 に FD を置く（3 MiB）。0 番地は `b 0x1000` で、SEC と PEI はフラッシュ上でそのまま実行される。コード領域に書き込むものは無い。
- **RAM**: ベースは 0x4000_0000 固定で、128 MiB 以上が必要。`/memory` ノードは reg 1 組（16 バイト）だけにする。
- **DTB**: RAM の先頭 0x4000_0000 にちょうど置く。レジスタでは渡さない（x0 は見ない。x1 だけ Transfer List の署名 0x14a0fb10b と比べるので 0 にする）。大きさは 0x7C000 未満（SEC のスタック 0x4007_C000 より下）。
- **変数領域**: DT の `cfi-flash` ノードの reg を先頭から見て、コード FD と重ならない最初の bank を変数領域にする。中は 3 ブロック × 256 KiB（変数ストア / FTW 作業領域 / FTW 予備）。中身が 0xFF だけでも、ファームウェアが初回に自分で整形する。
- **cfi-flash の操作**（Intel / P30 のコマンド体系。16 ビットのチップ 2 枚を並べた 32 ビット幅）: すべて 32 ビットの MMIO で、コマンドは `cmd << 16 | cmd` の形に複製して書く。状態の読み出しは `0x00800080`（準備完了）を返せばよい。変数の読み出しは、読み取りモードでの普通のロードで行う。
- **PL011**: reg はちょうど 16 バイト。ファームウェアは 38400 baud（基準クロック 24 MHz）に設定する。今の PL011 モデルは baud を無視するので問題ない。
- **PL031 RTC**: 無くても Shell までは行くが、`GetTime` がすべて失敗する。最小のモデルを足す（下記）。
- **タイマ**: ファームウェアは仮想タイマ（INTID 27）だけを使うので、HVF でそのまま動く。timer ノードの interrupts は 3 セル × 4 組（48 バイト）。V1 の形のままでよい。
- **GICv3**: `arm,gic-v3` の reg を {GICD}, {GICR} の順で 16 バイトずつにする。ITS は不要。
- **PSCI**: `arm,psci-0.2` と `method = "hvc"` を見る。呼ばれるのは SYSTEM_OFF、SYSTEM_RESET、PSCI_FEATURES（引数 SYSTEM_RESET2 = 0xC400_0012）、TRNG（0x8400_0050〜0x8400_0053、0xC400_0053）。TRNG には NOT_SUPPORTED（-1）を返せばよい。
- **fw_cfg**: 無くてよい。その場合 ACPI は入らず、DT が設定テーブル（`gFdtTableGuid`）として OS に渡る。
- **PCI**: ファームウェアは自分で BAR を割り当てる。全ビット 1 を書いて大きさを読む普通の手順と、Command レジスタの読み書き（bit 0〜2）が要る。存在しない機能は 0xFFFF を返すこと（0x0001 は CRS と見なされて飛ばされる）。type-0 のホストブリッジで問題ない。I/O 窓は不要。
- **virtio**: Virtio10Dxe は vendor 0x1AF4、device 0x1040〜0x107F、revision 1 以上、subsystem ID 0x40 以上でバインドする。capability は COMMON / NOTIFY / DEVICE が要る（ISR は使わない）。virtio-blk の完了はポーリングで待つので、割り込みは不要。VirtioBlkDxe は FEATURES_OK を書いた後に読み戻して、残っていることを確かめる。`queue_size` は最大値のまま使う。
- **起動順序**: BootOrder が空なら、BDS が見つかったファイルシステムごとに `\EFI\BOOT\BOOTAA64.EFI` の起動項目を自動で作る。initrd は `initrd=` の引数で渡す（この版のビルドには LoadFile2 の initrd コマンドが無い）。

## メモリ配置（V3 で追加）

| 領域 | ベース | サイズ | 中身 |
| :--- | :--- | :--- | :--- |
| フラッシュ bank 0（コード） | 0x0000_0000 | 64 MiB 窓（中身は FD ファイルの大きさ。16 KiB に切り上げ） | `--firmware` のファイル。読み取りと実行ができる RAM として写す（`hv_vm_map` READ\|EXEC）。書き込みはデータアボートになるので、警告を出して無視する |
| フラッシュ bank 1（変数） | 0x0400_0000 | 64 MiB 窓 | `--vars` のファイル。**全アクセスを MMIO で捕まえて** CFI を模倣する（写さない）。ファイルの大きさを超える読み出しは 0xFF、書き込みは無視 |
| PL031 RTC | 0x0901_0000 | 4 KiB | SPI 2 |

ほかは V2 と同じ（GICD 0x0800_0000、PL011 0x0900_0000、GICR 0x0A00_0000、PCI 0x1000_0000〜、ECAM 0x3F00_0000、RAM 0x4000_0000）。

## ファームウェア起動モード（`--firmware`）

- `--firmware <code.fd> --vars <vars.fd>` で起動する。`--kernel` とは同時に使えない（V1/V2 の直接起動はそのまま残す）。
- `--vars` のファイルが無ければ、0xFF で埋めた 768 KiB（0xC0000）のファイルを作る。あれば読み書きできるように開き、変更はそのまま書き戻す。消去と書き込みの確定ごとに `pwrite` し、`fsync` は消去のときだけ行う。
- 起動時の CPU 状態: PC = 0、x0〜x3 = 0、PSTATE = EL1h で DAIF をすべてマスク（V1 と同じで、PC と x0 だけ違う）。カーネルと initrd は読み込まない。
- DTB は RAM の先頭 0x4000_0000 に置く。`/chosen` には `stdout-path` だけを入れ、bootargs と initrd は入れない。
- DT への追加:
  - `cfi-flash`: `/flash@0`。`compatible = "cfi-flash"`、`reg = <0 0 0 0x4000000>, <0 0x4000000 0 0x4000000>`（u64 の組）、`bank-width = 4`
  - `pl031`: `/pl031@9010000`。`compatible = "arm,pl031", "arm,primecell"`、`reg` は 16 バイト、`interrupts = <0 2 4>`、`clocks = <apb-pclk>`、`clock-names = "apb_pclk"`
- PSCI の追加:
  - `PSCI_FEATURES` は、知っている関数（VERSION、CPU_ON/OFF、SYSTEM_OFF/RESET、FEATURES）には 0、それ以外には -1 を返す（SYSTEM_RESET2 は -1）
  - TRNG と未知の HVC には -1 を返す
  - `SYSTEM_RESET` は V3 では VMM を終了させる（終了コード 0 と "reset requested"）。再起動は V4 以降で扱う

## CFI フラッシュのモデル（`CFIFlash`）

状態は「読み取りモード」と、仕掛かり中の操作 1 つ。コマンドはすべて 32 ビットの複製値（`c << 16 | c`）で届く。値だけで判断し、番地は書き込み・消去の対象にだけ使う。

| 書き込まれる値 | 意味 | 動作 |
| :--- | :--- | :--- |
| 0x00FF00FF | 読み取りモード | 読み取りモードに戻る |
| 0x00700070 | 状態の読み出し | 次の読み出しは 0x00800080 |
| 0x00500050 | 状態のクリア | 読み取りモードのまま |
| 0x00900090 | ID の読み出し | 次の読み出しは 0（ロックされていない） |
| 0x00980098 | CFI の問い合わせ | 次の読み出しは 0（edk2 は使わない。警告を出す） |
| 0x00400040 / 0x00100010 | 1 語の書き込みの準備 | 次の 32 ビットの書き込みで `backing[A..A+4) &= data` |
| 0x00E800E8 | バッファ書き込みの準備 | 次の読み出しは 0x00800080。次の書き込みは語数 − 1（複製値）、続く N 回の書き込みを集め、0x00D000D0 で AND を確定 |
| 0x00200020 → 0x00D000D0 | ブロック消去 | 番地を含む 256 KiB を 0xFF にする |
| 0x00600060 → 0x00D000D0 / 0x00010001 | ロック解除 / ロック | 何もしない |
| その他（仕掛かり中） | | 警告を出し、読み取りモードに戻る |

- 読み取りモードの読み出しは、どの幅（1/2/4/8 バイト）でも中身をそのまま返す。状態・ID の読み出しの後は読み取りモードに戻る（edk2 は必ず 0xFF を書いてから読むが、念のため）。
- `CFIFlash` はメモリ上のバイト列を持ち、変更があった範囲を呼び出し側に知らせる（`onCommit(range)`）。ファイルへの書き戻しは統合側がする。

## PL031 のモデル（`PL031`）

| オフセット | 名前 | 動作 |
| :--- | :--- | :--- |
| 0x000 | DR | 今の秒（`now() - offset`、UNIX 時刻） |
| 0x004 | MR | 読み書き（記憶するだけ） |
| 0x008 | LR | 書くとその値を今の時刻にする（offset を変える） |
| 0x00C | CR | bit 0。読み書き（既定 1） |
| 0x010 | IMSC | bit 0。読み書き |
| 0x014 | RIS | 常に 0 |
| 0x018 | MIS | 常に 0 |
| 0x01C | ICR | 書いても何もしない |
| 0xFE0〜0xFEC | PeriphID | 0x31, 0x10, 0x14, 0x00 |
| 0xFF0〜0xFFC | PrimeCellID | 0x0D, 0xF0, 0x05, 0xB1 |

時刻の取得元は init で受け取る（テストでは固定値にする）。割り込みは出さない。

## V3 で扱わないこと

- 変数領域を RAM として写して読み出しを速くすること（今は全アクセスを捕まえる。edk2 は変数を RAM にキャッシュするので、回数は少ない見込み）
- 再起動（SYSTEM_RESET で VMM を終える）、複数の vCPU、MSI、ACPI と fw_cfg
