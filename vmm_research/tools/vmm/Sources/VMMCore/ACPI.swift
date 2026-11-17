import Foundation

/// The platform details the ACPI tables describe.
public struct ACPIPlatform: Sendable, Equatable {
    /// Number of CPUs. One GICC per CPU, and MPIDR affinity values run 0..cpuCount-1.
    public var cpuCount: Int
    /// Base address of the GIC distributor.
    public var gicDistributorBase: UInt64
    /// Base address of the GIC redistributor region.
    public var gicRedistributorBase: UInt64
    /// Bytes one redistributor frame occupies.
    public var gicRedistributorStride: UInt64
    /// Base address of the GICv2m style MSI frame.
    public var msiFrameBase: UInt64
    /// First INTID the MSI frame can raise.
    public var msiSPIBase: UInt32
    /// Number of INTIDs the MSI frame owns.
    public var msiSPICount: UInt32
    /// Base address of the PL011 UART.
    public var uartBase: UInt64
    /// INTID of the UART interrupt.
    public var uartINTID: UInt32
    /// Base address of the PCIe ECAM region.
    public var ecamBase: UInt64
    /// Number of PCI buses behind the root bridge.
    public var busCount: Int
    /// Start of the 32 bit MMIO window the root bridge hands out.
    public var mmio32Base: UInt64
    /// Size of the 32 bit MMIO window.
    public var mmio32Size: UInt64
    /// INTID of the INTx line for slot 0, pin A.
    public var intxINTIDBase: UInt32

    public init(cpuCount: Int, gicDistributorBase: UInt64 = 0x0800_0000,
                gicRedistributorBase: UInt64 = 0x0A00_0000,
                gicRedistributorStride: UInt64 = 0x20000, msiFrameBase: UInt64 = 0x0802_0000,
                msiSPIBase: UInt32 = 80, msiSPICount: UInt32 = 64, uartBase: UInt64 = 0x0900_0000,
                uartINTID: UInt32 = 33, ecamBase: UInt64 = 0x3F00_0000, busCount: Int = 16,
                mmio32Base: UInt64 = 0x1000_0000, mmio32Size: UInt64 = 0x2F00_0000,
                intxINTIDBase: UInt32 = 35) {
        self.cpuCount = cpuCount
        self.gicDistributorBase = gicDistributorBase
        self.gicRedistributorBase = gicRedistributorBase
        self.gicRedistributorStride = gicRedistributorStride
        self.msiFrameBase = msiFrameBase
        self.msiSPIBase = msiSPIBase
        self.msiSPICount = msiSPICount
        self.uartBase = uartBase
        self.uartINTID = uartINTID
        self.ecamBase = ecamBase
        self.busCount = busCount
        self.mmio32Base = mmio32Base
        self.mmio32Size = mmio32Size
        self.intxINTIDBase = intxINTIDBase
    }
}

/// The three fw_cfg files edk2's AcpiPlatformDxe expects.
public struct ACPIFiles: Sendable, Equatable {
    /// `etc/acpi/rsdp`: the 36 byte RSDP, version 2.
    public var rsdp: [UInt8]
    /// `etc/acpi/tables`: every table but the RSDP, 8 byte aligned.
    public var tables: [UInt8]
    /// `etc/table-loader`: the 128 byte commands that patch the tables at boot.
    public var loader: [UInt8]

    public init(rsdp: [UInt8], tables: [UInt8], loader: [UInt8]) {
        self.rsdp = rsdp
        self.tables = tables
        self.loader = loader
    }
}

// MARK: - Common header

/// Every ACPI table starts with the same 36 byte description block.
private let acpiHeaderLength = 36

/// Builds the description block. The checksum byte stays zero: the loader fills
/// it in, because it sums the table once the pointers hold real addresses.
private func acpiHeader(signature: String, length: Int, revision: UInt8) -> [UInt8] {
    precondition(signature.utf8.count == 4, "an ACPI signature is four bytes")
    precondition(length >= acpiHeaderLength)

    var bytes = [UInt8](repeating: 0, count: acpiHeaderLength)
    bytes.replaceSubrange(0..<4, with: Array(signature.utf8))
    acpiStore32(UInt32(length), at: 4, in: &bytes)
    bytes[8] = revision
    bytes[9] = 0                                        // checksum, filled by the loader
    bytes.replaceSubrange(10..<16, with: Array("INTRSC".utf8))
    bytes.replaceSubrange(16..<24, with: Array("INTRSCVM".utf8))
    acpiStore32(1, at: 24, in: &bytes)                      // OEM revision
    bytes.replaceSubrange(28..<32, with: Array("INTR".utf8))
    acpiStore32(1, at: 32, in: &bytes)                      // creator revision
    return bytes
}

