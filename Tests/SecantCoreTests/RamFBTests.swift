import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import SecantCore

/// The only FourCC `RamFB` accepts ('XR24', XRGB8888).
private let xrgb8888: UInt32 = 0x3432_5258

/// Owns the host allocation that backs guest RAM for one test.
private final class MemoryOwner {
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(base: UInt64, size: Int) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

/// A failure inside a helper, so helpers can stop a test early.
private struct TestFailure: Error, CustomStringConvertible {
    var description: String
}

/// Builds the 28 byte, big endian record edk2 writes to `etc/ramfb`.
private func ramfbBytes(
    address: UInt64,
    fourCC: UInt32 = xrgb8888,
    flags: UInt32 = 0,
    width: UInt32,
    height: UInt32,
    stride: UInt32
) -> [UInt8] {
    var bytes: [UInt8] = []
    for value in [address] {
        bytes.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
    }
    for value in [fourCC, flags, width, height, stride] {
        bytes.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
    }
    return bytes
}

/// Describes one pixel of the frame the guest writes: memory order B, G, R, X.
private struct GuestPixel {
    var blue: UInt8
    var green: UInt8
    var red: UInt8
    var pad: UInt8

    func bytes() -> [UInt8] { [blue, green, red, pad] }
}

/// The RGBA value `snapshotRGBA` must report for `GuestPixel`.
private func rgba(_ pixel: GuestPixel) -> [UInt8] {
    [pixel.red, pixel.green, pixel.blue, 255]
}

private struct Harness {
    static let ramBase: UInt64 = 0x4000_0000
    static let ramSize = 0x2_0000

    /// Guest address of the frame buffer, well inside RAM.
    static let frameBase = ramBase + 0x1000

    let owner: MemoryOwner
    let ramfb: RamFB

    init() {
        let owner = MemoryOwner(base: Self.ramBase, size: Self.ramSize)
        self.owner = owner
        self.ramfb = RamFB(memory: owner.memory)
    }

    var memory: GuestMemory { owner.memory }

    /// Writes the pixels row by row at `gpa`, padding each row to `stride`.
    func putFrame(_ rows: [[GuestPixel]], at gpa: UInt64, stride: Int) {
        for (row, pixels) in rows.enumerated() {
            let rowGPA = gpa + UInt64(row * stride)
            for (column, pixel) in pixels.enumerated() {
                let pixelGPA = rowGPA + UInt64(column * 4)
                guard let destination = memory.pointer(at: pixelGPA, length: 4) else { continue }
                for (index, byte) in pixel.bytes().enumerated() {
                    destination.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
                }
            }
            // Padding bytes must never leak into the snapshot.
            let padding = stride - pixels.count * 4
            if padding > 0, let destination = memory.pointer(at: rowGPA + UInt64(pixels.count * 4), length: padding) {
                for index in 0..<padding {
                    destination.storeBytes(of: 0xEE, toByteOffset: index, as: UInt8.self)
                }
            }
        }
    }

    /// Configures the device for a frame at `frameBase`.
    func configure(width: UInt32, height: UInt32, stride: UInt32, address: UInt64 = frameBase) {
        ramfb.configure(
            ramfbBytes(address: address, width: width, height: height, stride: stride)
        )
    }
}

/// Reads a PNG back into top-down RGBA8 bytes.
private func loadPixels(_ url: URL, width: Int, height: Int) throws -> [UInt8] {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        throw TestFailure(description: "the written file is not an image")
    }
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw TestFailure(description: "the image has no first frame")
    }
    guard let colourSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
        throw TestFailure(description: "no sRGB colour space")
    }

    let byteCount = width * height * 4
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
    defer { buffer.deallocate() }
    buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

    guard
        let context = CGContext(
            data: buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colourSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    else {
        throw TestFailure(description: "no bitmap context")
    }

    // A bitmap context stores its first row in memory as the top row of the
    // image, so drawing the image without a transform keeps the PNG top down.
    context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

    return (0..<byteCount).map { buffer.loadUnaligned(fromByteOffset: $0, as: UInt8.self) }
}

