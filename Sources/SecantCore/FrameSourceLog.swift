import Foundation

/// Where the frame shown in the window or the screenshot comes from.
public enum FrameSource: String, Sendable {
    case virtioScanout = "virtio-gpu scanout"
    case bootFramebuffer = "boot framebuffer"
    case ramFB = "ramfb"
    case none = "none"
}

/// Reports a change of frame source once, so the console shows when the picture
/// switches between the virtio-gpu scanout, the boot framebuffer, ramfb and nothing.
public final class FrameSourceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var last: FrameSource?

    public init() {}

    /// Returns a console line when `source` differs from the one last recorded,
    /// and `nil` otherwise. The first record always returns a line.
    public func record(_ source: FrameSource) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard source != last else { return nil }
        last = source
        return "[v2] frame source: \(source.rawValue)"
    }
}