/// Returns a table of `length` bytes whose tail is zero.
private func table(signature: String, length: Int, revision: UInt8) -> [UInt8] {
    var bytes = acpiHeader(signature: signature, length: length, revision: revision)
    bytes += [UInt8](repeating: 0, count: length - acpiHeaderLength)
    return bytes
}

// MARK: - Tables

/// The XSDT holds the 64 bit addresses of every table that has one. The DSDT is
/// not among them; it is reached through the FADT.
private func xsdtTable(entryOffsets: [UInt64]) -> [UInt8] {
    let length = acpiHeaderLength + entryOffsets.count * 8
    var bytes = table(signature: "XSDT", length: length, revision: 1)
    for (index, offset) in entryOffsets.enumerated() {
        acpiStore64(offset, at: acpiHeaderLength + index * 8, in: &bytes)
    }
    return bytes
}

/// The fixed ACPI description table, reduced to what a hardware reduced
/// platform needs.
private func fadtTable(dsdtOffset: UInt64) -> [UInt8] {
    var bytes = table(signature: "FACP", length: 276, revision: 6)
    bytes[45] = 0                                       // Preferred_PM_Profile
    acpiStore32(1 << 20, at: 112, in: &bytes)               // HW_REDUCED_ACPI
    acpiStore16(3, at: 129, in: &bytes)                     // PSCI_COMPLIANT | PSCI_USE_HVC
    bytes[131] = 3                                      // minor version
    acpiStore64(dsdtOffset, at: 140, in: &bytes)            // X_DSDT
    return bytes
}

/// The MADT: one GICC per CPU, then the distributor, the redistributor region
/// and the MSI frame.
private func madtTable(_ platform: ACPIPlatform) -> [UInt8] {
    let cpuCount = platform.cpuCount
    let giccLength = 80
    let gicdLength = 24
    let gicrLength = 16
    let msiFrameLength = 24
    let length = 44 + cpuCount * giccLength + gicdLength + gicrLength + msiFrameLength

    var bytes = table(signature: "APIC", length: length, revision: 5)
    acpiStore32(0, at: 36, in: &bytes)                      // local interrupt controller address
    acpiStore32(0, at: 40, in: &bytes)                      // flags

    var offset = 44
    for index in 0..<cpuCount {
        let entry = giccEntry(index: index, length: giccLength)
        bytes.replaceSubrange(offset..<(offset + entry.count), with: entry)
        offset += entry.count
    }

    let gicd = gicdEntry(base: platform.gicDistributorBase, length: gicdLength)
    bytes.replaceSubrange(offset..<(offset + gicd.count), with: gicd)
    offset += gicd.count

    let redistributorLength = platform.gicRedistributorStride * UInt64(cpuCount)
    let gicr = gicrEntry(
        base: platform.gicRedistributorBase, length: redistributorLength, entryLength: gicrLength)
    bytes.replaceSubrange(offset..<(offset + gicr.count), with: gicr)
    offset += gicr.count

    let frame = msiFrameEntry(
        base: platform.msiFrameBase, spiBase: platform.msiSPIBase,
        spiCount: platform.msiSPICount, length: msiFrameLength)
    bytes.replaceSubrange(offset..<(offset + frame.count), with: frame)
    return bytes
}

private func giccEntry(index: Int, length: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: length)
    bytes[0] = 0x0B                                     // GICC
    bytes[1] = UInt8(length)
    acpiStore32(UInt32(index), at: 4, in: &bytes)           // CPU interface number
    acpiStore32(UInt32(index), at: 8, in: &bytes)           // ACPI processor UID
    acpiStore32(1, at: 12, in: &bytes)                      // enabled
    acpiStore32(0, at: 16, in: &bytes)                      // parking protocol version
    acpiStore32(23, at: 20, in: &bytes)                     // performance interrupt GSIV
    acpiStore64(0, at: 24, in: &bytes)                      // parked address
    acpiStore64(0, at: 32, in: &bytes)                      // physical base address
    acpiStore64(0, at: 40, in: &bytes)                      // GICV
    acpiStore64(0, at: 48, in: &bytes)                      // GICH
    acpiStore32(0, at: 56, in: &bytes)                      // VGIC maintenance interrupt
    acpiStore64(0, at: 60, in: &bytes)                      // GICR base address
    acpiStore64(UInt64(index), at: 68, in: &bytes)          // MPIDR affinity
    bytes[76] = 0                                       // power efficiency class
    acpiStore16(0, at: 78, in: &bytes)                      // SPE overflow interrupt
    return bytes
}