/// Compares two colour channels, allowing for colour space rounding.
private func isClose(_ actual: UInt8, _ expected: UInt8) -> Bool {
    abs(Int(actual) - Int(expected)) <= 1
}

private func rgbaAt(_ pixels: [UInt8], x: Int, y: Int, width: Int) -> [UInt8] {
    let offset = (y * width + x) * 4
    return Array(pixels[offset..<(offset + 4)])
}

@Suite("RamFB")
struct RamFBTests {
    // MARK: - RamFBConfig

    @Test("The 28 byte big endian record is decoded field by field")
    func decodeConfig() throws {
        let config = try #require(
            RamFBConfig(
                bytes: ramfbBytes(
                    address: 0x0000_0001_2345_6789,
                    flags: 0x0000_0001,
                    width: 1024,
                    height: 768,
                    stride: 4096
                )
            )
        )

        #expect(config.address == 0x0000_0001_2345_6789)
        #expect(config.fourCC == xrgb8888)
        #expect(config.flags == 1)
        #expect(config.width == 1024)
        #expect(config.height == 768)
        #expect(config.stride == 4096)
    }

    @Test("A record whose fields would read differently little endian is decoded as big endian")
    func decodeIsBigEndian() throws {
        // 0x0000_4000_0000_0000 has the same bytes only in big endian order.
        let config = try #require(
            RamFBConfig(
                bytes: ramfbBytes(address: 0x4000_0000, width: 640, height: 480, stride: 2560)
            )
        )

        #expect(config.address == 0x4000_0000)
        #expect(config.width == 640)
        #expect(config.height == 480)
        #expect(config.stride == 2560)
    }

    @Test("Records of the wrong length are rejected")
    func rejectWrongLength() {
        let bytes = ramfbBytes(address: 0x4000_0000, width: 640, height: 480, stride: 2560)

        #expect(RamFBConfig(bytes: Array(bytes.prefix(27))) == nil)
        #expect(RamFBConfig(bytes: bytes + [0]) == nil)
        #expect(RamFBConfig(bytes: []) == nil)
    }

    @Test("A record with another FourCC is rejected")
    func rejectWrongFourCC() {
        let bytes = ramfbBytes(
            address: 0x4000_0000,
            fourCC: 0x3432_4247,  // 'BG24'
            width: 640,
            height: 480,
            stride: 2560
        )

        #expect(RamFBConfig(bytes: bytes) == nil)
    }

    // MARK: - configure

    @Test("Configuring stores the decoded record")
    func configureStoresConfig() throws {
        let harness = Harness()
        harness.configure(width: 800, height: 600, stride: 3200)

        let config = try #require(harness.ramfb.config)
        #expect(config.address == Harness.frameBase)
        #expect(config.fourCC == xrgb8888)
        #expect(config.width == 800)
        #expect(config.height == 600)
        #expect(config.stride == 3200)
    }

    @Test("A record with the wrong FourCC leaves the device unconfigured")
    func configureRejectsWrongFourCC() {
        let harness = Harness()
        harness.ramfb.configure(
            ramfbBytes(
                address: Harness.frameBase,
                fourCC: 0x3432_4247,
                width: 640,
                height: 480,
                stride: 2560
            )
        )

        #expect(harness.ramfb.config == nil)
        #expect(harness.ramfb.snapshotRGBA() == nil)
    }

    @Test("A record of the wrong length leaves the device unconfigured")
    func configureRejectsWrongLength() {
        let harness = Harness()
        harness.ramfb.configure([UInt8](repeating: 0, count: 12))

        #expect(harness.ramfb.config == nil)
    }

    // MARK: - snapshotRGBA

    @Test("An unconfigured device has no snapshot")
    func snapshotWithoutConfig() {
        let harness = Harness()
        #expect(harness.ramfb.snapshotRGBA() == nil)
    }

    @Test("The snapshot reports the red, green and blue channels in RGBA order")
    func snapshotSwizzlesChannels() {
        let harness = Harness()
        let rows = [
            [
                GuestPixel(blue: 0x01, green: 0x02, red: 0x03, pad: 0xFF),
                GuestPixel(blue: 0x11, green: 0x12, red: 0x13, pad: 0x00),
            ],
            [
                GuestPixel(blue: 0x21, green: 0x22, red: 0x23, pad: 0xEE),
                GuestPixel(blue: 0x31, green: 0x32, red: 0x33, pad: 0x7F),
            ],
        ]
        harness.putFrame(rows, at: Harness.frameBase, stride: 8)
        harness.configure(width: 2, height: 2, stride: 8)

        let snapshot = harness.ramfb.snapshotRGBA()
        #expect(snapshot?.width == 2)
        #expect(snapshot?.height == 2)

        let expected = rows.flatMap { $0 }.flatMap { rgba($0) }
        #expect(snapshot?.pixels == expected)
        #expect(snapshot?.pixels == [
            0x03, 0x02, 0x01, 255,
            0x13, 0x12, 0x11, 255,
            0x23, 0x22, 0x21, 255,
            0x33, 0x32, 0x31, 255,
        ])
    }

    @Test("A stride wider than the row skips the padding between rows")
    func snapshotHonoursStride() {
        let harness = Harness()
        let rows = [
            [GuestPixel(blue: 0x10, green: 0x20, red: 0x30, pad: 0x00)],
            [GuestPixel(blue: 0x40, green: 0x50, red: 0x60, pad: 0x00)],
            [GuestPixel(blue: 0x70, green: 0x80, red: 0x90, pad: 0x00)],
        ]
        // 1 pixel wide, 16 bytes per row: 12 bytes of padding after each pixel.
        harness.putFrame(rows, at: Harness.frameBase, stride: 16)
        harness.configure(width: 1, height: 3, stride: 16)

        let snapshot = harness.ramfb.snapshotRGBA()
        #expect(snapshot?.width == 1)
        #expect(snapshot?.height == 3)
        #expect(snapshot?.pixels == [
            0x30, 0x20, 0x10, 255,
            0x60, 0x50, 0x40, 255,
            0x90, 0x80, 0x70, 255,
        ])
    }

    @Test("The snapshot is empty when the frame buffer lies outside guest RAM")
    func snapshotOutsideRAM() {
        let harness = Harness()
        // One byte past the end of RAM.
        harness.configure(width: 2, height: 2, stride: 8, address: Harness.ramBase + UInt64(Harness.ramSize))
        #expect(harness.ramfb.snapshotRGBA() == nil)

        // The frame starts inside RAM but its last row runs past the end.
        harness.configure(
            width: 2,
            height: 2,
            stride: 8,
            address: Harness.ramBase + UInt64(Harness.ramSize) - 8
        )
        #expect(harness.ramfb.snapshotRGBA() == nil)
    }

    @Test("A frame buffer that ends exactly at the end of RAM is readable")
    func snapshotEndsAtRAMBoundary() {
        let harness = Harness()
        let address = Harness.ramBase + UInt64(Harness.ramSize) - 8
        harness.putFrame(
            [
                [GuestPixel(blue: 0x01, green: 0x02, red: 0x03, pad: 0)],
                [GuestPixel(blue: 0x04, green: 0x05, red: 0x06, pad: 0)],
            ],
            at: address,
            stride: 4
        )
        harness.configure(width: 1, height: 2, stride: 4, address: address)

        #expect(harness.ramfb.snapshotRGBA()?.pixels == [
            0x03, 0x02, 0x01, 255,
            0x06, 0x05, 0x04, 255,
        ])
    }

    @Test("A later configuration replaces the earlier one")
    func reconfigure() {
        let harness = Harness()
        let rows = [
            [GuestPixel(blue: 0x01, green: 0x02, red: 0x03, pad: 0)],
            [GuestPixel(blue: 0x04, green: 0x05, red: 0x06, pad: 0)],
        ]
        harness.putFrame(rows, at: Harness.frameBase, stride: 4)
        harness.configure(width: 1, height: 2, stride: 4)
        #expect(harness.ramfb.snapshotRGBA()?.height == 2)

        harness.configure(width: 1, height: 1, stride: 4)
        #expect(harness.ramfb.snapshotRGBA()?.height == 1)
    }

    // MARK: - writePNG

    @Test("writePNG writes an image with the frame's size and colours")
    func writePNG() throws {
        let harness = Harness()
        let width = 4
        let height = 3
        let black = GuestPixel(blue: 0, green: 0, red: 0, pad: 0)
        var rows = [[GuestPixel]](repeating: [GuestPixel](repeating: black, count: width), count: height)
        rows[0][0] = GuestPixel(blue: 0xC8, green: 0x32, red: 0x10, pad: 0)
        rows[0][width - 1] = GuestPixel(blue: 0x10, green: 0x80, red: 0xF0, pad: 0)
        rows[height - 1][1] = GuestPixel(blue: 0xFF, green: 0x00, red: 0x40, pad: 0)

        harness.putFrame(rows, at: Harness.frameBase, stride: width * 4 + 16)
        harness.configure(width: UInt32(width), height: UInt32(height), stride: UInt32(width * 4 + 16))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ramfb-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try harness.ramfb.writePNG(to: url)

        let pixels = try loadPixels(url, width: width, height: height)

        for y in 0..<height {
            for x in 0..<width {
                let expected = rgba(rows[y][x])
                let actual = rgbaAt(pixels, x: x, y: y, width: width)
                #expect(isClose(actual[0], expected[0]), "red at (\(x),\(y))")
                #expect(isClose(actual[1], expected[1]), "green at (\(x),\(y))")
                #expect(isClose(actual[2], expected[2]), "blue at (\(x),\(y))")
                #expect(actual[3] == 255, "alpha at (\(x),\(y))")
            }
        }
    }

    @Test("writePNG fails when the device is not configured")
    func writePNGWithoutConfig() {
        let harness = Harness()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ramfb-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: (any Error).self) { try harness.ramfb.writePNG(to: url) }
    }

    @Test("writePNG fails when the frame buffer lies outside guest RAM")
    func writePNGOutsideRAM() {
        let harness = Harness()
        harness.configure(
            width: 2,
            height: 2,
            stride: 8,
            address: Harness.ramBase + UInt64(Harness.ramSize)
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ramfb-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: (any Error).self) { try harness.ramfb.writePNG(to: url) }
    }

    // MARK: - Warm reset (V4e)

    @Test("Reset drops the stored configuration so no frame is reported")
    func resetDropsConfig() {
        let harness = Harness()
        harness.configure(width: 2, height: 2, stride: 8)
        #expect(harness.ramfb.config != nil)
        #expect(harness.ramfb.snapshotRGBA() != nil)

        harness.ramfb.reset()

        #expect(harness.ramfb.config == nil)
        #expect(harness.ramfb.snapshotRGBA() == nil)
    }

    @Test("Reset on an unconfigured device changes nothing")
    func resetWithoutConfig() {
        let harness = Harness()
        harness.ramfb.reset()
        #expect(harness.ramfb.config == nil)
    }

    @Test("Configuring again after a reset is idempotent")
    func reconfigureAfterReset() {
        let harness = Harness()
        let rows = [[GuestPixel(blue: 0x01, green: 0x02, red: 0x03, pad: 0)]]
        harness.putFrame(rows, at: Harness.frameBase, stride: 4)
        harness.configure(width: 1, height: 1, stride: 4)
        harness.ramfb.reset()

        harness.configure(width: 1, height: 1, stride: 4)
        harness.configure(width: 1, height: 1, stride: 4)

        #expect(harness.ramfb.snapshotRGBA()?.pixels == [0x03, 0x02, 0x01, 255])
    }

    @Test("A reset record of zeroes is ignored like any other unusable record")
    func zeroedRecordIsRejected() {
        // The matching fw_cfg side zeroes `etc/ramfb` on a reset; the model must
        // not mistake that all-zero record for a valid frame.
        let harness = Harness()
        harness.ramfb.configure([UInt8](repeating: 0, count: RamFBConfig.byteCount))

        #expect(harness.ramfb.config == nil)
    }
}
