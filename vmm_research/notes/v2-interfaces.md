# V2 部品間インターフェース（固定）

すべて `VMMCore` モジュール（`public`）。V1 の `FDTBuilder` / `buildDeviceTree` / `PL011` はそのまま使う。

```swift
// GuestMemory.swift — ゲスト RAM（1 つの連続領域）へのアクセス。範囲外は nil / false
public final class GuestMemory: @unchecked Sendable {
    public init(base: UInt64, pointer: UnsafeMutableRawPointer, size: Int)
    public let base: UInt64
    public let size: Int
    public func contains(_ gpa: UInt64, length: Int) -> Bool
    /// 範囲内ならホストのポインタ。読み書き両用
    public func pointer(at gpa: UInt64, length: Int) -> UnsafeMutableRawPointer?
    public func read16(_ gpa: UInt64) -> UInt16?      // リトルエンディアン
    public func read32(_ gpa: UInt64) -> UInt32?
    public func read64(_ gpa: UInt64) -> UInt64?
    @discardableResult public func write16(_ gpa: UInt64, _ value: UInt16) -> Bool
    @discardableResult public func write32(_ gpa: UInt64, _ value: UInt32) -> Bool
}

// VirtQueue.swift — split virtqueue（デバイス側）
public struct VirtQueueBuffer: Equatable, Sendable {
    public var address: UInt64
    public var length: UInt32
    public var deviceWritable: Bool
}
public struct DescriptorChain: Equatable, Sendable {
    public var head: UInt16
    public var buffers: [VirtQueueBuffer]
}
public enum VirtQueueError: Error, Equatable, Sendable {
    case outOfBounds          // リングや記述子がゲスト RAM の外
    case malformedChain       // ループ（長さがキューサイズ超）、範囲外の next、INDIRECT フラグ
}
public final class VirtQueue: @unchecked Sendable {
    public init(memory: GuestMemory, size: UInt16, descriptorTable: UInt64, availableRing: UInt64, usedRing: UInt64)
    /// 未処理の available エントリがあれば 1 チェーン取り出す。無ければ nil
    public func popAvailable() throws -> DescriptorChain?
    /// used ring に (head, writtenLength) を積み、used.idx を進める
    public func pushUsed(head: UInt16, writtenLength: UInt32) throws
    /// available.flags に VIRTQ_AVAIL_F_NO_INTERRUPT が無ければ true
    public func shouldInterrupt() -> Bool
}

// PCI.swift — ECAM ホストブリッジと PCI デバイスの枠組み
public struct PCIBar: Equatable, Sendable {
    public var size: UInt64          // 2 の冪、4096 以上
    public init(size: UInt64)        // V2 は 32 ビット MMIO・非プリフェッチのみ
}
public struct PCICapability: Equatable, Sendable {
    public var id: UInt8
    public var body: [UInt8]         // id と next の 2 バイトを除いた残り
    public init(id: UInt8, body: [UInt8])
}
public protocol PCIDevice: AnyObject {
    var vendorID: UInt16 { get }
    var deviceID: UInt16 { get }
    var revisionID: UInt8 { get }
    var classCode: UInt32 { get }            // (class << 16) | (subclass << 8) | progIF
    var subsystemVendorID: UInt16 { get }
    var subsystemID: UInt16 { get }
    var interruptPin: UInt8 { get }          // 0 = なし、1 = INTA …
    var bars: [PCIBar?] { get }              // 長さ 6
    var capabilities: [PCICapability] { get } // 0x40 から順に配置、next はホストブリッジが埋める
    /// ホストブリッジが attach 時に呼ぶ。デバイスは割り込み線の状態を変えたいときに呼ぶ
    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void)
    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64
    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64)
}
public final class PCIHostBridge: @unchecked Sendable {
    /// raiseSPI(spi, level): SPI 番号（INTID - 32）の線の状態が変わったときに呼ぶ
    public init(ecamBase: UInt64, busCount: Int, mmioWindow: Range<UInt64>,
                spiForSlotPin: @escaping (Int, UInt8) -> UInt32,
                raiseSPI: @escaping (UInt32, Bool) -> Void)
    /// スロット 0 には自動でホストブリッジ機能（class 0x060000）が入る。slot は 1〜31
    public func attach(_ device: PCIDevice, slot: Int)
    /// ECAM または割り当て済みの BAR のどれかに当たれば値を返す。当たらなければ nil
    public func mmioRead(address: UInt64, size: Int) -> UInt64?
    /// 当たれば true
    public func mmioWrite(address: UInt64, size: Int, value: UInt64) -> Bool
}

// VirtioPCI.swift — modern virtio-pci トランスポート（PCIDevice を実装）
public protocol VirtioDeviceBackend: AnyObject {
    var deviceType: UInt16 { get }           // block = 2
    var deviceFeatures: UInt64 { get }       // VERSION_1 はトランスポートが足す
    var queueCount: Int { get }
    var maxQueueSize: UInt16 { get }
    func readConfig(offset: Int, size: Int) -> UInt64
    func writeConfig(offset: Int, size: Int, value: UInt64)
    /// notify を受けたキューを処理する。used に積んだら true を返す（割り込みの判断はトランスポート）
    func processQueue(index: Int, queue: VirtQueue) -> Bool
    func reset()
}
public final class VirtioPCIDevice: PCIDevice, @unchecked Sendable {
    public init(backend: VirtioDeviceBackend, memory: GuestMemory)
}

// VirtioBlock.swift — virtio-blk バックエンド
public final class VirtioBlockBackend: VirtioDeviceBackend, @unchecked Sendable {
    /// fileDescriptor は呼び出し側が開いて渡す（readOnly なら O_RDONLY）。サイズは fstat で取る
    public init(fileDescriptor: Int32, readOnly: Bool, memory: GuestMemory) throws
}
```

## 統合（`Sources/vmm/main.swift`、`Sources/VMMCore/DeviceTree.swift`）

- `MachineLayout` に PCIe 用のフィールド（`pcieECAMBase`、`pcieECAMSize`、`pcieBusCount`、`pcieMMIOBase`、`pcieMMIOSize`、`pcieINTxSPIBase` = 3）を足し、`buildDeviceTree` に `/pcie@3f000000` を足す。GIC ノードに `#address-cells` / `#size-cells` を足す
- `--disk <file>`（任意、`--disk-readonly` で読み取り専用）
- データアボートの振り分け順: PL011 → `PCIHostBridge`（ECAM と BAR）→ 未知
