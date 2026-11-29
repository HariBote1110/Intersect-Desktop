import Testing

@testable import SecantCore

/// The 64 bit PCI memory window above 4 GiB, as the firmware-facing tables see it.
/// Only the 3D configuration adds it; every other layout keeps its old bytes.
private let highWindow: Range<UInt64> = 0x80_0000_0000..<0xC0_0000_0000

private func layout(highWindow: Range<UInt64>?) -> MachineLayout {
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
    layout.pcieHighWindow = highWindow
    return layout
}

/// Big-endian cells as the device tree stores them.
private func bigEndianCells(_ values: [UInt32]) -> [UInt8] {
    values.flatMap { value in
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32(3 - $0))) }
    }
}

private func contains(_ needle: [UInt8], in haystack: [UInt8]) -> Bool {
    guard needle.count <= haystack.count else { return false }
    return (0...(haystack.count - needle.count)).contains { start in
        Array(haystack[start..<(start + needle.count)]) == needle
    }
}

@Suite("64 bit PCI memory window in firmware tables")
struct HighMemoryWindowTests {
    /// The `ranges` entry of the 64 bit window: 0x4300_0000 (64 bit prefetchable
    /// memory), child base, parent base and size, each as two cells.
    private let highRangeCells = bigEndianCells([
        0x4300_0000, 0x80, 0, 0x80, 0, 0x40, 0
    ])

    @Test("The device tree ranges carry the 64 bit prefetchable window only when the machine has one")
    func deviceTreeRangesWithWindow() {
        let withWindow = buildDeviceTree(layout(highWindow: highWindow))
        #expect(contains(highRangeCells, in: withWindow))
        // The 32 bit window stays in both trees.
        #expect(contains(bigEndianCells([0x0200_0000, 0, 0x1000_0000]), in: withWindow))
    }

    @Test("Without a 64 bit window the device tree is unchanged")
    func deviceTreeRangesWithoutWindow() {
        let without = buildDeviceTree(layout(highWindow: nil))
        #expect(!contains(highRangeCells, in: without))
        #expect(!contains(bigEndianCells([0x4300_0000]), in: without))
        #expect(contains(bigEndianCells([0x0200_0000, 0, 0x1000_0000]), in: without))
    }

    @Test("The ACPI QWordMemory descriptor is prefetchable and read/write, with min, max and length")
    func qWordMemoryDescriptor() {
        let descriptor = AML.qWordMemory(min: 0x80_0000_0000, max: 0xBF_FFFF_FFFF)
        let expectedBody: [UInt8] = [0x00, 0x0C, 0x07]             // memory, min/max fixed, cacheable prefetchable RW
            + [UInt8](repeating: 0, count: 8)                       // granularity
            + [0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00]      // minimum
            + [0xFF, 0xFF, 0xFF, 0xFF, 0xBF, 0x00, 0x00, 0x00]      // maximum
            + [UInt8](repeating: 0, count: 8)                       // translation
            + [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00]      // length 256 GiB
        #expect(descriptor == [0x8A, 0x2B, 0x00] + expectedBody)
    }

    @Test("The DSDT root bridge _CRS lists the QWordMemory window only when the machine has one")
    func dsdtWithWindow() {
        var platform = ACPIPlatform(cpuCount: 1)
        let plain = buildDSDT(platform)
        let descriptor = AML.qWordMemory(min: 0x80_0000_0000, max: 0xBF_FFFF_FFFF)
        #expect(!contains(descriptor, in: plain))

        platform.mmio64Window = highWindow
        let windowed = buildDSDT(platform)
        #expect(contains(descriptor, in: windowed))
        // The 32 bit window stays in the same _CRS.
        #expect(contains(AML.dWordMemory(min: 0x1000_0000, max: 0x3EFF_FFFF), in: windowed))
    }
}
