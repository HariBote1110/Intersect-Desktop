import CoreGraphics
import Foundation
import Testing
import SecantCore

/// Host-side memory that stands in for one guest framebuffer: `height` rows,
/// `stride` bytes apart, of `width` BGRX pixels. The padding after each row is
/// filled with 0xEE, so a test can see when it leaks into a capture.
private final class FrameSource {
    let width: Int
    let height: Int
    let stride: Int
    let pointer: UnsafeMutableRawPointer
    private let count: Int

    init(width: Int, height: Int, stride: Int) {
        self.width = width
        self.height = height
        self.stride = stride
        count = stride * height
        pointer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        pointer.initializeMemory(as: UInt8.self, repeating: 0xEE, count: count)
        for row in 0..<height {
            for column in 0..<width {
                for channel in 0..<4 {
                    setByte(row: row, column: column, channel: channel, to: FrameSource.pattern(column, row, channel))
                }
            }
        }
    }

    deinit {
        pointer.deallocate()
    }

    /// A non-trivial pattern, so that every byte differs between pixels.
    static func pattern(_ column: Int, _ row: Int, _ channel: Int) -> UInt8 {
        UInt8((column &* 7 &+ row &* 13 &+ channel &* 31 &+ 1) & 0xFF)
    }

    func setByte(row: Int, column: Int, channel: Int, to value: UInt8) {
        pointer.storeBytes(of: value, toByteOffset: row * stride + column * 4 + channel, as: UInt8.self)
    }

    func setPadding(row: Int, to value: UInt8) {
        for offset in (width * 4)..<stride {
            pointer.storeBytes(of: value, toByteOffset: row * stride + offset, as: UInt8.self)
        }
    }

    /// The visible pixels of the frame, tightly packed, `width × height × 4` bytes.
    var visibleBytes: [UInt8] {
        var bytes: [UInt8] = []
        for row in 0..<height {
            for offset in 0..<(width * 4) {
                bytes.append(pointer.load(fromByteOffset: row * stride + offset, as: UInt8.self))
            }
        }
        return bytes
    }
}

/// A destination of the same tight size, zeroed.
private func zeroedDestination(width: Int, height: Int) -> UnsafeMutableRawPointer {
    let pointer = UnsafeMutableRawPointer.allocate(byteCount: width * height * 4, alignment: 16)
    pointer.initializeMemory(as: UInt8.self, repeating: 0, count: width * height * 4)
    return pointer
}

private func bytes(of destination: UnsafeRawPointer, count: Int) -> [UInt8] {
    (0..<count).map { destination.load(fromByteOffset: $0, as: UInt8.self) }
}

@Suite("FrameCapture")
struct FrameCaptureTests {
    private let width = 6
    private let height = 8
    private var stride: Int { width * 4 + 12 }

    // MARK: - copyChangedRows

