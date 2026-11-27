import Foundation
import Testing

@testable import VMMCore

/// Encodes the 28 byte big endian `opt/org.secant/gpu-fb` record.
private func gpuFBRecord(
    address: UInt64,
    fourCC: UInt32 = RamFBConfig.xrgb8888,
    flags: UInt32 = 0,
    width: UInt32,
    height: UInt32,
    stride: UInt32
) -> [UInt8] {
    var bytes: [UInt8] = []
    for index in (0..<8).reversed() { bytes.append(UInt8(truncatingIfNeeded: address >> (8 * UInt64(index)))) }
    for value in [fourCC, flags, width, height, stride] {
        for index in (0..<4).reversed() { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt32(index)))) }
    }
    return bytes
}

@Suite("Boot framebuffer mapping")
struct BootFramebufferMappingTests {
    static let size: UInt64 = 0x100_0000
    static let window: Range<UInt64> = 0x1000_0000..<0x3F00_0000

    @Test("Nothing is mapped while decoding is disabled or the BAR is unassigned")
    func noMappingWithoutDecode() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)

        #expect(mapping.update(barAddress: 0x1000_0000, memoryEnabled: false).isEmpty)
        #expect(mapping.update(barAddress: 0, memoryEnabled: true).isEmpty)
        #expect(mapping.mappedBase == nil)
    }

    @Test("An assigned BAR inside the window is mapped once, and repeated updates change nothing")
    func mapsOnce() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)

        #expect(mapping.update(barAddress: 0x1000_0000, memoryEnabled: true) == [.map(base: 0x1000_0000)])
        #expect(mapping.update(barAddress: 0x1000_0000, memoryEnabled: true).isEmpty)
        #expect(mapping.mappedBase == 0x1000_0000)
    }

    @Test("Moving the BAR unmaps the old base before mapping the new one")
    func moveUnmapsFirst() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)
        _ = mapping.update(barAddress: 0x1000_0000, memoryEnabled: true)

        #expect(mapping.update(barAddress: 0x2000_0000, memoryEnabled: true)
            == [.unmap(base: 0x1000_0000), .map(base: 0x2000_0000)])
        #expect(mapping.mappedBase == 0x2000_0000)
    }

    @Test("Clearing Memory Space Enable unmaps the BAR and keeps the address for a later enable")
    func disableUnmaps() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)
        _ = mapping.update(barAddress: 0x2000_0000, memoryEnabled: true)

        #expect(mapping.update(barAddress: 0x2000_0000, memoryEnabled: false) == [.unmap(base: 0x2000_0000)])
        #expect(mapping.mappedBase == nil)
        #expect(mapping.update(barAddress: 0x2000_0000, memoryEnabled: true) == [.map(base: 0x2000_0000)])
    }

    @Test("A BAR outside the window, straddling its end, or misaligned is not mapped")
    func rejectsUnusableAddresses() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)

        #expect(mapping.update(barAddress: 0x0800_0000, memoryEnabled: true).isEmpty)
        #expect(mapping.update(barAddress: 0x3E00_0000, memoryEnabled: true).isEmpty)
        #expect(mapping.update(barAddress: 0x1000_4000, memoryEnabled: true).isEmpty)
        #expect(mapping.mappedBase == nil)
    }

    @Test("Moving to an unusable address unmaps the old base and maps nothing")
    func movingToUnusableAddress() {
        var mapping = BootFramebufferMapping(window: Self.window, size: Self.size)
        _ = mapping.update(barAddress: 0x1000_0000, memoryEnabled: true)

        #expect(mapping.update(barAddress: 0x0800_0000, memoryEnabled: true) == [.unmap(base: 0x1000_0000)])
        #expect(mapping.mappedBase == nil)
    }
}

@Suite("Boot framebuffer configuration")
struct BootFramebufferConfigTests {
    static let barAddress: UInt64 = 0x1000_0000
    static let size: UInt64 = 0x100_0000

    private func parse(
        address: UInt64 = Self.barAddress,
        fourCC: UInt32 = RamFBConfig.xrgb8888,
        width: UInt32, height: UInt32, stride: UInt32
    ) -> Result<RamFBConfig, BootFramebufferConfigError> {
        BootFramebufferConfig.parse(
            gpuFBRecord(address: address, fourCC: fourCC, width: width, height: height, stride: stride),
            barAddress: Self.barAddress,
            size: Self.size
        )
    }

    @Test("A record at the BAR address with XR24 and a valid geometry is accepted")
    func acceptsValidRecord() throws {
        let config = try parse(width: 1024, height: 768, stride: 4096).get()

        #expect(config.address == Self.barAddress)
        #expect(config.width == 1024)
        #expect(config.height == 768)
        #expect(config.stride == 4096)
    }

    @Test("A stride of zero means width times four bytes")
    func zeroStrideMeansPackedRows() throws {
        let config = try parse(width: 640, height: 480, stride: 0).get()

        #expect(config.stride == 640 * 4)
    }

    @Test("A record that names another address than the BAR is refused")
    func addressMustMatchBAR() {
        #expect(parse(address: 0x2000_0000, width: 640, height: 480, stride: 0)
            == .failure(.addressMismatch(requested: 0x2000_0000, barAddress: Self.barAddress)))
    }

    @Test("A BAR that is not assigned refuses every record")
    func unassignedBARRefusesRecords() {
        let record = gpuFBRecord(address: 0, width: 640, height: 480, stride: 0)

        #expect(BootFramebufferConfig.parse(record, barAddress: 0, size: Self.size)
            == .failure(.addressMismatch(requested: 0, barAddress: 0)))
    }

    @Test("Only XR24 is accepted")
    func onlyXR24() {
        let bgra: UInt32 = 0x4247_5241  // 'ARGB' read as a big endian word, not XR24
        #expect(parse(fourCC: bgra, width: 640, height: 480, stride: 0) == .failure(.unsupportedFormat))
    }

    @Test("Width and height must be at least 16 pixels")
    func minimumSize() {
        #expect(parse(width: 15, height: 480, stride: 0) == .failure(.frameTooSmall(width: 15, height: 480)))
        #expect(parse(width: 640, height: 15, stride: 0) == .failure(.frameTooSmall(width: 640, height: 15)))
        #expect((try? parse(width: 16, height: 16, stride: 0).get()) != nil)
    }

    @Test("A stride narrower than a row is refused")
    func strideMustCoverRow() {
        #expect(parse(width: 640, height: 480, stride: 2000)
            == .failure(.strideTooNarrow(stride: 2000, rowBytes: 2560)))
    }

    @Test("The visible bytes must fit inside the 16 MiB framebuffer")
    func mustFitInFramebuffer() {
        // 4095 rows of 4096 bytes plus one 4096 byte row is exactly 16 MiB.
        #expect((try? parse(width: 1024, height: 4096, stride: 4096).get()) != nil)
        // One more row does not fit.
        #expect(parse(width: 1024, height: 4097, stride: 4096)
            == .failure(.frameTooLarge(bytes: 4097 * 4096)))
    }

    @Test("A record of the wrong length is refused")
    func wrongLength() {
        let short = Array(gpuFBRecord(address: Self.barAddress, width: 640, height: 480, stride: 0).dropLast())

        #expect(BootFramebufferConfig.parse(short, barAddress: Self.barAddress, size: Self.size)
            == .failure(.malformedRecord(count: 27)))
    }
}
