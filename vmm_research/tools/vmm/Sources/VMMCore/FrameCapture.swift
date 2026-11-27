import CoreGraphics
import Foundation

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
}

/// A host copy of the frame on screen: BGRX, tightly packed, reused from one
/// capture to the next. It is not thread safe; one queue owns it.
public final class BGRXFrame {
    /// Width of the frame in pixels, `0` before the first capture.
    public private(set) var width = 0
    /// Height of the frame in pixels, `0` before the first capture.
    public private(set) var height = 0

    /// Holds `width × height × 4` bytes. Grown when the frame size grows.
    private var storage: UnsafeMutableRawPointer
    private var capacity: Int

    public init() {
        capacity = 4
        storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    /// The frame bytes, BGRX, `width × 4` bytes per row, top row first.
    public var pointer: UnsafeRawPointer {
        UnsafeRawPointer(storage)
    }

    /// Copies a frame from `source` and returns the changed rows, as
    /// ``FrameCapture/copyChangedRows(from:width:height:stride:into:)`` does.
    /// A frame of another size than the last one counts as every row changed.
    public func update(from source: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> ClosedRange<Int>? {
        precondition(width > 0 && height > 0 && stride >= width * 4, "invalid frame geometry")
        let sizeChanged = width != self.width || height != self.height
        let needed = width * height * 4
        if needed > capacity {
            storage.deallocate()
            storage = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
            capacity = needed
        }
        if sizeChanged {
            storage.initializeMemory(as: UInt8.self, repeating: 0, count: needed)
            self.width = width
            self.height = height
            _ = FrameCapture.copyChangedRows(from: source, width: width, height: height,
                                             stride: stride, into: storage)
            return 0...(height - 1)
        }
        return FrameCapture.copyChangedRows(from: source, width: width, height: height,
                                            stride: stride, into: storage)
    }

    /// The frame as a `CGImage`. The image holds its own copy of the bytes, so the
    /// frame may be captured again while the image is in use on another thread.
    /// The byte order is 32 bit little endian with the first byte skipped: BGRX in
    /// memory, the X byte ignored.
    public func makeImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let data = Data(bytes: storage, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}
