import Foundation
import Testing

@testable import SecantCore

// The TPM pieces of the firmware description: the TPM2 table, the TPM0 device in
// the DSDT and the tcg,tpm-tis-mmio node in the device tree. Each appears only when
// the machine has a TPM.

private let tpmBase: UInt64 = 0x0C00_0000
private let tpmSize: UInt64 = 0x5000

private func platform(tpm: Bool) -> ACPIPlatform {
    ACPIPlatform(
        cpuCount: 2,
        eventDevice: ACPIEventDevice(base: 0x0908_0000, interruptINTID: 39),
        tpm: tpm ? ACPITPM(base: tpmBase, size: tpmSize) : nil
    )
}

private func littleEndian(_ value: UInt64, width: Int) -> [UInt8] {
    (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}

private func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard needle.count <= haystack.count else { return false }
    for start in 0...(haystack.count - needle.count) where haystack[start..<(start + needle.count)].elementsEqual(needle) {
        return true
    }
    return false
}

private func tableBytes(_ files: ACPIFiles, _ signature: String) -> [UInt8]? {
    guard let entry = acpiTableDirectory(files.tables).first(where: { $0.signature == signature }) else {
        return nil
    }
    return Array(files.tables[entry.offset..<(entry.offset + entry.length)])
}

private func u32(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    bytes[offset..<(offset + 4)].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
}

private func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    bytes[offset..<(offset + 8)].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
}

/// Memory32Fixed(ReadWrite, tpmBase, tpmSize), as the AML encoder writes it.
private let tpmMemoryDescriptor: [UInt8] = [0x86, 0x09, 0x00, 0x01]
    + littleEndian(tpmBase, width: 4) + littleEndian(tpmSize, width: 4)

@Suite("ACPI TPM2 table and TPM0 device")
struct ACPITPMTests {
    @Test("With a TPM, the TPM2 table is 76 bytes, revision 4, and describes CRB at the control area")
    func tpm2Table() throws {
        let files = buildACPI(platform(tpm: true))
        let table = try #require(tableBytes(files, "TPM2"))
        #expect(table.count == 76)
        #expect(table[8] == 4)                                    // revision
        #expect(u32(table, 4) == 76)                              // length
        #expect(u32(table, 36) == 0)                              // PlatformClass 0 (client), reserved 0
        #expect(u64(table, 40) == tpmBase + 0x40)                 // control area: CTRL_REQ
        #expect(u32(table, 48) == 7)                              // StartMethod CRB
        #expect(table[52..<64].allSatisfy { $0 == 0 })            // start method parameters
        #expect(u32(table, 64) == 0)                              // LAML
        #expect(u64(table, 68) == 0)                              // LASA
    }

    @Test("The XSDT lists the TPM2 table only when there is a TPM")
    func xsdtEntries() throws {
        let with = buildACPI(platform(tpm: true))
        let without = buildACPI(platform(tpm: false))
        let xsdtWith = try #require(tableBytes(with, "XSDT"))
        let xsdtWithout = try #require(tableBytes(without, "XSDT"))
        #expect(xsdtWith.count == 36 + 9 * 8)
        #expect(xsdtWithout.count == 36 + 8 * 8)
        #expect(tableBytes(without, "TPM2") == nil)
    }

    @Test("The DSDT has a TPM0 device with MSFT0101 identifiers, STA 0x0F and the CRB window")
    func tpm0Device() throws {
        let dsdt = try #require(tableBytes(buildACPI(platform(tpm: true)), "DSDT"))
        #expect(contains(dsdt, Array("TPM0".utf8)))
        #expect(contains(dsdt, Array("_HID".utf8)) && contains(dsdt, Array("MSFT0101\0".utf8)))
        #expect(contains(dsdt, Array("_CID".utf8)))
        #expect(contains(dsdt, Array("_STA".utf8)))
        #expect(contains(dsdt, tpmMemoryDescriptor))
    }

    @Test("Without a TPM the DSDT has no TPM0 device")
    func noTPM0WithoutTPM() throws {
        let dsdt = try #require(tableBytes(buildACPI(platform(tpm: false)), "DSDT"))
        #expect(!contains(dsdt, Array("TPM0".utf8)))
        #expect(!contains(dsdt, Array("MSFT0101".utf8)))
        #expect(!contains(dsdt, tpmMemoryDescriptor))
    }
}

@Suite("Device tree TPM node")
struct DeviceTreeTPMTests {
    private func layout(tpm: Bool) -> MachineLayout {
        var layout = MachineLayout(
            ramBase: 0x4000_0000,
            ramSize: 0x800_0000,
            gicDistributorBase: 0x0800_0000,
            gicDistributorSize: 0x1_0000,
            gicRedistributorBase: 0x0A00_0000,
            gicRedistributorSize: 0xf6_0000,
            uartBase: 0x0900_0000,
            uartSize: 0x1000,
            uartSPI: 1,
            initrdStart: nil,
            initrdEnd: nil,
            bootArgs: ""
        )
        layout.bootMode = .firmware
        if tpm {
            layout.tpmBase = tpmBase
            layout.tpmSize = tpmSize
        }
        return layout
    }

    @Test("With a TPM, a tpm@c000000 node has the TIS compatible string the firmware looks for")
    func nodePresent() {
        let blob = Data(buildDeviceTree(layout(tpm: true)))
        #expect(blob.range(of: Data("tpm@c000000".utf8)) != nil)
        #expect(blob.range(of: Data("tcg,tpm-tis-mmio".utf8)) != nil)
    }

    @Test("Without a TPM there is no TPM node")
    func nodeAbsent() {
        let blob = Data(buildDeviceTree(layout(tpm: false)))
        #expect(blob.range(of: Data("tcg,tpm-tis-mmio".utf8)) == nil)
        #expect(blob.range(of: Data("tpm@".utf8)) == nil)
    }
}