private func gicdEntry(base: UInt64, length: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: length)
    bytes[0] = 0x0C                                     // GICD
    bytes[1] = UInt8(length)
    acpiStore32(0, at: 4, in: &bytes)                       // GIC ID
    acpiStore64(base, at: 8, in: &bytes)
    acpiStore32(0, at: 16, in: &bytes)                      // system vector base
    bytes[20] = 3                                       // GIC version
    return bytes
}

private func gicrEntry(base: UInt64, length: UInt64, entryLength: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: entryLength)
    bytes[0] = 0x0E                                     // GICR
    bytes[1] = UInt8(entryLength)
    acpiStore64(base, at: 4, in: &bytes)
    acpiStore32(UInt32(truncatingIfNeeded: length), at: 12, in: &bytes)
    return bytes
}

private func msiFrameEntry(base: UInt64, spiBase: UInt32, spiCount: UInt32, length: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: length)
    bytes[0] = 0x0D                                     // GIC MSI frame
    bytes[1] = UInt8(length)
    acpiStore32(0, at: 4, in: &bytes)                       // frame ID
    acpiStore64(base, at: 8, in: &bytes)
    acpiStore32(1, at: 16, in: &bytes)                      // flags
    acpiStore16(UInt16(truncatingIfNeeded: spiCount), at: 20, in: &bytes)
    acpiStore16(UInt16(truncatingIfNeeded: spiBase), at: 22, in: &bytes)
    return bytes
}

/// The generic timer description table. Both counter bases are the "not
/// present" sentinel and there is no platform timer block.
private func gtdtTable() -> [UInt8] {
    let noAddress: UInt64 = 0xFFFF_FFFF_FFFF_FFFF
    // Level triggered, active high, always on.
    let timerFlags: UInt32 = 4
    var bytes = table(signature: "GTDT", length: 104, revision: 3)
    acpiStore64(noAddress, at: 36, in: &bytes)              // CntControlBase
    acpiStore64(noAddress, at: 80, in: &bytes)              // CntReadBase
    acpiStore32(29, at: 48, in: &bytes)                     // secure EL1 GSIV
    acpiStore32(timerFlags, at: 52, in: &bytes)
    acpiStore32(30, at: 56, in: &bytes)                     // non-secure EL1 GSIV
    acpiStore32(timerFlags, at: 60, in: &bytes)
    acpiStore32(27, at: 64, in: &bytes)                     // virtual EL1 GSIV
    acpiStore32(timerFlags, at: 68, in: &bytes)
    acpiStore32(26, at: 72, in: &bytes)                     // EL2 GSIV
    acpiStore32(timerFlags, at: 76, in: &bytes)
    acpiStore32(0, at: 88, in: &bytes)                      // platform timer count
    acpiStore32(0, at: 92, in: &bytes)                      // platform timer offset
    acpiStore32(0, at: 96, in: &bytes)                      // virtual EL2 GSIV
    acpiStore32(0, at: 100, in: &bytes)                     // virtual EL2 flags
    return bytes
}

/// One MCFG configuration space range covering the ECAM region.
private func mcfgTable(_ platform: ACPIPlatform) -> [UInt8] {
    var bytes = table(signature: "MCFG", length: 60, revision: 1)
    acpiStore64(0, at: 36, in: &bytes)                      // reserved
    acpiStore64(platform.ecamBase, at: 44, in: &bytes)      // base address
    acpiStore16(0, at: 52, in: &bytes)                      // segment group
    bytes[54] = 0                                       // start bus
    bytes[55] = UInt8(truncatingIfNeeded: max(platform.busCount - 1, 0))
    return bytes
}

