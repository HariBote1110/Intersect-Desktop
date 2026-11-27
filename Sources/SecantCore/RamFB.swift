import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The screen configuration edk2's QemuRamfbDxe writes to the fw_cfg item
/// `etc/ramfb`: 28 bytes, every field big endian (QEMU `docs/specs/fw_cfg.rst`
/// and the ramfb device's `etc/ramfb` record).
///
/// Only the `XR24` FourCC (XRGB8888) is accepted, which is the only format edk2
/// asks for. Each pixel occupies four bytes in the order B, G, R, X, and the
/// fourth byte is not used.
public struct RamFBConfig: Equatable, Sendable {
    /// Guest physical address of the first pixel of the frame buffer.
    public var address: UInt64
    /// Pixel format, `XR24` (XRGB8888).
    public var fourCC: UInt32
    /// Format specific flags. edk2 writes zero; the model keeps them as they are.
    public var flags: UInt32
    /// Width of the frame in pixels.
    public var width: UInt32
    /// Height of the frame in pixels.
    public var height: UInt32
    /// Distance in bytes between the start of one row and the next.
    public var stride: UInt32

    /// The four byte code `XR24`, read as a big endian word: `'X' << 24 | 'R' << 16 | '2' << 8 | '4'`.
    public static let xrgb8888: UInt32 = 0x3432_5258

    /// Size of the record in bytes.
    public static let byteCount = 28

    /// Interprets the 28 byte big endian record.
    ///
    /// Returns `nil` when the record is not exactly 28 bytes long or names a
    /// FourCC other than `XR24`.
    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount else { return nil }
        guard let fourCC = Self.read32(bytes, at: 8) else { return nil }
        guard fourCC == Self.xrgb8888 else { return nil }
        guard
            let address = Self.read64(bytes, at: 0),
            let flags = Self.read32(bytes, at: 12),
            let width = Self.read32(bytes, at: 16),
            let height = Self.read32(bytes, at: 20),
            let stride = Self.read32(bytes, at: 24)
        else { return nil }

        self.address = address
        self.fourCC = fourCC
        self.flags = flags
        self.width = width
        self.height = height
        self.stride = stride
    }

    private static func read32(_ bytes: [UInt8], at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        var value: UInt32 = 0
        for index in offset..<(offset + 4) {
            value = value << 8 | UInt32(bytes[index])
        }
        return value
    }

    private static func read64(_ bytes: [UInt8], at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= bytes.count else { return nil }
        var value: UInt64 = 0
        for index in offset..<(offset + 8) {
            value = value << 8 | UInt64(bytes[index])
        }
        return value
    }
}

/// Failure while turning a frame into an image.
enum RamFBError: Error, CustomStringConvertible {
    case notConfigured
    case outsideGuestRAM
    case unusableImage
    case cannotWrite(URL)

    var description: String {
        switch self {
        case .notConfigured: "ramfb: no frame has been configured"
        case .outsideGuestRAM: "ramfb: the frame buffer lies outside guest RAM"
        case .unusableImage: "ramfb: the frame cannot be turned into an image"
        case .cannotWrite(let url): "ramfb: cannot write \(url.path)"
        }
    }
}

/// Model of the QEMU ramfb display adapter.
///
/// The firmware writes the 28 byte record described by ``RamFBConfig`` to the
/// writable fw_cfg item `etc/ramfb`; this model decodes it and afterwards reads
/// the frame buffer straight out of guest RAM. The guest owns the pixels, so a
/// snapshot always reflects the current contents of RAM.
///
/// The class is marked `@unchecked Sendable` because the lock guards every piece
/// of state; the caller may take a snapshot from another thread than the vCPU
/// while the guest keeps drawing.
public final class RamFB: @unchecked Sendable {
    /// Guest RAM that holds the frame buffer.
    private let memory: GuestMemory

    /// Guards `storedConfig` and `onWarning`.
    private let lock = NSLock()

    private var storedConfig: RamFBConfig?

    /// Receives a warning for a record that is ignored.
    public var onWarning: ((String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return warningHandler
        }
        set {
            lock.lock()
            warningHandler = newValue
            lock.unlock()
        }
    }

    private var warningHandler: ((String) -> Void)?

    /// Wraps guest RAM. The memory must outlive the model.
    public init(memory: GuestMemory) {
        self.memory = memory
    }

    /// The configuration last accepted, or `nil` while the guest has not set one.
    public var config: RamFBConfig? {
        lock.lock()
        defer { lock.unlock() }
        return storedConfig
    }

    /// Decodes a record written to `etc/ramfb`, called from the fw_cfg `onWrite`.
    ///
    /// A record that cannot be decoded, or that names a FourCC other than
    /// `XR24`, is ignored with a warning: the previous configuration, if any,
    /// stays in force.
    public func configure(_ bytes: [UInt8]) {
        guard let config = RamFBConfig(bytes: bytes) else {
            warn("ramfb: ignoring a configuration record of \(bytes.count) bytes")
            return
        }
        lock.lock()
        storedConfig = config
        lock.unlock()
    }

    /// Releases the frame buffer: the next boot has to configure one again.
    ///
    /// The pixels in guest RAM are not touched, only the stored record. The
    /// matching fw_cfg item `etc/ramfb` is cleared separately by the caller
    /// through `FwCfg.clearFile(_:)`.
    public func reset() {
        lock.lock()
        storedConfig = nil
        lock.unlock()
    }

