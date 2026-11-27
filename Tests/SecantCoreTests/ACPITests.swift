import Foundation
import Testing

@testable import SecantCore

// MARK: - Little endian readers

private func word(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
}

private func dword(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16
        | UInt32(bytes[offset + 3]) << 24
}

private func qword(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    UInt64(dword(bytes, offset)) | UInt64(dword(bytes, offset + 4)) << 32
}

private func text(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> String {
    String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
}

// MARK: - Loader simulator

/// The subset of the edk2 table loader the tables rely on, run against the
/// files exactly as fw_cfg hands them to the firmware.
private struct LoaderSimulator {
    /// Where ALLOCATE parks each file. Any address works as long as the two do
    /// not overlap, so these stand in for whatever the firmware picks.
    static let rsdpBase: UInt64 = 0x0010_0000
    static let tablesBase: UInt64 = 0x0020_0000

    private(set) var contents: [String: [UInt8]]
    private(set) var bases: [String: UInt64] = [:]
    private(set) var allocations: [(name: String, alignment: UInt32, zone: UInt8)] = []
    private(set) var pointers: [(file: String, offset: UInt32, pointee: String, size: UInt8)] = []
    private(set) var checksums: [(file: String, result: UInt32, start: UInt32, length: UInt32)] = []

    init(files: ACPIFiles) {
        contents = [
            "etc/acpi/rsdp": files.rsdp,
            "etc/acpi/tables": files.tables
        ]
    }

    mutating func run(_ loader: [UInt8]) {
        var cursor = 0
        while cursor + 128 <= loader.count {
            let command = Array(loader[cursor..<(cursor + 128)])
            let type = dword(command, 0)

            switch type {
            case 1:
                let name = LoaderSimulator.name(command, 4)
                let alignment = dword(command, 60)
                let zone = command[64]
                precondition(contents[name] != nil, "ALLOCATE of unknown file \(name)")
                precondition(bases[name] == nil, "ALLOCATE of \(name) twice")
                precondition(alignment % 8 == 0, "misaligned ALLOCATE of \(name)")
                bases[name] = name == "etc/acpi/rsdp"
                    ? LoaderSimulator.rsdpBase : LoaderSimulator.tablesBase
                allocations.append((name, alignment, zone))

            case 2:
                let file = LoaderSimulator.name(command, 4)
                let pointee = LoaderSimulator.name(command, 60)
                let offset = dword(command, 116)
                let size = command[120]
                precondition(contents[file] != nil, "pointer in unknown file \(file)")
                precondition(bases[pointee] != nil, "pointer to unallocated \(pointee)")
                precondition(size == 4 || size == 8, "unsupported pointer size \(size)")

                var bytes = contents[file]!
                precondition(Int(offset) + Int(size) <= bytes.count, "pointer out of range")
                let before = size == 8 ? qword(bytes, Int(offset)) : UInt64(dword(bytes, Int(offset)))
                let resolved = before &+ bases[pointee]!
                if size == 8 {
                    store64(resolved, at: Int(offset), in: &bytes)
                } else {
                    store32(UInt32(truncatingIfNeeded: resolved), at: Int(offset), in: &bytes)
                }
                contents[file] = bytes
                pointers.append((file, offset, pointee, size))

            case 3:
                let file = LoaderSimulator.name(command, 4)
                let result = dword(command, 60)
                let start = dword(command, 64)
                let length = dword(command, 68)
                var bytes = contents[file] ?? []
                precondition(Int(result) < bytes.count, "checksum result out of range")
                precondition(Int(start) + Int(length) <= bytes.count, "checksum range out of range")

                // The result byte is zero in the file, so summing the range and
                // negating it makes the total zero.
                let sum = bytes[Int(start)..<(Int(start) + Int(length))]
                    .reduce(0) { ($0 &+ Int($1)) & 0xFF }
                bytes[Int(result)] = UInt8(truncatingIfNeeded: (0x100 - sum) & 0xFF)
                contents[file] = bytes
                checksums.append((file, result, start, length))

            default:
                preconditionFailure("unknown loader command \(type)")
            }

            cursor += 128
        }
    }

    /// The file that holds `address`, with the offset inside it.
    func locate(_ address: UInt64) -> (name: String, offset: Int)? {
        for (name, base) in bases {
            let size = UInt64(contents[name]!.count)
            if address >= base, address < base + size {
                return (name, Int(address - base))
            }
        }
        return nil
    }

    func byte(at address: UInt64) -> UInt8? {
        guard let (name, offset) = locate(address) else { return nil }
        return contents[name]![offset]
    }

    func bytes(at address: UInt64, count: Int) -> [UInt8]? {
        guard let (name, offset) = locate(address),
              offset + count <= contents[name]!.count else { return nil }
        return Array(contents[name]![offset..<(offset + count)])
    }

    /// Reads a whole table whose header sits at `address`.
    func table(at address: UInt64) -> (signature: String, bytes: [UInt8])? {
        guard let (name, offset) = locate(address) else { return nil }
        let contents = contents[name]!
        guard offset + 8 <= contents.count else { return nil }
        let length = Int(dword(contents, offset + 4))
        guard length >= 36, offset + length <= contents.count else { return nil }
        return (
            String(decoding: contents[offset..<(offset + 4)], as: UTF8.self),
            Array(contents[offset..<(offset + length)])
        )
    }

    private static func name(_ command: [UInt8], _ offset: Int) -> String {
        var bytes: [UInt8] = []
        var cursor = offset
        while cursor < offset + 56, command[cursor] != 0 {
            bytes.append(command[cursor])
            cursor += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private func store32(_ value: UInt32, at offset: Int, in bytes: inout [UInt8]) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
}

private func store64(_ value: UInt64, at offset: Int, in bytes: inout [UInt8]) {
    store32(UInt32(truncatingIfNeeded: value), at: offset, in: &bytes)
    store32(UInt32(truncatingIfNeeded: value >> 32), at: offset + 4, in: &bytes)
}

// MARK: - Fixture

private func load(cpuCount: Int) -> (files: ACPIFiles, machine: LoaderSimulator) {
    let platform = ACPIPlatform(cpuCount: cpuCount)
    let files = buildACPI(platform)
    var machine = LoaderSimulator(files: files)
    machine.run(files.loader)
    return (files, machine)
}

private func sum(_ bytes: [UInt8]) -> Int {
    bytes.reduce(0) { ($0 &+ Int($1)) & 0xFF }
}

/// Follows the RSDP to the XSDT, which is what the firmware does first.
private func rootTable(_ machine: LoaderSimulator) throws -> (signature: String, bytes: [UInt8]) {
    let rsdp = try #require(machine.contents["etc/acpi/rsdp"])
    let address = qword(rsdp, 24)
    let xsdt = try #require(machine.table(at: address))
    return xsdt
}

@Suite("ACPI")
struct ACPITests {
    private let cpuCounts = [1, 4]

    // MARK: - RSDP

    @Test("The RSDP is a 36 byte version 2 pointer with zero checksums in the file")
    func rsdpLayout() {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let rsdp = files.rsdp

            #expect(rsdp.count == 36)
            #expect(text(rsdp, 0, 8) == "RSD PTR ")
            #expect(text(rsdp, 9, 6) == "INTRSC")
            #expect(rsdp[15] == 2)                       // revision
            #expect(dword(rsdp, 16) == 0)                // RSDT address, unused
            #expect(dword(rsdp, 20) == 36)               // length
            #expect(rsdp[8] == 0)                        // loader fills it in
            #expect(rsdp[32] == 0)                       // loader fills it in

            // The loader must make both checksums sum to zero.
            let loaded = try! #require(machine.contents["etc/acpi/rsdp"])
            #expect(sum(Array(loaded[0..<20])) == 0)
            #expect(sum(loaded) == 0)
        }
    }

    @Test("The RSDP's XSDT address is the tables file base plus the XSDT offset")
    func rsdpPointsAtXsdt() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let rsdp = try #require(machine.contents["etc/acpi/rsdp"])
            let directory = acpiTableDirectory(files.tables)
            let xsdt = try #require(directory.first)
            #expect(xsdt.signature == "XSDT")
            #expect(qword(rsdp, 24) == LoaderSimulator.tablesBase + UInt64(xsdt.offset))
        }
    }

    // MARK: - Table directory

    @Test("The tables file holds XSDT, FADT, DSDT, MADT, GTDT, MCFG, SPCR, IORT, PPTT and DBG2, 8 byte aligned")
    func tableDirectory() {
        for cpuCount in cpuCounts {
            let (files, _) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)

            #expect(directory.map(\.signature)
                == ["XSDT", "FACP", "DSDT", "APIC", "GTDT", "MCFG", "SPCR", "IORT", "PPTT", "DBG2"])
            #expect(directory.first?.offset == 0)

            for table in directory {
                #expect(table.offset % 8 == 0)
                #expect(table.offset + table.length <= files.tables.count)
                #expect(dword(files.tables, table.offset + 4) == UInt32(table.length))
            }

            // Tables are packed in order, and the gaps up to the next 8 byte
            // boundary are zero.
            for (previous, next) in zip(directory, directory.dropFirst()) {
                #expect(next.offset >= previous.offset + previous.length)
                let gap = previous.offset + previous.length..<next.offset
                #expect(files.tables[gap].allSatisfy { $0 == 0 })
                #expect(gap.count < 8)
            }
            #expect(directory.last.map { $0.offset + $0.length } == files.tables.count)
        }
    }

    @Test("Every table carries the shared OEM header and leaves the checksum to the loader")
    func commonHeaders() {
        for cpuCount in cpuCounts {
            let (files, _) = load(cpuCount: cpuCount)
            for table in acpiTableDirectory(files.tables) {
                let base = table.offset
                #expect(text(files.tables, base, 4) == table.signature)
                #expect(dword(files.tables, base + 4) == UInt32(table.length))
                #expect(files.tables[base + 9] == 0)
                #expect(text(files.tables, base + 10, 6) == "INTRSC")
                #expect(text(files.tables, base + 16, 8) == "INTRSCVM")
                #expect(dword(files.tables, base + 24) == 1)      // OEM revision
                #expect(text(files.tables, base + 28, 4) == "INTR")
                #expect(dword(files.tables, base + 32) == 1)      // creator revision
            }
        }
    }

    @Test("The XSDT lists the eight address tables and leaves the DSDT to the FADT")
    func xsdtEntries() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let xsdt = try rootTable(machine)

            #expect(xsdt.signature == "XSDT")
            #expect(xsdt.bytes[8] == 1)                  // revision
            #expect(xsdt.bytes.count == 36 + 8 * 8)
            #expect(dword(xsdt.bytes, 4) == UInt32(xsdt.bytes.count))

            let expected = ["FACP", "APIC", "GTDT", "MCFG", "SPCR", "IORT", "PPTT", "DBG2"]
            let resolved = try (0..<8).map { index -> String in
                let address = qword(xsdt.bytes, 36 + index * 8)
                let table = try #require(machine.table(at: address))
                let entry = try #require(directory.first { $0.signature == table.signature })
                #expect(address == LoaderSimulator.tablesBase + UInt64(entry.offset))
                return table.signature
            }
            #expect(resolved == expected)

            let dsdt = try #require(directory.first { $0.signature == "DSDT" })
            let addresses = (0..<8).map { qword(xsdt.bytes, 36 + $0 * 8) }
            #expect(!addresses.contains(LoaderSimulator.tablesBase + UInt64(dsdt.offset)))
        }
    }

    // MARK: - FADT

    @Test("The FADT is a 276 byte revision 6 table describing a hardware reduced platform")
    func fadtFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let fadtOffset = try #require(directory.first { $0.signature == "FACP" }).offset
            let fadt = try #require(machine.table(
                at: LoaderSimulator.tablesBase + UInt64(fadtOffset)))

            #expect(fadt.bytes.count == 276)
            #expect(fadt.bytes[8] == 6)                  // revision
            #expect(fadt.bytes[45] == 0)                 // preferred PM profile
            #expect(dword(fadt.bytes, 112) == 1 << 20)   // HW_REDUCED_ACPI
            #expect(word(fadt.bytes, 129) == 3)          // PSCI compliant, use HVC
            #expect(fadt.bytes[131] == 3)                // minor version

            // FACS and the 32 bit DSDT fields stay zero.
            #expect(dword(fadt.bytes, 36) == 0)          // FIRMWARE_CTRL
            #expect(dword(fadt.bytes, 40) == 0)          // DSDT
            #expect(qword(fadt.bytes, 140) != 0)         // X_DSDT
            #expect(dword(fadt.bytes, 148) == 0)         // X_FIRMWARE_CTRL
        }
    }

    @Test("The FADT's X_DSDT points at the DSDT inside the tables file")
    func fadtPointsAtDsdt() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)

            let directory = acpiTableDirectory(files.tables)
            let fadtOffset = try #require(directory.first { $0.signature == "FACP" }).offset
            let dsdtEntry = try #require(directory.first { $0.signature == "DSDT" })

            let fadt = try #require(machine.table(
                at: LoaderSimulator.tablesBase + UInt64(fadtOffset)))
            let dsdtAddress = qword(fadt.bytes, 140)
            #expect(dsdtAddress == LoaderSimulator.tablesBase + UInt64(dsdtEntry.offset))

            let dsdt = try #require(machine.table(at: dsdtAddress))
            #expect(dsdt.signature == "DSDT")
            #expect(dsdt.bytes.count == dsdtEntry.length)
        }
    }

    // MARK: - MADT

    @Test("The MADT has one enabled GICC per CPU")
    func madtGicc() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let madtOffset = try #require(directory.first { $0.signature == "APIC" }).offset
            let madt = try #require(machine.table(
                at: LoaderSimulator.tablesBase + UInt64(madtOffset)))

            #expect(madt.bytes[8] == 5)                  // revision
            #expect(dword(madt.bytes, 36) == 0)          // local interrupt controller address
            #expect(dword(madt.bytes, 40) == 0)          // flags
            #expect(madt.bytes.count == 108 + cpuCount * 80)

            var offset = 44
            for index in 0..<cpuCount {
                #expect(madt.bytes[offset] == 0x0B)      // GICC
                #expect(madt.bytes[offset + 1] == 80)
                #expect(madt.bytes[offset + 2] == 0)     // reserved
                #expect(madt.bytes[offset + 3] == 0)
                #expect(dword(madt.bytes, offset + 4) == UInt32(index))
                #expect(dword(madt.bytes, offset + 8) == UInt32(index))
                #expect(dword(madt.bytes, offset + 12) == 1)         // enabled
                #expect(dword(madt.bytes, offset + 16) == 0)         // parking protocol
                #expect(dword(madt.bytes, offset + 20) == 23)        // performance GSIV
                #expect(qword(madt.bytes, offset + 24) == 0)         // parked address
                #expect(qword(madt.bytes, offset + 32) == 0)
                #expect(qword(madt.bytes, offset + 40) == 0)
                #expect(qword(madt.bytes, offset + 48) == 0)
                #expect(dword(madt.bytes, offset + 56) == 0)
                #expect(qword(madt.bytes, offset + 60) == 0)
                #expect(qword(madt.bytes, offset + 68) == UInt64(index))  // MPIDR
                #expect(madt.bytes[offset + 76] == 0)
                #expect(madt.bytes[offset + 77] == 0)                // reserved
                #expect(word(madt.bytes, offset + 78) == 0)          // SPE overflow
                offset += 80
            }

            // The distributor follows the last GICC.
            #expect(madt.bytes[offset] == 0x0C)
            #expect(madt.bytes[offset + 1] == 24)
            #expect(dword(madt.bytes, offset + 4) == 0)              // GIC ID
            #expect(qword(madt.bytes, offset + 8) == 0x0800_0000)
            #expect(dword(madt.bytes, offset + 16) == 0)             // system vector base
            #expect(madt.bytes[offset + 20] == 3)                    // GIC version
            #expect(madt.bytes[offset + 21] == 0)                    // reserved
            #expect(madt.bytes[offset + 22] == 0)
            #expect(madt.bytes[offset + 23] == 0)

            // Then the redistributor region.
            offset += 24
            #expect(madt.bytes[offset] == 0x0E)
            #expect(madt.bytes[offset + 1] == 16)
            #expect(qword(madt.bytes, offset + 4) == 0x0A00_0000)
            #expect(dword(madt.bytes, offset + 12) == UInt32(0x2_0000 * cpuCount))

            // And finally the MSI frame.
            offset += 16
            #expect(madt.bytes[offset] == 0x0D)
            #expect(madt.bytes[offset + 1] == 24)
            #expect(dword(madt.bytes, offset + 4) == 0)              // frame ID
            #expect(qword(madt.bytes, offset + 8) == 0x0802_0000)
            #expect(dword(madt.bytes, offset + 16) == 1)             // flags
            #expect(word(madt.bytes, offset + 20) == 64)             // SPI count
            #expect(word(madt.bytes, offset + 22) == 80)             // SPI base
            #expect(offset + 24 == madt.bytes.count)
        }
    }

    // MARK: - GTDT

    @Test("The GTDT describes the four timers with level, active high, always on flags")
    func gtdtFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "GTDT" }).offset
            let gtdt = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))

            #expect(gtdt.bytes.count == 104)
            #expect(gtdt.bytes[8] == 3)                  // revision
            #expect(qword(gtdt.bytes, 36) == 0xFFFF_FFFF_FFFF_FFFF)
            #expect(dword(gtdt.bytes, 44) == 0)          // reserved
            #expect(dword(gtdt.bytes, 48) == 29)         // secure EL1
            #expect(dword(gtdt.bytes, 52) == 4)
            #expect(dword(gtdt.bytes, 56) == 30)         // non-secure EL1
            #expect(dword(gtdt.bytes, 60) == 4)
            #expect(dword(gtdt.bytes, 64) == 27)         // virtual EL1
            #expect(dword(gtdt.bytes, 68) == 4)
            #expect(dword(gtdt.bytes, 72) == 26)         // EL2
            #expect(dword(gtdt.bytes, 76) == 4)
            #expect(qword(gtdt.bytes, 80) == 0xFFFF_FFFF_FFFF_FFFF)
            #expect(dword(gtdt.bytes, 88) == 0)          // platform timer count
            #expect(dword(gtdt.bytes, 92) == 0)          // platform timer offset
            #expect(dword(gtdt.bytes, 96) == 0)          // virtual EL2 GSIV
            #expect(dword(gtdt.bytes, 100) == 0)         // virtual EL2 flags
        }
    }

    // MARK: - MCFG

    @Test("The MCFG covers buses 0 to 15 of segment 0 at the ECAM base")
    func mcfgFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "MCFG" }).offset
            let mcfg = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))

            #expect(mcfg.bytes.count == 60)
            #expect(mcfg.bytes[8] == 1)                  // revision
            #expect(qword(mcfg.bytes, 36) == 0)          // reserved
            #expect(qword(mcfg.bytes, 44) == 0x3F00_0000)
            #expect(word(mcfg.bytes, 52) == 0)           // segment group
            #expect(mcfg.bytes[54] == 0)                 // start bus
            #expect(mcfg.bytes[55] == 15)                // end bus
            #expect(dword(mcfg.bytes, 56) == 0)          // reserved
        }
    }

    @Test("The MCFG's bus range follows busCount")
    func mcfgBusRange() throws {
        let platform = ACPIPlatform(cpuCount: 2, busCount: 4)
        let files = buildACPI(platform)
        let directory = acpiTableDirectory(files.tables)
        let offset = directory.first { $0.signature == "MCFG" }!.offset
        #expect(files.tables[offset + 54] == 0)
        #expect(files.tables[offset + 55] == 3)
    }

    // MARK: - SPCR

    @Test("The SPCR describes the PL011 at its base with the requested interrupt")
    func spcrFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "SPCR" }).offset
            let spcr = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))

            #expect(spcr.bytes.count == 80)
            #expect(spcr.bytes[8] == 2)                  // revision
            #expect(spcr.bytes[36] == 3)                 // ARM PL011
            #expect(dword(spcr.bytes, 37) == 0)          // reserved
            #expect(spcr.bytes[40] == 0)                 // system memory
            #expect(spcr.bytes[41] == 32)                // bit width
            #expect(spcr.bytes[42] == 0)                 // bit offset
            #expect(spcr.bytes[43] == 3)                 // byte access
            #expect(qword(spcr.bytes, 44) == 0x0900_0000)
            #expect(spcr.bytes[52] == 8)                 // ARM GIC interrupt
            #expect(spcr.bytes[53] == 0)                 // IRQ
            #expect(dword(spcr.bytes, 54) == 33)         // GSIV
            #expect(spcr.bytes[58] == 7)                 // 115200 baud
            #expect(spcr.bytes[59] == 0)                 // no parity
            #expect(spcr.bytes[60] == 1)                 // one stop bit
            #expect(spcr.bytes[61] == 0)                 // no flow control
            #expect(spcr.bytes[62] == 0)                 // terminal type
            #expect(word(spcr.bytes, 64) == 0xFFFF)      // PCI device ID
            #expect(word(spcr.bytes, 66) == 0xFFFF)      // PCI vendor ID
            #expect(spcr.bytes[68..<80].allSatisfy { $0 == 0 })
        }
    }

    @Test("The SPCR follows the platform's UART settings")
    func spcrFollowsPlatform() throws {
        let platform = ACPIPlatform(cpuCount: 1, uartBase: 0x0910_0000, uartINTID: 40)
        let files = buildACPI(platform)
        let offset = acpiTableDirectory(files.tables).first { $0.signature == "SPCR" }!.offset
        #expect(qword(files.tables, offset + 44) == 0x0910_0000)
        #expect(dword(files.tables, offset + 54) == 40)
    }

    // MARK: - IORT

    @Test("The IORT is a revision 3 table with one root complex node and no ID mappings")
    func iortFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "IORT" }).offset
            let iort = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))
            let bytes = iort.bytes

            // Header, then the node array. QEMU puts the first node at 48.
            #expect(bytes.count == 84)
            #expect(bytes[8] == 3)                       // revision
            #expect(dword(bytes, 36) == 1)               // node count
            #expect(dword(bytes, 40) == 48)              // node offset
            #expect(dword(bytes, 44) == 0)               // reserved

            // Table 17, root complex node.
            #expect(bytes[48] == 0x02)                   // root complex
            #expect(word(bytes, 49) == 36)               // node length
            #expect(bytes[51] == 3)                      // node revision
            #expect(dword(bytes, 52) == 0)               // identifier
            #expect(dword(bytes, 56) == 0)               // no ID mappings
            #expect(dword(bytes, 60) == 36)              // mapping array offset

            // Table 14, memory access properties: fully coherent.
            #expect(dword(bytes, 64) == 1)               // CCA
            #expect(bytes[68] == 0)                      // allocation hints
            #expect(word(bytes, 69) == 0)                // reserved
            // Table 15, memory access flags: CCA, CPM and DACS.
            #expect(bytes[71] == 0x3)
            #expect(dword(bytes, 72) == 0)               // ATS not supported
            #expect(dword(bytes, 76) == 0)               // PCI segment 0
            #expect(bytes[80] == 64)                     // memory address size limit
            #expect(bytes[81..<84].allSatisfy { $0 == 0 })  // reserved
        }
    }

    @Test("The IORT is reachable from the XSDT and needs no loader pointer")
    func iortFromXsdt() throws {
        let (files, machine) = load(cpuCount: 2)
        let xsdt = try rootTable(machine)
        let signatures = try (0..<8).map { index -> String in
            let address = qword(xsdt.bytes, 36 + index * 8)
            return try #require(machine.table(at: address)).signature
        }
        #expect(signatures.contains("IORT"))
        #expect(machine.pointers.allSatisfy { $0.size == 8 })
        #expect(acpiTableDirectory(files.tables).filter { $0.signature == "IORT" }.count == 1)
    }

    // MARK: - PPTT

    @Test("The PPTT is a revision 2 package with one leaf per vCPU and no caches")
    func ppttFields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "PPTT" }).offset
            let pptt = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))
            let bytes = pptt.bytes

            // Header, one physical package node, then one leaf per CPU.
            #expect(bytes.count == 36 + 20 + cpuCount * 20)
            #expect(bytes[8] == 2)                       // revision

            // The package node: physical package and identical implementation.
            #expect(bytes[36] == 0)                      // processor hierarchy node
            #expect(bytes[37] == 20)                     // node length
            #expect(word(bytes, 38) == 0)                // reserved
            #expect(dword(bytes, 40) == 0x11)            // physical package | identical
            #expect(dword(bytes, 44) == 0)               // no parent
            #expect(dword(bytes, 48) == 0)               // processor ID unused
            #expect(dword(bytes, 52) == 0)               // no private resources

            var leafOffset = 56
            for index in 0..<cpuCount {
                #expect(bytes[leafOffset] == 0)          // processor hierarchy node
                #expect(bytes[leafOffset + 1] == 20)
                #expect(word(bytes, leafOffset + 2) == 0)
                // ACPI processor ID valid | leaf, but not a thread.
                #expect(dword(bytes, leafOffset + 4) == 0x0A)
                #expect(dword(bytes, leafOffset + 8) == 36)          // parent: package
                #expect(dword(bytes, leafOffset + 12) == UInt32(index))  // ACPI processor ID
                #expect(dword(bytes, leafOffset + 16) == 0)          // no private resources
                leafOffset += 20
                #expect(leafOffset <= bytes.count)
            }
            #expect(leafOffset == bytes.count)
        }
    }

    @Test("Every PPTT leaf's ACPI processor ID matches the MADT GICC UID")
    func ppttIdsMatchMadt() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)

            let madtOffset = try #require(directory.first { $0.signature == "APIC" }).offset
            let ppttOffset = try #require(directory.first { $0.signature == "PPTT" }).offset

            let giccUIDs = (0..<cpuCount).map {
                dword(files.tables, madtOffset + 44 + $0 * 80 + 8)
            }
            let leaves = (0..<cpuCount).map {
                dword(files.tables, ppttOffset + 56 + $0 * 20 + 12)
            }
            #expect(leaves == giccUIDs)
            #expect(giccUIDs == (0..<cpuCount).map { UInt32($0) })
        }
    }

    // MARK: - DBG2

    @Test("The DBG2 describes the PL011 as a 4 KiB 32 bit serial port")
    func dbg2Fields() throws {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let offset = try #require(directory.first { $0.signature == "DBG2" }).offset
            let dbg2 = try #require(machine.table(at: LoaderSimulator.tablesBase + UInt64(offset)))
            let bytes = dbg2.bytes

            // Header, then one debug device info structure at 44.
            #expect(bytes.count == 87)
            #expect(bytes[8] == 0)                       // revision
            #expect(dword(bytes, 36) == 44)              // info offset
            #expect(dword(bytes, 40) == 1)               // info count

            #expect(bytes[44] == 0)                      // device revision
            #expect(word(bytes, 45) == 43)               // device length
            #expect(bytes[47] == 1)                      // one base address register
            #expect(word(bytes, 48) == 5)                // namespace length
            #expect(word(bytes, 50) == 38)               // namespace offset
            #expect(word(bytes, 52) == 0)                // no OEM data
            #expect(word(bytes, 54) == 0)
            #expect(word(bytes, 56) == 0x8000)           // serial port
            #expect(word(bytes, 58) == 0x0003)           // ARM PL011
            #expect(word(bytes, 60) == 0)                // reserved
            #expect(word(bytes, 62) == 22)               // base address offset
            #expect(word(bytes, 64) == 34)               // address size offset

            // Generic address structure: system memory, 32 bit, byte access.
            #expect(bytes[66] == 0)
            #expect(bytes[67] == 32)
            #expect(bytes[68] == 0)
            #expect(bytes[69] == 3)
            #expect(qword(bytes, 70) == 0x0900_0000)
            #expect(dword(bytes, 78) == 4096)            // 4 KiB
            #expect(text(bytes, 82, 4) == "COM0")
            #expect(bytes[86] == 0)                      // NUL terminator
        }
    }

    @Test("The DBG2 follows the platform's UART base")
    func dbg2FollowsPlatform() throws {
        let files = buildACPI(ACPIPlatform(cpuCount: 1, uartBase: 0x0910_0000))
        let offset = acpiTableDirectory(files.tables).first { $0.signature == "DBG2" }!.offset
        #expect(qword(files.tables, offset + 70) == 0x0910_0000)
    }

    // MARK: - Checksums

    @Test("The loader's checksums make every table and the RSDP sum to zero")
    func checksums() {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)

            for table in directory {
                let bytes = machine.contents["etc/acpi/tables"]!
                let slice = Array(bytes[table.offset..<(table.offset + table.length)])
                #expect(sum(slice) == 0, "checksum of \(table.signature)")
            }
            #expect(sum(machine.contents["etc/acpi/rsdp"]!) == 0)
        }
    }

    // MARK: - Loader

    @Test("The loader is a whole number of 128 byte commands")
    func loaderShape() {
        for cpuCount in cpuCounts {
            let files = buildACPI(ACPIPlatform(cpuCount: cpuCount))
            #expect(files.loader.count % 128 == 0)
            #expect(files.loader.count > 0)
        }
    }

    @Test("The loader allocates the RSDP and the tables file with alignment 16 in zone 1")
    func loaderAllocations() {
        let (files, _) = load(cpuCount: 2)
        let commands = stride(from: 0, to: files.loader.count, by: 128).map {
            Array(files.loader[$0..<($0 + 128)])
        }

        let allocations = commands.filter { dword($0, 0) == 1 }
        #expect(allocations.count == 2)
        #expect(text(allocations[0], 4, 13) == "etc/acpi/rsdp")
        #expect(text(allocations[0], 4 + 13, 3) == "\0\0\0")
        #expect(text(allocations[1], 4, 15) == "etc/acpi/tables")
        #expect(text(allocations[1], 4 + 15, 1) == "\0")
        for command in allocations {
            #expect(dword(command, 60) == 16)        // alignment
            #expect(command[64] == 1)                // zone
            // The name is NUL padded through its 56 byte slot.
            #expect(command[4..<60].contains(0))
        }
    }

    @Test("The loader patches the RSDP, the XSDT entries and the FADT with 8 byte pointers")
    func loaderPointers() {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let pointers = machine.pointers

            #expect(pointers.allSatisfy { $0.pointee == "etc/acpi/tables" })
            #expect(pointers.allSatisfy { $0.size == 8 })

            let directory = acpiTableDirectory(files.tables)
            let xsdt = directory.first { $0.signature == "XSDT" }!
            let fadt = directory.first { $0.signature == "FACP" }!

            // The RSDP's XSDT address, then the eight XSDT entries, then X_DSDT.
            let expectedOffsets: [UInt32] = [24, 36, 44, 52, 60, 68, 76, 84, 92,
                                             UInt32(fadt.offset + 140)]
            #expect(pointers.map(\.offset) == expectedOffsets)
            #expect(pointers.allSatisfy { $0.file == "etc/acpi/rsdp" || $0.file == "etc/acpi/tables" })
            #expect(xsdt.length == 100)
        }
    }

    @Test("The loader checksums every table once and the RSDP twice")
    func loaderChecksums() {
        for cpuCount in cpuCounts {
            let (files, machine) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)

            let tableChecksums = machine.checksums.filter { $0.file == "etc/acpi/tables" }
            #expect(tableChecksums.count == directory.count)
            for (check, table) in zip(tableChecksums, directory) {
                #expect(check.result == UInt32(table.offset + 9))
                #expect(check.start == UInt32(table.offset))
                #expect(check.length == UInt32(table.length))
            }

            let rsdpChecksums = machine.checksums.filter { $0.file == "etc/acpi/rsdp" }
            #expect(rsdpChecksums.count == 2)
            #expect(rsdpChecksums[0].result == 8)
            #expect(rsdpChecksums[0].start == 0)
            #expect(rsdpChecksums[0].length == 20)
            #expect(rsdpChecksums[1].result == 32)
            #expect(rsdpChecksums[1].start == 0)
            #expect(rsdpChecksums[1].length == 36)

            // The checksum commands come after every allocation and pointer.
            let commands = stride(from: 0, to: files.loader.count, by: 128).map {
                Array(files.loader[$0..<($0 + 128)])
            }
            let types = commands.map { dword($0, 0) }
            #expect(types.filter { $0 == 3 }.count == directory.count + 2)
            #expect(types.last == 3)
        }
    }

    // MARK: - DSDT PCI coherency

    @Test("The DSDT declares PCI0 as non-coherent so Linux keeps DMA cache maintenance")
    func dsdtPCI0NonCoherent() throws {
        for cpuCount in cpuCounts {
            let (files, _) = load(cpuCount: cpuCount)
            let directory = acpiTableDirectory(files.tables)
            let dsdtOffset = try #require(directory.first { $0.signature == "DSDT" }).offset
            let dsdt = Array(files.tables[dsdtOffset..<dsdtOffset + 800])

            // `Name(_CCA, operand)` encodes as 0x08 + "_CCA" + the operand
            // byte. The VMM reads guest RAM without snooping, so a 1 here
            // would make Linux skip cache maintenance for PCI DMA and see
            // stale (zero) buffers.
            let signature: [UInt8] = [0x08] + Array("_CCA".utf8)
            let cca = try #require(
                dsdt.firstRange(of: signature),
                "the DSDT must declare _CCA for PCI0")
            #expect(cca.lowerBound + signature.count < dsdt.endIndex)
            #expect(dsdt[cca.lowerBound + signature.count] == 0x01,
                    "_CCA must be 1 (coherent: HVF guest RAM is cacheable on coherent CPUs)")
        }
    }

    // MARK: - Platform variations

    @Test("The tables follow the platform's addresses and interrupt numbers")
    func platformVariations() throws {
        let platform = ACPIPlatform(
            cpuCount: 2, gicDistributorBase: 0x0801_0000, gicRedistributorBase: 0x0A01_0000,
            gicRedistributorStride: 0x2_0000, msiFrameBase: 0x0803_0000,
            msiSPIBase: 96, msiSPICount: 32, uartBase: 0x0901_0000, uartINTID: 34,
            ecamBase: 0x3F10_0000, busCount: 8, mmio32Base: 0x1000_0000,
            mmio32Size: 0x2F00_0000, intxINTIDBase: 35)
        let files = buildACPI(platform)
        let directory = acpiTableDirectory(files.tables)

        let madtOffset = try #require(directory.first { $0.signature == "APIC" }).offset
        // Distributor sits after the two GICCs.
        let gicd = madtOffset + 44 + 2 * 80
        #expect(qword(files.tables, gicd + 8) == 0x0801_0000)
        #expect(qword(files.tables, gicd + 24 + 4) == 0x0A01_0000)
        #expect(dword(files.tables, gicd + 24 + 12) == UInt32(0x2_0000 * 2))
        #expect(qword(files.tables, gicd + 40 + 8) == 0x0803_0000)
        #expect(word(files.tables, gicd + 40 + 20) == 32)
        #expect(word(files.tables, gicd + 40 + 22) == 96)

        let mcfgOffset = try #require(directory.first { $0.signature == "MCFG" }).offset
        #expect(qword(files.tables, mcfgOffset + 44) == 0x3F10_0000)
        #expect(files.tables[mcfgOffset + 55] == 7)

        let spcrOffset = try #require(directory.first { $0.signature == "SPCR" }).offset
        #expect(qword(files.tables, spcrOffset + 44) == 0x0901_0000)
        #expect(dword(files.tables, spcrOffset + 54) == 34)
    }
}
