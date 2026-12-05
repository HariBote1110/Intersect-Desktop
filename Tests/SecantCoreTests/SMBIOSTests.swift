import Foundation
import Testing

@testable import SecantCore

/// A structure parsed out of the tables file, with its formatted section and
/// string set separated as DSP0134 defines them.
private struct ParsedStructure {
    let type: UInt8
    let handle: UInt16
    let formatted: [UInt8]
    let strings: [String]
    let range: Range<Int>

    func byte(_ offset: Int) -> UInt8 { formatted[offset] }

    func word(_ offset: Int) -> UInt16 {
        UInt16(formatted[offset]) | UInt16(formatted[offset + 1]) << 8
    }

    func dword(_ offset: Int) -> UInt32 {
        UInt32(formatted[offset])
            | UInt32(formatted[offset + 1]) << 8
            | UInt32(formatted[offset + 2]) << 16
            | UInt32(formatted[offset + 3]) << 24
    }

    func qword(_ offset: Int) -> UInt64 {
        UInt64(dword(offset)) | UInt64(dword(offset + 4)) << 32
    }

    /// Resolves a string field. Index 0 means the field is not present.
    func string(at offset: Int) -> String? {
        let index = Int(formatted[offset])
        guard index > 0, index <= strings.count else { return nil }
        return strings[index - 1]
    }
}

private struct ParsedTable {
    let structures: [ParsedStructure]
    let endOffset: Int
}

