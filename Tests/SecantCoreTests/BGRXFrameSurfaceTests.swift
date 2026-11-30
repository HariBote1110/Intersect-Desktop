import CoreGraphics
import Foundation
import IOSurface
import Testing
import SecantCore

/// A guest framebuffer in host memory: `height` rows, `stride` bytes apart, of `width` BGRX pixels.
private final class GuestRows {
    let width: Int
    let height: Int
    let stride: Int
    let pointer: UnsafeMutableRawPointer

    init(width: Int, height: Int, stride: Int, seed: UInt8 = 0) {
        self.width = width
        self.height = height
        self.stride = stride
        pointer = UnsafeMutableRawPointer.allocate(byteCount: stride * height, alignment: 16)
        pointer.initializeMemory(as: UInt8.self, repeating: 0xEE, count: stride * height)
        for row in 0..<height {
            for offset in 0..<(width * 4) {
                let value = UInt8((offset &* 7 &+ row &* 13 &+ Int(seed) &* 29 &+ 1) & 0xFF)
                pointer.storeBytes(of: value, toByteOffset: row * stride + offset, as: UInt8.self)
            }
        }
    }

    deinit {
        pointer.deallocate()
    }

    /// Changes one byte of one row, so that row (and only that row) differs from before.
    func setByte(row: Int, offset: Int, to value: UInt8) {
        pointer.storeBytes(of: value, toByteOffset: row * stride + offset, as: UInt8.self)
    }

    /// The visible pixels, tightly packed, `width × height × 4` bytes.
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

/// The visible pixels of a BGRA surface, read row by row with the surface's own stride.
private func surfaceBytes(_ surface: IOSurfaceRef, width: Int, height: Int) -> [UInt8] {
    IOSurfaceLock(surface, .readOnly, nil)
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let base = IOSurfaceGetBaseAddress(surface)
    let stride = IOSurfaceGetBytesPerRow(surface)
    var bytes: [UInt8] = []
    for row in 0..<height {
        for offset in 0..<(width * 4) {
            bytes.append(base.load(fromByteOffset: row * stride + offset, as: UInt8.self))
        }
    }
    return bytes
}

@Suite("BGRXFrame surfaces")
struct BGRXFrameSurfaceTests {
    /// The FourCC 'BGRA', the pixel format the display layer takes as contents.
    private let bgraPixelFormat: UInt32 = 0x4247_5241

    @Test("the surface has the frame's size, 4 bytes per pixel, BGRA, with a row stride that fits a row")
    func surfaceGeometry() throws {
        let source = GuestRows(width: 6, height: 8, stride: 36)
        let frame = BGRXFrame()

        _ = frame.update(from: source.pointer, width: 6, height: 8, stride: 36)

        let surface = try #require(frame.surface)
        #expect(IOSurfaceGetWidth(surface) == 6)
        #expect(IOSurfaceGetHeight(surface) == 8)
        #expect(IOSurfaceGetBytesPerElement(surface) == 4)
        #expect(IOSurfaceGetPixelFormat(surface) == bgraPixelFormat)
        #expect(IOSurfaceGetBytesPerRow(surface) >= 6 * 4)
    }

    @Test("the surface holds the latest pixels after each capture")
    func surfaceHoldsLatestPixels() throws {
        let source = GuestRows(width: 6, height: 8, stride: 36)
        let frame = BGRXFrame()
        _ = frame.update(from: source.pointer, width: 6, height: 8, stride: 36)
        #expect(try surfaceBytes(#require(frame.surface), width: 6, height: 8) == source.visibleBytes)

        source.setByte(row: 3, offset: 5, to: 0x7F)
        #expect(frame.update(from: source.pointer, width: 6, height: 8, stride: 36) == 3...3)

        #expect(try surfaceBytes(#require(frame.surface), width: 6, height: 8) == source.visibleBytes)
    }

    @Test("a changed frame is shown from a surface other than the one before")
    func changedFrameSwapsSurfaces() throws {
        let source = GuestRows(width: 6, height: 8, stride: 36)
        let frame = BGRXFrame()
        _ = frame.update(from: source.pointer, width: 6, height: 8, stride: 36)
        let first = try #require(frame.surface)

        source.setByte(row: 0, offset: 0, to: 0x01)
        _ = frame.update(from: source.pointer, width: 6, height: 8, stride: 36)

        let second = try #require(frame.surface)
        #expect(second !== first)
        #expect(try surfaceBytes(second, width: 6, height: 8) == source.visibleBytes)
    }

    @Test("a frame that returns to an earlier picture is shown correctly, not from a stale buffer")
    func returnToEarlierPictureIsNotStale() throws {
        let a = GuestRows(width: 6, height: 8, stride: 36, seed: 1)
        let b = GuestRows(width: 6, height: 8, stride: 36, seed: 2)
        let frame = BGRXFrame()
        _ = frame.update(from: a.pointer, width: 6, height: 8, stride: 36)
        _ = frame.update(from: b.pointer, width: 6, height: 8, stride: 36)

        let changed = frame.update(from: a.pointer, width: 6, height: 8, stride: 36)

        #expect(changed == 0...7)
        #expect(try surfaceBytes(#require(frame.surface), width: 6, height: 8) == a.visibleBytes)
        #expect(frame.update(from: a.pointer, width: 6, height: 8, stride: 36) == nil)
        #expect(try surfaceBytes(#require(frame.surface), width: 6, height: 8) == a.visibleBytes)
    }

    @Test("a size change recreates the surfaces at the new size")
    func sizeChangeRecreatesSurfaces() throws {
        let small = GuestRows(width: 4, height: 2, stride: 16)
        let large = GuestRows(width: 4, height: 3, stride: 16, seed: 3)
        let frame = BGRXFrame()
        _ = frame.update(from: small.pointer, width: 4, height: 2, stride: 16)
        let before = try #require(frame.surface)

        let changed = frame.update(from: large.pointer, width: 4, height: 3, stride: 16)

        #expect(changed == 0...2)
        let after = try #require(frame.surface)
        #expect(after !== before)
        #expect(IOSurfaceGetHeight(after) == 3)
        #expect(IOSurfaceGetWidth(after) == 4)
        #expect(try surfaceBytes(after, width: 4, height: 3) == large.visibleBytes)
    }

    @Test("the image made from the frame holds the same pixels as the surface")
    func imageMatchesSurface() throws {
        let source = GuestRows(width: 6, height: 8, stride: 36)
        let frame = BGRXFrame()
        _ = frame.update(from: source.pointer, width: 6, height: 8, stride: 36)

        let image = try #require(frame.makeImage())
        let data = try #require(image.dataProvider?.data as Data?)

        let surfaceContent = try surfaceBytes(#require(frame.surface), width: 6, height: 8)
        #expect(Array(data) == surfaceContent)
        #expect(Array(data) == source.visibleBytes)
    }

    @Test("no surface exists before the first capture")
    func noSurfaceBeforeCapture() {
        #expect(BGRXFrame().surface == nil)
    }
}
