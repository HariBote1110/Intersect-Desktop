#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// The platform details the SMBIOS tables describe.
public struct SMBIOSPlatform: Sendable, Equatable {
    /// Number of CPUs, used for the core count of the single processor record.
    public var cpuCount: Int
    /// Guest physical address of the first byte of RAM.
    public var ramBase: UInt64
    /// Size of guest RAM in bytes.
    public var ramSize: UInt64
    /// Identifier reported by the System Information structure.
    public var uuid: UUID
    /// Processor Version string in Type 4 (shown as the CPU name in Windows Task Manager).
    public var processorVersion: String

    public init(
        cpuCount: Int,
        ramBase: UInt64,
        ramSize: UInt64,
        uuid: UUID,
        processorVersion: String = "Intersect CPU"
    ) {
        self.cpuCount = cpuCount
        self.ramBase = ramBase
        self.ramSize = ramSize
        self.uuid = uuid
        self.processorVersion = processorVersion
    }

    /// Reads the host Mac's SoC name (e.g. "Apple M4") via `machdep.cpu.brand_string`,
    /// falling back to `"Intersect CPU"` when unavailable.
    public static func hostProcessorVersion() -> String {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else {
            return "Intersect CPU"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else {
            return "Intersect CPU"
        }
        let brand = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return brand.isEmpty ? "Intersect CPU" : brand
        #else
        return "Intersect CPU"
        #endif
    }
}

/// The two fw_cfg files edk2's SmbiosPlatformDxe expects.
public struct SMBIOSFiles: Sendable, Equatable {
    /// `etc/smbios/smbios-anchor`: the 64 bit `_SM3_` entry point.
    public var anchor: [UInt8]
    /// `etc/smbios/smbios-tables`: the concatenated structures, ending in type 127.
    public var tables: [UInt8]

    public init(anchor: [UInt8], tables: [UInt8]) {
        self.anchor = anchor
        self.tables = tables
    }
}

/// Builds the SMBIOS entry point and structure table for the platform.
///
/// The layout follows DSP0134: a 24 byte 3.4 entry point and a table of the
/// structures the design calls for, each with its formatted section followed by
/// NUL separated strings and a final NUL. Memory sizes are rounded up to the
/// granularity each field can express, so a table never under-reports RAM.
public func buildSMBIOS(_ platform: SMBIOSPlatform) -> SMBIOSFiles {
    let handles = Handles()
    let tables = tableBytes([
        biosInformation(handle: handles.bios),
        systemInformation(handle: handles.system, uuid: platform.uuid),
        baseboardInformation(handle: handles.baseboard, chassis: handles.chassis),
        chassisInformation(handle: handles.chassis),
        processorInformation(
            handle: handles.processor,
            cpuCount: platform.cpuCount,
            processorVersion: platform.processorVersion),
        physicalMemoryArray(handle: handles.memoryArray, ramSize: platform.ramSize),
        memoryDevice(
            handle: handles.memoryDevice, array: handles.memoryArray, ramSize: platform.ramSize),
        memoryArrayMappedAddress(
            handle: handles.memoryAddress, array: handles.memoryArray,
            ramBase: platform.ramBase, ramSize: platform.ramSize),
        systemBootInformation(handle: handles.bootStatus),
        endOfTable(handle: handles.endOfTable)
    ])

    return SMBIOSFiles(anchor: entryPoint(tableSize: tables.count), tables: tables)
}

// MARK: - Handles

/// Handles are unique across the table; the values are only an implementation
/// detail, so they simply count up in the order the structures are emitted.
private struct Handles {
    let bios: UInt16 = 0x0000
    let system: UInt16 = 0x0001
    let baseboard: UInt16 = 0x0002
    let chassis: UInt16 = 0x0003
    let processor: UInt16 = 0x0004
    let memoryArray: UInt16 = 0x0005
    let memoryDevice: UInt16 = 0x0006
    let memoryAddress: UInt16 = 0x0007
    let bootStatus: UInt16 = 0x0008
    let endOfTable: UInt16 = 0x0009
}

// MARK: - Entry point

/// Builds the 64 bit `_SM3_` entry point (DSP0134 table 2).
private func entryPoint(tableSize: Int) -> [UInt8] {
    var anchor = [UInt8](repeating: 0, count: 0x18)
    anchor.replaceSubrange(0..<5, with: Array("_SM3_".utf8))

    anchor[6] = 0x18                        // entry point length
    anchor[7] = 3                           // major version
    anchor[8] = 4                           // minor version
    anchor[9] = 0                           // document revision
    anchor[10] = 1                          // entry point revision

    // edk2 reads the length and ignores the address, so the address stays zero.
    store32(UInt32(truncatingIfNeeded: tableSize), at: 12, in: &anchor)

    // The checksum makes the sum of every byte in the entry point zero.
    let sum = anchor.reduce(0) { ($0 &+ Int($1)) & 0xFF }
    anchor[5] = UInt8(truncatingIfNeeded: 0x100 - sum)
    return anchor
}

// MARK: - Structures

/// State of one structure while it is being assembled.
private struct Structure {
    private var formatted: [UInt8]
    private var strings: [String] = []