/// The serial port console redirection table, describing the PL011.
private func spcrTable(_ platform: ACPIPlatform) -> [UInt8] {
    var bytes = table(signature: "SPCR", length: 80, revision: 2)
    bytes[36] = 3                                       // ARM PL011
    // Generic address structure: system memory, 32 bit, byte access.
    bytes[40] = 0                                       // space ID
    bytes[41] = 32                                      // bit width
    bytes[42] = 0                                       // bit offset
    bytes[43] = 3                                       // access size
    acpiStore64(platform.uartBase, at: 44, in: &bytes)
    bytes[52] = 8                                       // interrupt type: ARM GIC
    bytes[53] = 0                                       // IRQ
    acpiStore32(platform.uartINTID, at: 54, in: &bytes)     // GSIV
    bytes[58] = 7                                       // 115200 baud
    bytes[59] = 0                                       // parity
    bytes[60] = 1                                       // one stop bit
    bytes[61] = 0                                       // flow control
    bytes[62] = 0                                       // terminal type
    acpiStore16(0xFFFF, at: 64, in: &bytes)                 // PCI device ID
    acpiStore16(0xFFFF, at: 66, in: &bytes)                 // PCI vendor ID
    return bytes
}

/// The root system description pointer. Both checksums are left zero for the
/// loader to fill in, like the table checksums.
private func rsdpTable(xsdtOffset: UInt64) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 36)
    bytes.replaceSubrange(0..<8, with: Array("RSD PTR ".utf8))
    bytes[8] = 0                                        // version 1 checksum
    bytes.replaceSubrange(9..<15, with: Array("INTRSC".utf8))
    bytes[15] = 2                                       // revision
    acpiStore32(0, at: 16, in: &bytes)                      // RSDT address, unused
    acpiStore32(36, at: 20, in: &bytes)                     // length
    acpiStore64(xsdtOffset, at: 24, in: &bytes)             // XSDT address
    bytes[32] = 0                                       // extended checksum
    return bytes
}

// MARK: - Assembly

/// The order the tables appear in the tables file. The DSDT sits between the
/// FADT and the MADT, but only the FADT refers to it.
private enum TableSlot: Int, CaseIterable {
    case xsdt = 0
    case fadt = 1
    case dsdt = 2
    case madt = 3
    case gtdt = 4
    case mcfg = 5
    case spcr = 6
}

/// Builds the three files fw_cfg hands to edk2.
///
/// The tables carry placeholder offsets rather than addresses, the loader turns
/// them into addresses once the firmware has decided where the file lives, and
/// the checksums are left zero for the same reason.
public func buildACPI(_ platform: ACPIPlatform) -> ACPIFiles {
    let dsdt = buildDSDT(platform)
    let madt = madtTable(platform)
    let gtdt = gtdtTable()
    let mcfg = mcfgTable(platform)
    let spcr = spcrTable(platform)

    // The XSDT only needs its own length, which follows from the entry count.
    let xsdtLength = acpiHeaderLength + 5 * 8
    let fadtLength = 276

    var offsets: [TableSlot: Int] = [:]
    var cursor = 0

    func place(_ slot: TableSlot, length: Int) -> Int {
        let offset = alignToEight(cursor)
        offsets[slot] = offset
        cursor = offset + length
        return offset
    }

    let xsdtOffset = place(.xsdt, length: xsdtLength)
    let fadtOffset = place(.fadt, length: fadtLength)
    let dsdtOffset = place(.dsdt, length: dsdt.count)
    _ = place(.madt, length: madt.count)
    _ = place(.gtdt, length: gtdt.count)
    _ = place(.mcfg, length: mcfg.count)
    _ = place(.spcr, length: spcr.count)

    let xsdt = xsdtTable(entryOffsets: [.fadt, .madt, .gtdt, .mcfg, .spcr].map {
        UInt64(offsets[$0]!)
    })
    let fadt = fadtTable(dsdtOffset: UInt64(dsdtOffset))

    let ordered: [(slot: TableSlot, bytes: [UInt8])] = [
        (.xsdt, xsdt), (.fadt, fadt), (.dsdt, dsdt), (.madt, madt),
        (.gtdt, gtdt), (.mcfg, mcfg), (.spcr, spcr)
    ]

    var tables: [UInt8] = []
    for entry in ordered {
        precondition(alignToEight(tables.count) == offsets[entry.slot],
                     "table layout drifted from the planned offsets")
        tables += [UInt8](repeating: 0, count: alignToEight(tables.count) - tables.count)
        tables += entry.bytes
    }

    let rsdp = rsdpTable(xsdtOffset: UInt64(xsdtOffset))

    var loader: [UInt8] = []
    loader += allocateCommand(file: "etc/acpi/rsdp", alignment: 16, zone: 1)
    loader += allocateCommand(file: "etc/acpi/tables", alignment: 16, zone: 1)
    loader += addPointerCommand(
        file: "etc/acpi/rsdp", pointee: "etc/acpi/tables", offset: 24, size: 8)
    for index in 0..<5 {
        loader += addPointerCommand(
            file: "etc/acpi/tables", pointee: "etc/acpi/tables",
            offset: UInt32(xsdtOffset + acpiHeaderLength + index * 8), size: 8)
    }
    loader += addPointerCommand(
        file: "etc/acpi/tables", pointee: "etc/acpi/tables",
        offset: UInt32(fadtOffset + 140), size: 8)

    for entry in ordered {
        let offset = offsets[entry.slot]!
        loader += addChecksumCommand(
            file: "etc/acpi/tables", result: UInt32(offset + 9),
            start: UInt32(offset), length: UInt32(entry.bytes.count))
    }
    loader += addChecksumCommand(
        file: "etc/acpi/rsdp", result: 8, start: 0, length: 20)
    loader += addChecksumCommand(
        file: "etc/acpi/rsdp", result: 32, start: 0, length: 36)

    return ACPIFiles(rsdp: rsdp, tables: tables, loader: loader)
}

