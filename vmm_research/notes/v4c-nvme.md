# V4c 設計: NVMe コントローラ（MSI-X）

## 目的

Windows の標準ドライバ（stornvme）で使えるディスクを用意する。NVMe は MSI / MSI-X が前提なので、PCI の枠組みに MSI-X を足す。HVF の GICv2m 形式の MSI 枠（`v4-design.md`）に `hv_gic_send_msi` で届ける。

## PCI の枠組みへの追加（`PCI.swift`）

- `PCIDevice` に、capability 領域への構成空間の書き込みを受けるメソッドを足す。既定実装つきの extension にして、既存のデバイス（virtio-pci）は変えずに済むようにする:
  - `func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32)`（offset は capability の body の先頭からのバイト位置）
  - `func capabilityBody(capabilityIndex: Int) -> [UInt8]`（読み出しのたびに今の値を返す。既定は `capabilities[i].body`）
- ホストブリッジは、構成空間の capability の範囲への読み書きをこの 2 つに回す（id と next のバイトはホストブリッジが持つ）。

## NVMe コントローラ（`NVMe.swift`、NVM Express Base 1.4 の一部）

- PCI: vendor 0x1AF4、device 0x1101（研究用の仮の値。stornvme は class で結びつく）、revision 0、class 0x010802、subsystem 0x1AF4 / 0x1101、INTA
- BAR 0: 16 KiB、32 ビット MMIO、非プリフェッチ
  - 0x0000〜 コントローラのレジスタ
    - CAP（u64）: MQES = 255、CQR = 1、TO = 20（10 秒）、DSTRD = 0、CSS bit 37（NVM）、MPSMIN = 0、MPSMAX = 0
    - VS = 0x0001_0400
    - INTMS / INTMC（INTx のときだけ意味を持つ。マスクのビットを保持する）
    - CC（EN bit 0、CSS、MPS、AMS、SHN bits 15:14、IOSQES、IOCQES）
    - CSTS（RDY bit 0、CFS bit 1、SHST bits 3:2）
    - AQA（ASQS bits 11:0、ACQS bits 27:16）、ASQ（u64）、ACQ（u64）
  - 0x1000〜 ドアベル: `0x1000 + (2y) × 4` が SQ y の Tail、`0x1000 + (2y + 1) × 4` が CQ y の Head
  - 0x2000 MSI-X テーブル（16 エントリ × 16 バイト: Message Address u64、Message Data u32、Vector Control u32 の bit 0 がマスク）
  - 0x3000 PBA
- capability: MSI-X（ID 0x11）
  - Message Control（u16）: bits 10:0 = テーブル数 − 1 = 15、bit 14 = Function Mask、bit 15 = Enable
  - Table Offset/BIR = 0x2000 | 0、PBA Offset/BIR = 0x3000 | 0
- CC.EN が 0 → 1: AQA / ASQ / ACQ から管理キューを作り、CSTS.RDY = 1。1 → 0: すべてのキューを消して RDY = 0（リセット）。SHN ≠ 0 なら SHST = 2（完了）にする
- 管理コマンド:
  - Identify（0x06）: CNS 0 = 名前空間、1 = コントローラ、2 = 有効な名前空間の一覧、3 = 名前空間の識別記述子（NGUID 無しで空）。他は Invalid Field
  - Create I/O CQ（0x05）/ Create I/O SQ（0x01）/ Delete I/O SQ（0x00）/ Delete I/O CQ（0x04）: 物理的に連続（PC = 1）のものだけ受け付ける
  - Set / Get Features（0x09 / 0x0A）: Number of Queues（0x07）は「要求された数、ただし最大 15」を返す。Volatile Write Cache（0x06）は有効（1）。他は値を覚えて返すだけ
  - Get Log Page（0x02）: 要求された長さを 0 で埋めて返す
  - Asynchronous Event Request（0x0C）: 保留したまま完了させない（最大 4 つ）
  - Abort（0x08）: 成功（何もしない）
  - 他は Invalid Opcode
