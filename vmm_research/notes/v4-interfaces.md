# V4a 部品間インターフェース（固定）

すべて `VMMCore` モジュール（`public`）。中身の規則は `v4-design.md`。

```swift
// FwCfg.swift
public final class FwCfg: @unchecked Sendable {
    public static let registerSize: UInt64 = 0x18
    public init(memory: GuestMemory)
    /// ファイルを足す（セレクタは 0x0020 から足した順）。writable のファイルだけ DMA の WRITE を受ける
    public func addFile(_ name: String, contents: [UInt8], writable: Bool = false,
                        onWrite: ((_ contents: [UInt8]) -> Void)? = nil)
    public func fileContents(_ name: String) -> [UInt8]?
    public func read(offset: UInt64, size: Int) -> UInt64
    public func write(offset: UInt64, size: Int, value: UInt64)
}

// ACPI.swift
public struct ACPIPlatform: Sendable, Equatable {
    public var cpuCount: Int                       // GICC の数。MPIDR の affinity = 0..cpuCount-1
    public var gicDistributorBase: UInt64          // 0x0800_0000
    public var gicRedistributorBase: UInt64        // 0x0A00_0000
    public var gicRedistributorStride: UInt64      // 0x20000
    public var msiFrameBase: UInt64                // 0x0802_0000
    public var msiSPIBase: UInt32                  // 80（INTID）
    public var msiSPICount: UInt32                 // 64
    public var uartBase: UInt64                    // 0x0900_0000
    public var uartINTID: UInt32                   // 33
    public var ecamBase: UInt64                    // 0x3F00_0000
    public var busCount: Int                       // 16
    public var mmio32Base: UInt64                  // 0x1000_0000
    public var mmio32Size: UInt64                  // 0x2F00_0000
    public var intxINTIDBase: UInt32               // 35（スロット 0 ピン A）
    public init(cpuCount: Int, gicDistributorBase: UInt64 = 0x0800_0000, gicRedistributorBase: UInt64 = 0x0A00_0000,
                gicRedistributorStride: UInt64 = 0x20000, msiFrameBase: UInt64 = 0x0802_0000,
                msiSPIBase: UInt32 = 80, msiSPICount: UInt32 = 64, uartBase: UInt64 = 0x0900_0000,
                uartINTID: UInt32 = 33, ecamBase: UInt64 = 0x3F00_0000, busCount: Int = 16,
                mmio32Base: UInt64 = 0x1000_0000, mmio32Size: UInt64 = 0x2F00_0000, intxINTIDBase: UInt32 = 35)
}
public struct ACPIFiles: Sendable, Equatable {
    public var rsdp: [UInt8]         // etc/acpi/rsdp
    public var tables: [UInt8]       // etc/acpi/tables
    public var loader: [UInt8]       // etc/table-loader
}
public func buildACPI(_ platform: ACPIPlatform) -> ACPIFiles

// AML.swift — DSDT（ヘッダ込み、チェックサムのバイトは 0）。buildACPI がこれを使う
public func buildDSDT(_ platform: ACPIPlatform) -> [UInt8]
/// テストと診断用: tables の中の各テーブルの (署名, オフセット, 長さ)
public func acpiTableDirectory(_ tables: [UInt8]) -> [(signature: String, offset: Int, length: Int)]

// SMBIOS.swift
public struct SMBIOSPlatform: Sendable, Equatable {
    public var cpuCount: Int
    public var ramBase: UInt64
    public var ramSize: UInt64
    public var uuid: UUID
    public init(cpuCount: Int, ramBase: UInt64, ramSize: UInt64, uuid: UUID)
}
public struct SMBIOSFiles: Sendable, Equatable {
    public var anchor: [UInt8]       // etc/smbios/smbios-anchor
    public var tables: [UInt8]       // etc/smbios/smbios-tables
}
public func buildSMBIOS(_ platform: SMBIOSPlatform) -> SMBIOSFiles
```

## V4b / V4c

- ramfb: `v4b-ramfb.md` のインターフェース
- NVMe と PCI の capability への書き込み: `v4c-nvme.md` のインターフェース