/// Returns every table in the tables file, in file order.
///
/// The length lives in the common header, so the directory can be walked
/// without knowing the table types in advance.
public func acpiTableDirectory(_ tables: [UInt8]) -> [(signature: String, offset: Int, length: Int)] {
    var directory: [(signature: String, offset: Int, length: Int)] = []
    var offset = 0
    while offset + acpiHeaderLength <= tables.count {
        let length = Int(acpiRead32(tables, offset + 4))
        guard length >= acpiHeaderLength, offset + length <= tables.count else { break }
        directory.append((
            signature: String(decoding: tables[offset..<(offset + 4)], as: UTF8.self),
            offset: offset, length: length))
        offset = alignToEight(offset + length)
    }
    return directory
}

private func alignToEight(_ value: Int) -> Int {
    (value + 7) & ~7
}

// MARK: - Loader commands

/// Loader commands are a 32 bit type followed by a 124 byte body, zero filled.
private let loaderCommandLength = 128

private enum LoaderCommandType: UInt32 {
    case allocate = 1
    case addPointer = 2
    case addChecksum = 3
}

private func loaderCommand(_ type: LoaderCommandType) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: loaderCommandLength)
    acpiStore32(type.rawValue, at: 0, in: &bytes)
    return bytes
}

/// Writes a NUL padded file name into a 56 byte field.
private func loaderName(_ name: String, at offset: Int, in bytes: inout [UInt8]) {
    let encoded = Array(name.utf8)
    precondition(encoded.count < 56, "a loader file name fits 56 bytes with its NUL")
    bytes.replaceSubrange(offset..<(offset + 56), with: encoded + [UInt8](repeating: 0, count: 56 - encoded.count))
}

private func allocateCommand(file: String, alignment: UInt32, zone: UInt8) -> [UInt8] {
    var bytes = loaderCommand(.allocate)
    loaderName(file, at: 4, in: &bytes)
    acpiStore32(alignment, at: 60, in: &bytes)
    bytes[64] = zone
    return bytes
}

private func addPointerCommand(
    file: String, pointee: String, offset: UInt32, size: UInt8
) -> [UInt8] {
    var bytes = loaderCommand(.addPointer)
    loaderName(file, at: 4, in: &bytes)
    loaderName(pointee, at: 60, in: &bytes)
    acpiStore32(offset, at: 116, in: &bytes)
    bytes[120] = size
    return bytes
}

private func addChecksumCommand(
    file: String, result: UInt32, start: UInt32, length: UInt32
) -> [UInt8] {
    var bytes = loaderCommand(.addChecksum)
    loaderName(file, at: 4, in: &bytes)
    acpiStore32(result, at: 60, in: &bytes)
    acpiStore32(start, at: 64, in: &bytes)
    acpiStore32(length, at: 68, in: &bytes)
    return bytes
}

// MARK: - Little endian helpers

private func acpiStore16(_ value: UInt16, at offset: Int, in bytes: inout [UInt8]) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
}

private func acpiStore32(_ value: UInt32, at offset: Int, in bytes: inout [UInt8]) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
}

private func acpiStore64(_ value: UInt64, at offset: Int, in bytes: inout [UInt8]) {
    acpiStore32(UInt32(truncatingIfNeeded: value), at: offset, in: &bytes)
    acpiStore32(UInt32(truncatingIfNeeded: value >> 32), at: offset + 4, in: &bytes)
}

private func acpiRead32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16
        | UInt32(bytes[offset + 3]) << 24
}