- I/O コマンド（名前空間 1、LBA 512 バイト、容量はファイルの大きさ ÷ 512）:
  - Flush（0x00）は fsync、Write（0x01）は pwrite、Read（0x02）は pread
  - Write Zeroes（0x08）と Dataset Management（0x09、デアロケート）は成功として扱う（中身は変えない）
  - 範囲外は LBA Out of Range、読み取り専用での書き込みは Write to Read Only Range、他の命令は Invalid Opcode
- データの受け渡しは PRP（PRP1 / PRP2、2 ページを超えるときは PRP2 が PRP リスト。ページは 4 KiB）。SGL は使わない
- Identify Controller の主な値:
  - VID / SSVID = 0x1AF4
  - SN = 引数の serial、MN = "Intersect NVMe"、FR = "0.1"
  - MDTS = 5（128 KiB）、VER = 0x0001_0400
  - SQES = 0x66、CQES = 0x44
  - NN = 1、ONCS = 0x000C（Write Zeroes と DSM）、VWC = 1
- Identify Namespace の主な値:
  - NSZE = NCAP = NUSE = 容量
  - NLBAF = 0、FLBAS = 0、LBAF0 の LBADS = 9
- 完了の通知:
  - CQ に 16 バイトの完了エントリを書く（DW2 = SQ Head と SQ ID、DW3 = Command ID、Phase、Status）。Phase は CQ が一周するたびに反転する
  - 割り込みが有効（IEN）なら知らせる。MSI-X が有効で、Function Mask もベクタのマスクも立っていなければ、そのベクタ（CQ を作るときの IV）のアドレスとデータで `signalMSI(address, data)` を呼ぶ。マスク中なら PBA のビットを立てて保留し、マスクが外れたときに送る
  - MSI-X が無効なら INTx を使う。どれかの CQ に未消化のエントリ（Head ≠ Tail）があり、INTMS で隠されていなければアサートし、無くなったらデアサートする
- 処理は、SQ Tail のドアベルへの書き込みを受けた vCPU のスレッドで同期的に行う（V2 の virtio-blk と同じ）

## インターフェース（固定）

```swift
public final class NVMeController: PCIDevice, @unchecked Sendable {
    public init(fileDescriptor: Int32, readOnly: Bool, memory: GuestMemory, serial: String) throws
    /// MSI-X のメッセージを送る口。統合で hv_gic_send_msi(address, data) につなぐ（data は INTID）
    public func connectMSI(_ signal: @escaping (_ address: UInt64, _ data: UInt32) -> Void)
}
```

## 検証（統合の後）

Linux（ACPI 起動、`--nvme <file>`）で次を確かめる。

- `nvme 0000:00:02.0` の認識と、`/dev/nvme0n1` の md5 がホストと一致すること
- 書き込んで読み戻すこと
- `/proc/interrupts` で MSI（GICv2m の INTID 80〜）が使われていること

## 結果（2026-11-17、統合済み・検証済み）

| 検証項目 | 結果 |
| :--- | :--- |
| ドライバのバインド | `nvme nvme0: pci function 0000:00:02.0`、`1/0/0 default/read/poll queues`、`/dev/nvme0n1` の生成 ○（`_CCA=1` の確認時の実行は `2/0/0`） |
| 読み出し（先頭 4 MiB） | ゲスト `d0681b8e20b5cf99eea10e41c72464a4` = ホスト 一致 |
| 読み出し（全体 64 MiB） | ゲスト `5520628e8f1315882dd22cced0847baf` = ホスト 一致（この回のバッキングファイルは 64 MiB の乱数で、この md5） |
| 書き込みとホストでの読み戻し | 4 MiB オフセットに 4 KiB のゼロを書き、ホストの `dd` で `620f0b67a91f7f74151bc5be745b7110`（4 KiB ゼロの md5）を確認。周辺は不変（先頭 4 MiB の md5 が変わらない） |
| MSI 割り込み | `/proc/interrupts` の `nvme0q0` / `nvme0q1` が `GICv2m-PCI-MSIX-0000:00:02.0`（INTID 80〜）。VMM 側のトレースは `[v2] nvme MSI: address=0x8020040 data(=INTID)=80` |
| virtio-blk の回帰 | `/dev/vda` 先頭 4 MiB `ee30a5825a2b448c9565815a19186c2c` = 同じ実行で使ったディスク像の先頭 4 MiB の md5 と一致 |
| edk2 からの起動 | `BdsDxe: starting Boot0002 "UEFI rsect NVMe" from PciRoot(0x0)/Pci(0x2,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00)` → `chain: starting the kernel with the initramfs` → `[    0.165783] Run /bin/sh as init process`。Linux が NVMe 上から起動する（ログの説明文は `UEFI rsect NVMe` と語が抜けた形。材料の生ログがそのままで、原因は未調査） |

