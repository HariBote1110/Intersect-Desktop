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
