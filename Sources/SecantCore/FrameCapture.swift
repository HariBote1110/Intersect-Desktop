import CoreGraphics
import Foundation
import IOSurface

/// Copies a guest framebuffer into a host buffer one row at a time, and reports
/// which rows changed. The pixels stay in the guest's BGRX byte order: nothing
/// is converted per pixel, so the capture is a `memcmp` and a `memcpy` per row.
public enum FrameCapture {
    /// Copies `height` rows of `width` BGRX pixels from `source` into `destination`
    /// and returns the inclusive range of rows whose visible bytes differ from what
    /// `destination` held before, or `nil` when no row changed.
    ///
    /// `source` rows are `stride` bytes apart, and the bytes after each row's pixels
    /// are never read into the destination or counted as a change. `destination` is
    /// tightly packed, `width × 4` bytes per row. A zeroed destination reports every
    /// row that is not already zero.
    ///
    /// The caller guarantees that `source` covers `(height - 1) × stride + width × 4`
    /// bytes and that `stride >= width × 4`.
    public static func copyChangedRows(
        from source: UnsafeRawPointer,
        width: Int,
        height: Int,
        stride: Int,
        into destination: UnsafeMutableRawPointer
    ) -> ClosedRange<Int>? {
        precondition(width > 0 && height > 0 && stride >= width * 4, "invalid frame geometry")
        let rowBytes = width * 4
        var first: Int?
        var last = 0
        for row in 0..<height {
            let sourceRow = source + row * stride
            let destinationRow = destination + row * rowBytes
            if memcmp(sourceRow, destinationRow, rowBytes) != 0 {
                memcpy(destinationRow, sourceRow, rowBytes)
                if first == nil { first = row }
                last = row
            }
        }
        guard let first else { return nil }
        return first...last
    }
    /// The two-buffer variant behind ``BGRXFrame``. `reference` is the frame on screen and
    /// `target` the spare buffer. Each source row is compared with `reference`, and the rows
    /// that differ are returned as the changed range. `target` is made to match `source`
    /// too, but only the rows that differ from `source` are copied. The result is that
    /// `target` holds the whole new frame after the call, whatever it held before.
    ///
    /// Both buffers may have a row stride larger than `width × 4`. Only the visible bytes
    /// of each row are compared and copied.
    static func refreshRows(
        from source: UnsafeRawPointer,
        width: Int,
        height: Int,
        stride: Int,
        reference: UnsafeRawPointer,
        referenceStride: Int,
        target: UnsafeMutableRawPointer,
        targetStride: Int
    ) -> ClosedRange<Int>? {
        precondition(width > 0 && height > 0 && stride >= width * 4, "invalid frame geometry")
        let rowBytes = width * 4
        var first: Int?
        var last = 0
        for row in 0..<height {
            let sourceRow = source + row * stride
            if memcmp(reference + row * referenceStride, sourceRow, rowBytes) != 0 {
                if first == nil { first = row }
                last = row
            }
            let targetRow = target + row * targetStride
            if memcmp(targetRow, sourceRow, rowBytes) != 0 {
                memcpy(targetRow, sourceRow, rowBytes)
            }
        }
        guard let first else { return nil }
        return first...last
    }

    /// Copies every visible row of `source` into `destination`, `destinationStride` bytes apart.
    static func copyAllRows(
        from source: UnsafeRawPointer,
        width: Int,
        height: Int,
        stride: Int,
        into destination: UnsafeMutableRawPointer,
        destinationStride: Int
    ) {
        let rowBytes = width * 4
        for row in 0..<height {
            memcpy(destination + row * destinationStride, source + row * stride, rowBytes)
        }
    }
}

/// The frame on screen, BGRX, kept in two IOSurfaces: the front one is what the display
/// layer shows, the back one is the spare. Each capture brings the back surface up to date
/// by copying only the rows that differ from it. The front surface is never written, so a
/// capture that changes nothing neither touches it nor swaps, and the layer keeps its surface.
/// A changed frame swaps the two. It is not thread safe; one queue owns it.
public final class BGRXFrame {
    /// Width of the frame in pixels, `0` before the first capture.
    public private(set) var width = 0
    /// Height of the frame in pixels, `0` before the first capture.
    public private(set) var height = 0

    /// The surface holding the latest frame, BGRA, `width` × `height`. Nil before the first capture.
    /// The display layer takes it as its contents. It is never written: the captures write the
    /// spare surface and swap it in when the frame changed.
    public var surface: IOSurfaceRef? {
        frontSurface
    }