    init(type: UInt8, length: Int, handle: UInt16) {
        self.formatted = [UInt8](repeating: 0, count: length)
        put8(type, at: 0x00)
        put8(UInt8(length), at: 0x01)
        put16(handle, at: 0x02)
    }

    mutating func put8(_ value: UInt8, at offset: Int) {
        formatted[offset] = value
    }

    mutating func put16(_ value: UInt16, at offset: Int) {
        formatted[offset] = UInt8(truncatingIfNeeded: value)
        formatted[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    mutating func put32(_ value: UInt32, at offset: Int) {
        store32(value, at: offset, in: &formatted)
    }

    mutating func put64(_ value: UInt64, at offset: Int) {
        put32(UInt32(truncatingIfNeeded: value), at: offset)
        put32(UInt32(truncatingIfNeeded: value >> 32), at: offset + 4)
    }

    /// Stores a string field. A `nil` value and the empty string both mean "not
    /// present" (index zero). Identical strings within one structure share an
    /// index.
    mutating func putString(_ value: String?, at offset: Int) {
        guard let value, !value.isEmpty else {
            put8(0, at: offset)
            return
        }

        if let index = strings.firstIndex(of: value) {
            put8(UInt8(index + 1), at: offset)
            return
        }

        strings.append(value)
        put8(UInt8(strings.count), at: offset)
    }

    /// The formatted section, the strings each followed by a NUL, and the final
    /// NUL that closes the double NUL terminator. A structure without strings
    /// is followed by two NUL bytes on its own.
    var bytes: [UInt8] {
        var result = formatted
        for string in strings {
            result.append(contentsOf: Array(string.utf8))
            result.append(0)
        }
        result.append(0)
        if strings.isEmpty {
            result.append(0)
        }
        return result
    }
}

/// Joins the structures into the tables file.
private func tableBytes(_ structures: [Structure]) -> [UInt8] {
    var result: [UInt8] = []
    for structure in structures {
        result.append(contentsOf: structure.bytes)
    }
    return result
}

// MARK: - Type 0: BIOS Information

private func biosInformation(handle: UInt16) -> Structure {
    // Length 1Ah is the minimum for version 3.1 and later and includes the
    // extended ROM size field.
    var structure = Structure(type: 0, length: 0x1A, handle: handle)
    structure.putString("Intersect", at: 0x04)
    structure.putString("0.1", at: 0x05)
    structure.put16(0, at: 0x06)                        // starting address segment
    structure.putString("11/17/2026", at: 0x08)
    structure.put8(0xFF, at: 0x09)                      // ROM size defers to the extended field

    // PCI, upgradeable and boot from CD; the extension bytes mark ACPI, a UEFI
    // implementation and a virtual machine.
    structure.put64((1 << 7) | (1 << 11) | (1 << 15), at: 0x0A)
    structure.put8(0x01, at: 0x12)
    structure.put8(0x18, at: 0x13)
    structure.put8(0xFF, at: 0x14)                      // system BIOS major release
    structure.put8(0xFF, at: 0x15)                      // system BIOS minor release
    structure.put8(0xFF, at: 0x16)                      // EC firmware major release
    structure.put8(0xFF, at: 0x17)                      // EC firmware minor release
    structure.put16(0x0010, at: 0x18)                   // 16 MB
    return structure
}

// MARK: - Type 1: System Information

private func systemInformation(handle: UInt16, uuid: UUID) -> Structure {
    // Length 1Bh is the minimum for version 2.4 and later.
    var structure = Structure(type: 1, length: 0x1B, handle: handle)
    structure.putString("Intersect", at: 0x04)
    structure.putString("Intersect VM", at: 0x05)
    structure.putString("1.0", at: 0x06)
    structure.putString(nil, at: 0x07)                  // serial number

    // DSP0134 table 11: the first three RFC 4122 fields are little endian, the
    // clock sequence and node keep their order.
    let bytes = uuidBytes(uuid)
    for (index, byte) in bytes.enumerated() {
        structure.put8(byte, at: 0x08 + index)
    }

    structure.put8(0x06, at: 0x18)                      // power switch
    structure.putString(nil, at: 0x19)                  // SKU number
    structure.putString("Intersect VM", at: 0x1A)       // family
    return structure
}

/// Returns the UUID in SMBIOS wire order.
private func uuidBytes(_ uuid: UUID) -> [UInt8] {
    let value = uuid.uuid
    // `UUID.uuid` yields the RFC 4122 fields in network order. DSP0134 stores
    // time_low, time_mid and time_hi_and_version little endian, so those three
    // fields are reversed; clock_seq and node keep their order.
    return [
        value.3, value.2, value.1, value.0,
        value.5, value.4,
        value.7, value.6,
        value.8, value.9,
        value.10, value.11, value.12, value.13, value.14, value.15
    ]
}

// MARK: - Type 2: Baseboard (or Module) Information

private func baseboardInformation(handle: UInt16, chassis: UInt16) -> Structure {
    var structure = Structure(type: 2, length: 0x0F, handle: handle)
    structure.putString("Intersect", at: 0x04)
    structure.putString("Intersect VM", at: 0x05)
    structure.putString("1.0", at: 0x06)
    structure.putString(nil, at: 0x07)                  // serial number
    structure.putString(nil, at: 0x08)                  // asset tag
    structure.put8(0x01, at: 0x09)                      // hosting board
    structure.putString(nil, at: 0x0A)                  // location in chassis
    structure.put16(chassis, at: 0x0B)
    structure.put8(0x0A, at: 0x0D)                      // motherboard
    structure.put8(0, at: 0x0E)                         // no contained object handles
    return structure
}

// MARK: - Type 3: System Enclosure or Chassis

private func chassisInformation(handle: UInt16) -> Structure {
    // Length 15h covers everything version 2.3 defines.
    var structure = Structure(type: 3, length: 0x15, handle: handle)
    structure.putString("Intersect", at: 0x04)
    structure.put8(0x03, at: 0x05)                      // desktop, no lock
    structure.putString("1.0", at: 0x06)
    structure.putString(nil, at: 0x07)                  // serial number
    structure.putString(nil, at: 0x08)                  // asset tag
    structure.put8(0x03, at: 0x09)                      // safe
    structure.put8(0x03, at: 0x0A)                      // safe
    structure.put8(0x03, at: 0x0B)                      // safe
    structure.put8(0x03, at: 0x0C)                      // none
    structure.put32(0, at: 0x0D)                        // OEM defined
    structure.put8(0, at: 0x11)                         // height
    structure.put8(0, at: 0x12)                         // power cords
    structure.put8(0, at: 0x13)                         // contained elements
    structure.put8(0, at: 0x14)                         // contained element length
    return structure
}

// MARK: - Type 4: Processor Information

private func processorInformation(
    handle: UInt16, cpuCount: Int, processorVersion: String
) -> Structure {
    // A processor with no cores makes no sense, and the widest field holds
    // 0xFFFE; both ends are clamped.
    let cores = min(max(cpuCount, 1), 0xFFFE)
    let saturated = cores >= 0x100

    // Length 30h is the minimum for version 3.0 and later, which includes the
    // wide core and thread count fields.
    var structure = Structure(type: 4, length: 0x30, handle: handle)
    structure.putString("CPU0", at: 0x04)               // socket designation
    structure.put8(0x03, at: 0x05)                      // central processor
    structure.put8(0xFE, at: 0x06)                      // family in the 16 bit field
    structure.putString("Arm", at: 0x07)                // manufacturer
    structure.put64(0, at: 0x08)                        // processor ID
    structure.putString(processorVersion, at: 0x10)
    structure.put8(0x00, at: 0x11)                      // voltage unknown
    structure.put16(0, at: 0x12)                        // external clock
    structure.put16(0, at: 0x14)                        // maximum speed
    structure.put16(0, at: 0x16)                        // current speed
    structure.put8(0x41, at: 0x18)                      // populated and enabled
    structure.put8(0x06, at: 0x19)                      // none
    structure.put16(0xFFFF, at: 0x1A)                   // L1 cache
    structure.put16(0xFFFF, at: 0x1C)                   // L2 cache
    structure.put16(0xFFFF, at: 0x1E)                   // L3 cache
    structure.putString(nil, at: 0x20)                  // serial number
    structure.putString(nil, at: 0x21)                  // asset tag
    structure.putString(nil, at: 0x22)                  // part number
    structure.put8(saturated ? 0xFF : UInt8(cores), at: 0x23)
    structure.put8(saturated ? 0xFF : UInt8(cores), at: 0x24)
    structure.put8(saturated ? 0xFF : UInt8(cores), at: 0x25)
    // Bit 2 is 64 bit capable; bit 3 is multi-core, which only applies when the
    // machine really has more than one core.
    structure.put16(cores > 1 ? 0x000C : 0x0004, at: 0x26)
    structure.put16(0x0101, at: 0x28)                   // ARMv8
    structure.put16(UInt16(cores), at: 0x2A)
    structure.put16(UInt16(cores), at: 0x2C)
    structure.put16(UInt16(cores), at: 0x2E)
    return structure
}

// MARK: - Type 16: Physical Memory Array

private func physicalMemoryArray(handle: UInt16, ramSize: UInt64) -> Structure {
    let kilobytes = divideRoundingUp(ramSize, by: 1024)
    let extended = kilobytes >= 0x8000_0000

    var structure = Structure(type: 16, length: 0x17, handle: handle)
    structure.put8(0x03, at: 0x04)                      // system board
    structure.put8(0x03, at: 0x05)                      // system memory
    structure.put8(0x03, at: 0x06)                      // no error correction
    structure.put32(
        extended ? 0x8000_0000 : UInt32(truncatingIfNeeded: kilobytes), at: 0x07)
    structure.put16(0xFFFE, at: 0x0B)                   // no error information
    structure.put16(1, at: 0x0D)                        // one memory device
    structure.put64(extended ? ramSize : 0, at: 0x0F)
    return structure
}

// MARK: - Type 17: Memory Device

private func memoryDevice(handle: UInt16, array: UInt16, ramSize: UInt64) -> Structure {
    let megabytes = divideRoundingUp(ramSize, by: 1024 * 1024)
    let extended = megabytes >= 0x7FFF
    let extendedSize = UInt32(truncatingIfNeeded: min(megabytes, 0x7FFF_FFFF))

    // Length 28h is the 2.8 layout, which ends at the configured voltage.
    var structure = Structure(type: 17, length: 0x28, handle: handle)
    structure.put16(array, at: 0x04)
    structure.put16(0xFFFE, at: 0x06)                   // no error information
    structure.put16(64, at: 0x08)                       // total width
    structure.put16(64, at: 0x0A)                       // data width
    structure.put16(extended ? 0x7FFF : UInt16(truncatingIfNeeded: megabytes), at: 0x0C)
    structure.put8(0x09, at: 0x0E)                      // DIMM
    structure.put8(0, at: 0x0F)                         // not part of a set
    structure.putString("DIMM 0", at: 0x10)
    structure.putString("BANK 0", at: 0x11)
    structure.put8(0x02, at: 0x12)                      // memory type unknown
    structure.put16(1 << 7, at: 0x13)                   // synchronous
    structure.put16(0, at: 0x15)                        // speed unknown
    structure.putString(nil, at: 0x17)                  // manufacturer
    structure.putString(nil, at: 0x18)                  // serial number
    structure.putString(nil, at: 0x19)                  // asset tag
    structure.putString(nil, at: 0x1A)                  // part number
    structure.put8(0, at: 0x1B)                         // rank unknown
    structure.put32(extended ? extendedSize : 0, at: 0x1C)
    structure.put16(0, at: 0x20)                        // configured speed
    structure.put16(0, at: 0x22)                        // minimum voltage
    structure.put16(0, at: 0x24)                        // maximum voltage
    structure.put16(0, at: 0x26)                        // configured voltage
    return structure
}

// MARK: - Type 19: Memory Array Mapped Address

private func memoryArrayMappedAddress(
    handle: UInt16, array: UInt16, ramBase: UInt64, ramSize: UInt64
) -> Structure {
    let startBytes = ramBase
    let endBytes = ramSize > 0 ? ramBase &+ (ramSize - 1) : ramBase

    let startKiB = startBytes / 1024
    let endKiB = endBytes / 1024
    // A single kilobyte range that cannot be expressed in 32 bits forces both
    // fields to the sentinel, as DSP0134 requires.
    let extended = endKiB >= 0xFFFF_FFFF

    // Length 1Fh is the 2.7 layout with the extended address fields.
    var structure = Structure(type: 19, length: 0x1F, handle: handle)
    structure.put32(
        extended ? 0xFFFF_FFFF : UInt32(truncatingIfNeeded: startKiB), at: 0x04)
    structure.put32(
        extended ? 0xFFFF_FFFF : UInt32(truncatingIfNeeded: endKiB), at: 0x08)
    structure.put16(array, at: 0x0C)
    structure.put8(1, at: 0x0E)                         // one device wide
    structure.put64(extended ? startBytes : 0, at: 0x0F)
    structure.put64(extended ? endBytes : 0, at: 0x17)
    return structure
}

// MARK: - Type 32: System Boot Information

private func systemBootInformation(handle: UInt16) -> Structure {
    var structure = Structure(type: 32, length: 0x0B, handle: handle)
    structure.put8(0, at: 0x0A)                         // no errors detected
    return structure
}

// MARK: - Type 127: End-of-Table

private func endOfTable(handle: UInt16) -> Structure {
    Structure(type: 127, length: 4, handle: handle)
}

// MARK: - Helpers

/// Divides and rounds up, so a size field never under-reports the memory.
private func divideRoundingUp(_ value: UInt64, by divisor: UInt64) -> UInt64 {
    value / divisor + (value % divisor == 0 ? 0 : 1)
}

/// Stores a 32 bit little endian value into a byte array.
private func store32(_ value: UInt32, at offset: Int, in bytes: inout [UInt8]) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
}