    @Test("an unchanged frame reports nil")
    func unchangedReportsNil() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }

        _ = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                         stride: stride, into: destination)
        let second = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                                  stride: stride, into: destination)

        #expect(second == nil)
    }

    @Test("the first capture into a zeroed buffer reports every row")
    func firstCaptureReportsEveryRow() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }

        let changed = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                                   stride: stride, into: destination)

        #expect(changed == 0...(height - 1))
    }

    @Test("a single changed row reports exactly that row")
    func singleChangedRow() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }
        _ = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                         stride: stride, into: destination)

        source.setByte(row: 3, column: 2, channel: 1, to: 0x7F)
        let changed = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                                   stride: stride, into: destination)

        #expect(changed == 3...3)
    }

    @Test("changed rows report the range from the first to the last changed row")
    func changedRowsSpanFirstToLast() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }
        _ = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                         stride: stride, into: destination)

        source.setByte(row: 2, column: 0, channel: 0, to: 0x01)
        source.setByte(row: 5, column: 5, channel: 3, to: 0x02)
        let changed = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                                   stride: stride, into: destination)

        #expect(changed == 2...5)
    }

    @Test("padding bytes after each row never count as a change or reach the destination")
    func paddingIsIgnored() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }
        _ = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                         stride: stride, into: destination)

        source.setPadding(row: 1, to: 0x55)
        let changed = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                                   stride: stride, into: destination)

        #expect(changed == nil)
    }

    @Test("after a capture the destination holds the visible pixels, tightly packed")
    func destinationEqualsVisibleSource() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let destination = zeroedDestination(width: width, height: height)
        defer { destination.deallocate() }

        _ = FrameCapture.copyChangedRows(from: source.pointer, width: width, height: height,
                                         stride: stride, into: destination)

        #expect(bytes(of: destination, count: width * height * 4) == source.visibleBytes)
    }

    // MARK: - BGRXFrame

    @Test("BGRXFrame reports nil for an unchanged frame and the changed rows otherwise")
    func frameReportsChanges() {
        let source = FrameSource(width: width, height: height, stride: stride)
        let frame = BGRXFrame()

        #expect(frame.update(from: source.pointer, width: width, height: height, stride: stride) == 0...(height - 1))
        #expect(frame.update(from: source.pointer, width: width, height: height, stride: stride) == nil)

        source.setByte(row: 4, column: 1, channel: 2, to: 0x33)
        #expect(frame.update(from: source.pointer, width: width, height: height, stride: stride) == 4...4)
        #expect(frame.width == width)
        #expect(frame.height == height)
    }

    @Test("BGRXFrame treats a size change as a change of every row")
    func frameSizeChangeIsFullChange() {
        let small = FrameSource(width: 4, height: 2, stride: 16)
        let large = FrameSource(width: 4, height: 3, stride: 16)
        let frame = BGRXFrame()
        _ = frame.update(from: small.pointer, width: 4, height: 2, stride: 16)

        let changed = frame.update(from: large.pointer, width: 4, height: 3, stride: 16)

        #expect(changed == 0...2)
        #expect(frame.height == 3)
    }

    // MARK: - CGImage

    @Test("a BGRX pixel is shown as the expected RGB, the X byte ignored")
    func bgrxPixelRendersAsRGB() throws {
        // Memory order B, G, R, X: blue 0x10, green 0x20, red 0x30, X 0x80.
        let source = FrameSource(width: 1, height: 1, stride: 4)
        source.setByte(row: 0, column: 0, channel: 0, to: 0x10)
        source.setByte(row: 0, column: 0, channel: 1, to: 0x20)
        source.setByte(row: 0, column: 0, channel: 2, to: 0x30)
        source.setByte(row: 0, column: 0, channel: 3, to: 0x80)
        let frame = BGRXFrame()
        _ = frame.update(from: source.pointer, width: 1, height: 1, stride: 4)

        let image = try #require(frame.makeImage())
        var rendered = [UInt8](repeating: 0, count: 4)
        let context = try #require(rendered.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                      bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        })
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        #expect(rendered == [0x30, 0x20, 0x10, 0xFF])
    }

    // MARK: - RamFB

    @Test("RamFB captures the guest frame as BGRX and reports only changed rows")
    func ramfbCapture() throws {
        let base: UInt64 = 0x4000_0000
        let size = 0x1000
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { pointer.deallocate() }
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let memory = GuestMemory(base: base, pointer: pointer, size: size)
        let frameBase = base + 0x100
        // 2 pixels wide, 2 rows, stride 16.
        for (index, byte) in (0..<32).enumerated() {
            pointer.storeBytes(of: UInt8(index + 1), toByteOffset: 0x100 + index, as: UInt8.self)
        }
        let ramfb = RamFB(memory: memory)
        var record: [UInt8] = []
        for value in [frameBase] {
            record.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
        }
        for value in [UInt32(0x3432_5258), 0, 2, 2, 16] {
            record.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
        }
        ramfb.configure(record)

        let frame = BGRXFrame()
        #expect(ramfb.captureFrame(into: frame) == 0...1)
        #expect(frame.width == 2)
        #expect(frame.height == 2)
        #expect(bytes(of: frame.pointer, count: 16) == [1, 2, 3, 4, 5, 6, 7, 8, 17, 18, 19, 20, 21, 22, 23, 24])
        #expect(ramfb.captureFrame(into: frame) == nil)

        pointer.storeBytes(of: 0x99, toByteOffset: 0x100 + 16 + 3, as: UInt8.self)
        #expect(ramfb.captureFrame(into: frame) == 1...1)
    }
}