`_CCA=1` の確認（`r-cca.out` の c5 実行）は別のバッキングファイル（64 MiB、ホストの md5 `78a0a646ed42539d9a5d2bce4ef0c9af`）で行っており、こちらもゲストの 64 MiB 読み出しが `78a0a646ed42539d9a5d2bce4ef0c9af` で一致した。つまり 2 つの異なるファイルで一致しており、どちらも stale なゼロは出ていない。

`_CCA` は **1（コヒーレント）**のままで正しい（`v4a-acpi-boot.md` の追記）。一時期 `_CCA=0`（6212e27）にしていたが、これは Identify の失敗の原因ではなかった。真因は admin キュー（キュー 0）の完了割り込みが出ていなかったことで、6212e27 のもう半分の修正（`interrupts=true, vector=0`）が本物の修正。`_CCA=1` に戻した e29747e の状態で、上表のとおり Identify も 64 MiB の md5 一致も確認済み。**棄却済み: 「`_CCA=1` だと Linux がキャッシュ維持を省き、VMM がゲスト RAM の古いゼロを読む」**。

キュー数が実行によって `1/0/0` と `2/0/0` に分かれたのは、vCPU の数と一致している。前者（`nvs5.log`）は `--cpus` を付けない既定の 1 vCPU で `[v2] vCPUs: 1`、後者（`c5.log`）は `--cpus 2` で `[v2] vCPUs: 2` がログに残っている。Linux の `nvme` は CPU ごとに I/O キューを要求するので、数が合うのは自然（因果の確定まではしていない）。`r-cca.out` はこれを「並行して進んでいた `NVMe.swift` の変更のせい」と書いているが、少なくとも vCPU の数で説明が付く。

### 実装で見つかった不具合

- **SQE の PRP1 / PRP2 の位置**: 実装が PRP1 / PRP2 を SQE のバイト 8–15（予約と MPTR の位置）から読んでいた。正しくはバイト 24–31 / 32–39（NVMe 1.4 §4.3）。edk2 の `NvmExpressDxe` はこれで Identify に失敗し「No bootable option」になっていた。テストのヘルパーも同じ誤ったレイアウトだったため、単体テストは緑のまま通っていた。修正して edk2 が NVMe からカーネルを読めるようになった

## 手順の注意（ゲスト側、2026-11-17 追記）

検証を再現するときの落とし穴。いずれも VMM 側の問題ではない。

- **モジュールの置き場所**: スクラッチパッドの `v4a-disk.img` の ESP には `nvme-core.ko` / `nvme.ko` が無い（`/boot` にあるのは `EFI initramfs-virt` だけ）。モジュール入りのイメージ（`nvs5-disk.img` など、それ以前の統合担当が作った写し）を使う。元のイメージは書き換えない
- **ゲストの初期化**: この initramfs の init は `/bin/sh` なので、`/proc`・`/sys`・`/boot` が未マウントのまま落ちてくる。モジュールを読む前に次が要る（アプレットは `busybox` 経由）
  ```
  busybox mkdir -p /proc /sys /boot
  busybox mount -t proc proc /proc
  busybox mount -t sysfs sysfs /sys
  busybox modprobe virtio_blk      # /dev/vda を出すため
  busybox mdev -s                 # /dev/vda1 などのノードを作る
  busybox mount -t vfat /dev/vda1 /boot
  busybox insmod /boot/nvme-core.ko
  busybox insmod /boot/nvme.ko
  busybox mdev -s                 # /dev/nvme0n1
  ```
- デバイスノードが出来る前に `mount` すると失敗する。`/dev/vda1` の出現を待つ
- `mdev -s` は `/lib/mdev/persistent-storage` から `mkdir`・`ln`・`sed`・`tr` を呼び、この initramfs には無いので `... not found` を大量に出す。ノード自体は出来るので無害