/// Walks the concatenated structures. Returns `nil` when a structure is
/// truncated or its string set is not terminated by a double NUL.
private func parse(_ tables: [UInt8]) -> ParsedTable? {
    var structures: [ParsedStructure] = []
    var offset = 0

    while offset + 4 <= tables.count {
        let type = tables[offset]
        let length = Int(tables[offset + 1])
        guard length >= 4, offset + length + 2 <= tables.count else { return nil }

        let handle = UInt16(tables[offset + 2]) | UInt16(tables[offset + 3]) << 8
        let formatted = Array(tables[offset..<(offset + length)])

        var strings: [String] = []
        var cursor = offset + length
        var terminated = false
        if tables[cursor] == 0 {
            // No strings: the unformed section is two NUL bytes.
            guard cursor + 1 < tables.count, tables[cursor + 1] == 0 else { return nil }
            cursor += 2
            terminated = true
        } else {
            while cursor < tables.count {
                let start = cursor
                while cursor < tables.count, tables[cursor] != 0 { cursor += 1 }
                guard cursor + 1 < tables.count else { return nil }
                strings.append(String(decoding: tables[start..<cursor], as: UTF8.self))

                // Each string ends with a NUL; the set ends when a second NUL
                // follows immediately.
                if tables[cursor + 1] == 0 {
                    cursor += 2
                    terminated = true
                    break
                }
                cursor += 1
            }
        }
        guard terminated else { return nil }

        structures.append(
            ParsedStructure(
                type: type, handle: handle, formatted: formatted, strings: strings,
                range: offset..<cursor))
        offset = cursor
    }

    return ParsedTable(structures: structures, endOffset: offset)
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

@Suite("SMBIOS")
struct SMBIOSTests {
    private static let uuid = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    private func build(
        cpuCount: Int = 2,
        ramBase: UInt64 = 0x4000_0000,
        ramSize: UInt64 = 0x1_0000_0000
    ) -> SMBIOSFiles {
        buildSMBIOS(
            SMBIOSPlatform(
                cpuCount: cpuCount, ramBase: ramBase, ramSize: ramSize, uuid: Self.uuid))
    }

    private func structures(of files: SMBIOSFiles) throws -> [ParsedStructure] {
        let table = try #require(parse(files.tables))
        #expect(table.endOffset == files.tables.count)
        return table.structures
    }

    // MARK: - Entry point

    @Test("The anchor is a 24 byte SMBIOS 3.4 entry point whose checksum makes the total zero")
    func anchorIsValid() {
        let files = build()
        let anchor = files.anchor

        #expect(anchor.count == 24)
        #expect(String(decoding: anchor[0..<5], as: UTF8.self) == "_SM3_")

        // Entry point length, major/minor version, document revision and the
        // entry point revision.
        #expect(anchor[6] == 0x18)
        #expect(anchor[7] == 3)
        #expect(anchor[8] == 4)
        #expect(anchor[9] == 0)
        #expect(anchor[10] == 1)
        #expect(anchor[11] == 0)

        // The table maximum size is the exact length of the tables file.
        #expect(dword(anchor, 12) == UInt32(files.tables.count))
        // edk2 ignores the address, so it is left at zero.
        #expect(qword(anchor, 16) == 0)

        let total = anchor.reduce(0) { ($0 &+ Int($1)) & 0xFF }
        #expect(total == 0)
    }

    @Test("The anchor's table maximum size follows the tables file")
    func anchorTracksTableSize() {
        let small = build(cpuCount: 1, ramSize: 0x4000_0000)
        #expect(dword(small.anchor, 12) == UInt32(small.tables.count))

        let large = build(cpuCount: 8, ramSize: 0x1_0000_0000)
        // The size does not depend on the platform, so both runs agree with
        // their own file.
        #expect(dword(large.anchor, 12) == UInt32(large.tables.count))
    }

    // MARK: - Structures

    @Test("The tables walk cleanly from the first structure to the end of the file")
    func tablesWalk() throws {
        let files = build()
        let table = try #require(parse(files.tables))

        #expect(!table.structures.isEmpty)
        #expect(table.endOffset == files.tables.count)
        #expect(table.structures.last?.type == 127)
        #expect(table.structures.last?.range.upperBound == files.tables.count)

        for structure in table.structures {
            // The length byte describes the formatted section, and the parser
            // has already checked the trailing double NUL.
            #expect(structure.formatted.count == Int(structure.byte(1)))
            #expect(structure.formatted.count >= 4)
        }
    }

    @Test("The structures appear in the order the design calls for")
    func typeOrder() throws {
        let files = build()
        let types = try structures(of: files).map(\.type)
        #expect(types == [0, 1, 2, 3, 4, 16, 17, 19, 32, 127])
    }

    @Test("Handles are unique")
    func handlesAreUnique() throws {
        let files = build()
        let handles = try structures(of: files).map(\.handle)
        #expect(Set(handles).count == handles.count)
    }

    // MARK: - Type 1

    @Test("Type 1 stores the UUID with its first three fields little endian")
    func systemUUIDByteOrder() throws {
        let files = build()
        let system = try #require(try structures(of: files).first { $0.type == 1 })
        #expect(system.formatted.count >= 0x1B)

        // DSP0134: time_low, time_mid and time_hi_and_version are stored
        // little endian; clock_seq and node keep their byte order.
        let expected: [UInt8] = [
            0x33, 0x22, 0x11, 0x00,
            0x55, 0x44,
            0x77, 0x66,
            0x88, 0x99,
            0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF
        ]
        #expect(Array(system.formatted[0x08..<0x18]) == expected)

        // Reassembling the fields in big endian order must give back the UUID.
        var restored = Array(system.formatted[0x08..<0x18])
        restored[0...3].reverse()
        restored[4...5].reverse()
        restored[6...7].reverse()
        let rebuilt = UUID(
            uuid: (restored[0], restored[1], restored[2], restored[3],
                   restored[4], restored[5], restored[6], restored[7],
                   restored[8], restored[9], restored[10], restored[11],
                   restored[12], restored[13], restored[14], restored[15]))
        #expect(rebuilt == Self.uuid)
    }

    @Test("Type 0 carries the BIOS vendor, version and date")
    func biosStrings() throws {
        let files = build()
        let bios = try #require(try structures(of: files).first { $0.type == 0 })
        #expect(bios.string(at: 0x04) == "Intersect")
        #expect(bios.string(at: 0x05) == "0.1")
        #expect(bios.string(at: 0x08) == "11/17/2026")
    }

    @Test("Type 1 names the manufacturer and product")
    func systemStrings() throws {
        let files = build()
        let system = try #require(try structures(of: files).first { $0.type == 1 })
        #expect(system.string(at: 0x04) == "Intersect")
        #expect(system.string(at: 0x05) == "Intersect VM")
    }

    // MARK: - Type 4

    @Test("Type 4 carries the requested processor version string")
    func processorStrings() throws {
        let files = buildSMBIOS(
            SMBIOSPlatform(
                cpuCount: 2,
                ramBase: 0x4000_0000,
                ramSize: 0x1_0000_0000,
                uuid: Self.uuid,
                processorVersion: "Apple M4"))
        let processor = try #require(try structures(of: files).first { $0.type == 4 })
        #expect(processor.string(at: 0x04) == "CPU0")
        #expect(processor.string(at: 0x07) == "Arm")
        #expect(processor.string(at: 0x10) == "Apple M4")
    }

    @Test("hostProcessorVersion reads a non-empty brand string on macOS")
    func hostProcessorVersionReadsBrand() {
        let brand = SMBIOSPlatform.hostProcessorVersion()
        #expect(!brand.isEmpty)
    }

    @Test("Type 4 reports one enabled processor with the requested cores and threads")
    func processorCounts() throws {
        let files = build(cpuCount: 4)
        let processor = try #require(try structures(of: files).first { $0.type == 4 })

        #expect(processor.byte(0x05) == 0x03)     // Central Processor
        #expect(processor.byte(0x18) == 0x41)     // Populated, enabled
        #expect(processor.byte(0x23) == 4)        // Core Count
        #expect(processor.byte(0x24) == 4)        // Core Enabled
        #expect(processor.byte(0x25) == 4)        // Thread Count
        #expect(processor.word(0x2A) == 4)        // Core Count 2
        #expect(processor.word(0x2C) == 4)        // Core Enabled 2
        #expect(processor.word(0x2E) == 4)        // Thread Count 2
    }

    @Test("Type 4 reports the requested core count for a single CPU too")
    func processorCountsSingleCPU() throws {
        let files = build(cpuCount: 1)
        let processor = try #require(try structures(of: files).first { $0.type == 4 })
        #expect(processor.byte(0x23) == 1)
        #expect(processor.word(0x2A) == 1)
    }

    @Test("A core count of 256 or more moves the count into the wide fields")
    func processorCountsWide() throws {
        let files = build(cpuCount: 300)
        let processor = try #require(try structures(of: files).first { $0.type == 4 })
        #expect(processor.byte(0x23) == 0xFF)     // Core Count saturates
        #expect(processor.byte(0x24) == 0xFF)     // Core Enabled saturates
        #expect(processor.word(0x2A) == 300)      // Core Count 2
        #expect(processor.word(0x2C) == 300)      // Core Enabled 2
        #expect(processor.word(0x2E) == 300)      // Thread Count 2
    }

    // MARK: - Memory

    @Test("Types 16, 17 and 19 agree with the RAM size and base")
    func memoryCapacity() throws {
        let ramBase: UInt64 = 0x4000_0000
        let ramSize: UInt64 = 0x1_0000_0000
        let files = build(ramBase: ramBase, ramSize: ramSize)
        let structures = try structures(of: files)

        let array = try #require(structures.first { $0.type == 16 })
        #expect(array.byte(0x04) == 0x03)              // System board
        #expect(array.byte(0x05) == 0x03)              // System memory
        #expect(array.dword(0x07) == 0x0040_0000)      // Maximum Capacity, KiB
        #expect(array.qword(0x0F) == 0)                // Extended field unused
        #expect(array.word(0x0D) == 1)                 // Number of Devices

        let device = try #require(structures.first { $0.type == 17 })
        #expect(UInt64(device.word(0x0C)) * 1024 * 1024 == ramSize)
        #expect(device.dword(0x1C) == 0)               // Extended Size unused
        #expect(device.word(0x04) == array.handle)     // Array Handle
        #expect(device.string(at: 0x10) == "DIMM 0")   // Device Locator
        #expect(device.string(at: 0x11) == "BANK 0")   // Bank Locator

        let mapped = try #require(structures.first { $0.type == 19 })
        let startKiB = UInt64(mapped.dword(0x04))
        let endKiB = UInt64(mapped.dword(0x08))
        #expect(startKiB == ramBase / 1024)
        #expect(endKiB == (ramBase + ramSize) / 1024 - 1)
        #expect(mapped.qword(0x0F) == 0)               // Extended fields unused
        #expect(mapped.qword(0x17) == 0)
        #expect(mapped.word(0x0C) == array.handle)     // Array Handle
        #expect((endKiB - startKiB + 1) * 1024 == ramSize)
    }

    @Test("A memory range above the 32 bit limits uses the extended fields")
    func memoryAboveThirtyTwoBitLimits() throws {
        let ramBase: UInt64 = 0x1_0000_0000_00       // 1 TiB
        let ramSize: UInt64 = 0x4_0000_0000_00       // 4 TiB
        let files = build(ramBase: ramBase, ramSize: ramSize)
        let structures = try structures(of: files)

        let array = try #require(structures.first { $0.type == 16 })
        // The kilobyte field cannot hold this, so it defers to the extended
        // field with the sentinel value.
        #expect(array.dword(0x07) == 0x8000_0000)
        #expect(array.qword(0x0F) == ramSize)

        let device = try #require(structures.first { $0.type == 17 })
        // Sizes at or above 0x7FFF MiB defer to the extended size field.
        #expect(device.word(0x0C) == 0x7FFF)
        #expect(UInt64(device.dword(0x1C)) * 1024 * 1024 == ramSize)

        let mapped = try #require(structures.first { $0.type == 19 })
        #expect(mapped.dword(0x04) == 0xFFFF_FFFF)
        #expect(mapped.dword(0x08) == 0xFFFF_FFFF)
        #expect(mapped.qword(0x0F) == ramBase)
        #expect(mapped.qword(0x17) == ramBase + ramSize - 1)
    }

    // MARK: - Cross references

    @Test("Cross references point at the structures the design intends")
    func crossReferences() throws {
        let files = build()
        let structures = try structures(of: files)

        let chassis = try #require(structures.first { $0.type == 3 })
        let baseboard = try #require(structures.first { $0.type == 2 })
        #expect(baseboard.word(0x0B) == chassis.handle)

        let array = try #require(structures.first { $0.type == 16 })
        let device = try #require(structures.first { $0.type == 17 })
        let mapped = try #require(structures.first { $0.type == 19 })
        #expect(device.word(0x04) == array.handle)
        #expect(mapped.word(0x0C) == array.handle)
    }

    @Test("Type 32 reports no boot errors")
    func bootStatus() throws {
        let files = build()
        let boot = try #require(try structures(of: files).first { $0.type == 32 })
        #expect(boot.formatted.count >= 0x0B)
        #expect(boot.byte(0x0A) == 0)             // No errors detected
    }
}
