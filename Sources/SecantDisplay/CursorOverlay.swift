import AppKit
import Foundation
import SecantCore

/// What the window needs to draw the guest's hardware cursor over the frame: the relay
/// that announces a cursor change, the cursor as it is now, and whether the frame shown is
/// the virtio-gpu scanout (the cursor is drawn only over that).
public struct CursorOverlaySource: Sendable {
    public let relay: CaptureRequestRelay
    public let snapshot: @Sendable () -> GPUCursorSnapshot?
    public let isScanoutSource: @Sendable () -> Bool

    public init(relay: CaptureRequestRelay,
                snapshot: @escaping @Sendable () -> GPUCursorSnapshot?,
                isScanoutSource: @escaping @Sendable () -> Bool) {
        self.relay = relay
        self.snapshot = snapshot
        self.isScanoutSource = isScanoutSource
    }
}

/// Allows one main-thread cursor update to be queued at a time. The device calls `request()`
/// on every change; only the call that returns true schedules the hop. The hop calls `take()`
/// before it reads the cursor, so a change made meanwhile schedules a new hop.
final class CursorChangeCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false

    /// True when the caller must schedule the update.
    func request() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if pending { return false }
        pending = true
        return true
    }

    /// Called by the scheduled update as it starts.
    func take() {
        lock.lock()
        pending = false
        lock.unlock()
    }
}

/// Turns a cursor snapshot into the image the overlay layer shows.
enum CursorOverlayImage {
    /// Builds the image from the snapshot's BGRA bytes. The bytes are copied, so the image
    /// does not depend on the snapshot after this returns. Nil for an empty snapshot.
    ///
    /// The image is non-premultiplied BGRA in little-endian memory (`CGImageAlphaInfo.first`).
    /// Should Core Graphics refuse that, the same bytes are premultiplied and used instead.
    static func make(_ snapshot: GPUCursorSnapshot) -> CGImage? {
        let byteCount = snapshot.width * snapshot.height * 4
        guard snapshot.width > 0, snapshot.height > 0, snapshot.pixels.count == byteCount else {
            return nil
        }
        let straight = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.first.rawValue
        if let image = image(bytes: snapshot.pixels, snapshot: snapshot, bitmapInfo: straight) {
            return image
        }
        let premultipliedInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return image(bytes: premultiplied(snapshot.pixels), snapshot: snapshot, bitmapInfo: premultipliedInfo)
    }

    private static func image(bytes: [UInt8], snapshot: GPUCursorSnapshot, bitmapInfo: UInt32) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: snapshot.width, height: snapshot.height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: snapshot.width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The same BGRA bytes with each colour scaled by its alpha.
    private static func premultiplied(_ straight: [UInt8]) -> [UInt8] {
        var result = straight
        for start in stride(from: 0, to: straight.count, by: 4) {
            let alpha = Int(straight[start + 3])
            for channel in 0..<3 {
                result[start + channel] = UInt8((Int(straight[start + channel]) * alpha + 127) / 255)
            }
        }
        return result
    }
}