    /// The current frame as RGBA8, `width × height × 4` bytes, top row first.
    ///
    /// Returns `nil` while no configuration is set, when the record describes an
    /// unusable frame (a zero size or a stride narrower than a row), or when any
    /// pixel of the frame buffer lies outside guest RAM.
    public func snapshotRGBA() -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let config = config else { return nil }
        guard config.width > 0, config.height > 0 else { return nil }

        // A frame wider than its stride cannot be read row by row.
        let rowBytes = UInt64(config.width) * 4
        guard rowBytes <= UInt64(config.stride) else { return nil }

        let width = Int(config.width)
        let height = Int(config.height)
        guard width <= Int.max / 4, height <= Int.max / (width * 4) else { return nil }

        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * height * 4)

        for row in 0..<height {
            let (offset, overflowed) = UInt64(row).multipliedReportingOverflow(by: UInt64(config.stride))
            guard !overflowed else { return nil }
            let (gpa, wrapped) = config.address.addingReportingOverflow(offset)
            guard !wrapped else { return nil }

            // The bounds check covers the pixels of this row, padding excluded.
            guard let source = memory.pointer(at: gpa, length: Int(rowBytes)) else { return nil }

            for column in 0..<width {
                let pixel = source + column * 4
                let blue = pixel.loadUnaligned(fromByteOffset: 0, as: UInt8.self)
                let green = pixel.loadUnaligned(fromByteOffset: 1, as: UInt8.self)
                let red = pixel.loadUnaligned(fromByteOffset: 2, as: UInt8.self)
                pixels.append(red)
                pixels.append(green)
                pixels.append(blue)
                pixels.append(255)
            }
        }

        return (width: width, height: height, pixels: pixels)
    }

    /// Copies the current frame into `frame` as BGRX, row by row, and returns the
    /// rows that changed since `frame` was last filled (see
    /// ``FrameCapture/copyChangedRows(from:width:height:stride:into:)``).
    ///
    /// Returns `nil` when no usable frame is configured, when the frame lies
    /// outside guest RAM, or when no row changed. The pixels are not converted.
    public func captureFrame(into frame: BGRXFrame) -> ClosedRange<Int>? {
        guard let config = config else { return nil }
        guard config.width > 0, config.height > 0 else { return nil }

        let width = Int(config.width)
        let height = Int(config.height)
        let stride = Int(config.stride)
        let rowBytes = width * 4
        guard rowBytes <= stride else { return nil }

        // The visible bytes run from the first pixel to the end of the last row's pixels.
        let (span, overflowed) = UInt64(height - 1).multipliedReportingOverflow(by: UInt64(stride))
        guard !overflowed, span + UInt64(rowBytes) <= UInt64(Int.max) else { return nil }
        guard let source = memory.pointer(at: config.address, length: Int(span) + rowBytes) else { return nil }

        return frame.update(from: UnsafeRawPointer(source), width: width, height: height, stride: stride)
    }

    /// Writes the current frame as a PNG file.
    ///
    /// Throws when there is no readable frame or when ImageIO cannot create the
    /// file (a missing directory, no permission, an unknown type).
    public func writePNG(to url: URL) throws {
        guard let frame = snapshotRGBA() else {
            throw config == nil ? RamFBError.notConfigured : RamFBError.outsideGuestRAM
        }
        do {
            try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: url)
        } catch PNGFileError.unusableImage {
            throw RamFBError.unusableImage
        } catch PNGFileError.cannotWrite(let target) {
            throw RamFBError.cannotWrite(target)
        }
    }

    /// Reports a warning, if the caller registered a handler.
    ///
    /// The handler runs after the lock has been released, so it may re-enter the
    /// model.
    private func warn(_ message: String) {
        lock.lock()
        let handler = warningHandler
        lock.unlock()
        handler?(message)
    }
}

/// The initial frame size asked for with `--display-size WxH`.
///
/// The VMM publishes it to fw_cfg as `opt/org.secant/ramfb-resolution`, an ASCII
/// `WxH` string with no terminator. The patched QemuRamfbDxe reads it at start
/// and uses that mode, when the mode is one it offers.
public enum RamFBDisplaySize {
    /// The fw_cfg item name that carries the size.
    public static let fwCfgName = "opt/org.secant/ramfb-resolution"

    /// Parses `WxH`. Width is 320...7680 and a multiple of 8, height is 240...4320.
    /// These are the bounds the firmware (QemuRamfbDxe) accepts too; any other size
    /// is refused here, so the firmware never sees it.
    ///
    /// Returns `nil` for anything else, including signs, spaces and upper case `X`.
    public static func parse(_ text: String) -> (width: UInt32, height: UInt32)? {
        let parts = text.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let width = UInt32(parts[0]), let height = UInt32(parts[1]),
              (320...7_680).contains(width), width % 8 == 0,
              (240...4_320).contains(height) else {
            return nil
        }
        return (width: width, height: height)
    }

    /// The fw_cfg contents for a size: `WxH` in ASCII.
    public static func fwCfgContents(of size: (width: UInt32, height: UInt32)) -> [UInt8] {
        Array("\(size.width)x\(size.height)".utf8)
    }
}