    /// The front surface's bytes, `IOSurfaceGetBytesPerRow` apart, top row first. Not locked:
    /// for tests and debugging. Before the first capture it points at zeroed memory.
    public var pointer: UnsafeRawPointer {
        guard let frontSurface else { return UnsafeRawPointer(emptyStorage) }
        return UnsafeRawPointer(IOSurfaceGetBaseAddress(frontSurface))
    }

    /// Zeroed memory that `pointer` returns before the first capture.
    private let emptyStorage: UnsafeMutableRawPointer

    private var frontSurface: IOSurfaceRef?
    private var backSurface: IOSurfaceRef?

    public init() {
        emptyStorage = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 16)
        emptyStorage.initializeMemory(as: UInt8.self, repeating: 0, count: 16)
    }

    deinit {
        emptyStorage.deallocate()
    }

    /// Copies a frame from `source` and returns the changed rows: the rows that differ from
    /// the frame on screen, as ``FrameCapture/copyChangedRows(from:width:height:stride:into:)``
    /// reports them. A frame of another size than the last one counts as every row changed.
    /// A changed frame becomes the new `surface`; an unchanged one leaves it as it is.
    public func update(from source: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> ClosedRange<Int>? {
        precondition(width > 0 && height > 0 && stride >= width * 4, "invalid frame geometry")
        guard let frontSurface, let backSurface,
              width == self.width, height == self.height else {
            return replaceSurfaces(from: source, width: width, height: height, stride: stride)
        }
        IOSurfaceLock(frontSurface, .readOnly, nil)
        IOSurfaceLock(backSurface, [], nil)
        let changed = FrameCapture.refreshRows(
            from: source, width: width, height: height, stride: stride,
            reference: IOSurfaceGetBaseAddress(frontSurface),
            referenceStride: IOSurfaceGetBytesPerRow(frontSurface),
            target: IOSurfaceGetBaseAddress(backSurface),
            targetStride: IOSurfaceGetBytesPerRow(backSurface))
        IOSurfaceUnlock(backSurface, [], nil)
        IOSurfaceUnlock(frontSurface, .readOnly, nil)
        guard changed != nil else { return nil }
        self.frontSurface = backSurface
        self.backSurface = frontSurface
        return changed
    }

    /// Allocates two surfaces of the new size and fills both from `source`.
    /// Every row counts as changed.
    private func replaceSurfaces(from source: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> ClosedRange<Int> {
        let front = Self.makeSurface(width: width, height: height)
        let back = Self.makeSurface(width: width, height: height)
        for surface in [front, back] {
            IOSurfaceLock(surface, [], nil)
            FrameCapture.copyAllRows(from: source, width: width, height: height, stride: stride,
                                     into: IOSurfaceGetBaseAddress(surface),
                                     destinationStride: IOSurfaceGetBytesPerRow(surface))
            IOSurfaceUnlock(surface, [], nil)
        }
        self.width = width
        self.height = height
        frontSurface = front
        backSurface = back
        return 0...(height - 1)
    }

    /// A BGRA surface with `width × 4` bytes per row, so that the rows are packed.
    private static func makeSurface(width: Int, height: Int) -> IOSurfaceRef {
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfacePixelFormat: UInt32(0x4247_5241), // 'BGRA'
        ]
        guard let surface = IOSurfaceCreate(properties as CFDictionary) else {
            preconditionFailure("IOSurface allocation failed for \(width)x\(height)")
        }
        return surface
    }

    /// The front surface as a `CGImage`. The image holds its own copy of the visible bytes,
    /// so the frame may be captured again while the image is in use on another thread.
    /// The byte order is 32 bit little endian with the first byte skipped: BGRX in
    /// memory, the X byte ignored. Screenshots and tests use this; the display does not.
    public func makeImage() -> CGImage? {
        guard width > 0, height > 0, let frontSurface else { return nil }
        let rowBytes = width * 4
        var bytes = Data(count: rowBytes * height)
        IOSurfaceLock(frontSurface, .readOnly, nil)
        bytes.withUnsafeMutableBytes { destination in
            FrameCapture.copyAllRows(from: IOSurfaceGetBaseAddress(frontSurface), width: width, height: height,
                                     stride: IOSurfaceGetBytesPerRow(frontSurface),
                                     into: destination.baseAddress!, destinationStride: rowBytes)
        }
        IOSurfaceUnlock(frontSurface, .readOnly, nil)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}
