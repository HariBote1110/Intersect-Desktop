import Foundation

/// The texture the display shows, published for any thread to read.
///
/// The GPU thread fills it (the backend hands out the renderer's Metal texture) and the
/// display thread reads it. The snapshot is cheap: a lock and a copy of four values.
///
/// The serial counts the changes of the shown frame: every flush of the shown resource adds
/// one, so the display knows when the texture holds new content.
public final class GPUScanoutTextureSlot: @unchecked Sendable {
    /// What the slot holds at one moment.
    public struct Snapshot {
        /// The renderer's `id<MTLTexture>`, or nil when nothing is shown.
        public let texture: AnyObject?
        /// The width of the texture, in pixels.
        public let width: Int
        /// The height of the texture, in pixels.
        public let height: Int
        /// How many times the shown frame changed.
        public let serial: UInt64

        init(texture: AnyObject?, width: Int, height: Int, serial: UInt64) {
            self.texture = texture
            self.width = width
            self.height = height
            self.serial = serial
        }
    }

    private let lock = NSLock()
    private var textureValue: AnyObject?
    private var widthValue = 0
    private var heightValue = 0
    private var serialValue: UInt64 = 0

    public init() {}

    /// The current contents, cheaply.
    public func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(texture: textureValue, width: widthValue, height: heightValue, serial: serialValue)
    }

    /// Publishes the texture of the shown resource, or nil when nothing is shown.
    /// The serial is not changed: it counts the frames of the shown resource, and a new
    /// texture starts with the frames counted so far.
    func publish(texture: AnyObject?, width: Int, height: Int) {
        lock.lock()
        textureValue = texture
        widthValue = texture == nil ? 0 : width
        heightValue = texture == nil ? 0 : height
        lock.unlock()
    }

    /// Counts one more frame of the shown resource.
    func bumpSerial() {
        lock.lock()
        serialValue &+= 1
        lock.unlock()
    }}
