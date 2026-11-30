import Foundation

/// The `SECANT_GPU3D_TRACE` log of the virtio-gpu device: one line per control command it
/// serves (type, context, resource and the key arguments, and the reply), one line per fence
/// created or retired, one line per failed readback, and one line per change of a blob scanout's
/// source or of its refused frame copies.
///
/// Off unless the variable is set to something other than empty or `0`. `SUBMIT_3D`, the 3D
/// transfers, the fences and the readback failures are sampled: the first 200 of each kind,
/// then every 1000th, so the log stays small.
///
/// Used by one thread at a time: the GPU thread with a backend, else the vCPU that serves the
/// control queue.
public final class GPUCommandTrace: @unchecked Sendable {
    public static let environmentName = "SECANT_GPU3D_TRACE"

    /// Sample keys for the events that are not commands (outside the command type range).
    private enum Event {
        static let fenceCreated: UInt32 = 0xF000_0001
        static let fenceRetired: UInt32 = 0xF000_0002
        static let readFailed: UInt32 = 0xF000_0003
    }

    private typealias C = VirtioGPU.Command

    private let sink: (String) -> Void
    /// Events seen, by command type or `Event` key.
    private var counts: [UInt32: Int] = [:]

    /// `sink` receives each line, without a trailing newline.
    public init(sink: @escaping (String) -> Void) {
        self.sink = sink
    }

    /// The trace for `environment`, or nil when `SECANT_GPU3D_TRACE` is unset, empty or `0`.
    public static func make(environment: [String: String], sink: @escaping (String) -> Void) -> GPUCommandTrace? {
        guard let value = environment[environmentName]?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty, value != "0" else {
            return nil
        }
        return GPUCommandTrace(sink: sink)
    }

    /// Whether the nth event of a kind is written: the first 200, then every 1000th.
    static func isWritten(occurrence n: Int) -> Bool {
        n <= 200 || n % 1000 == 0
    }

    /// Counts an event and says whether to write it. Sampled kinds are the 3D transfers,
    /// `SUBMIT_3D` and the events; the other commands are always written.
    private func admit(_ key: UInt32) -> Bool {
        let n = counts[key, default: 0] + 1
        counts[key] = n
        let sampled = key == C.submit3D || key == C.transferToHost3D || key == C.transferFromHost3D
            || key == Event.fenceCreated || key == Event.fenceRetired || key == Event.readFailed
        return !sampled || Self.isWritten(occurrence: n)
    }

    /// Logs one control command the device served, with the reply it got.
    func command(_ request: [UInt8], header: VirtioGPU.ControlHeader, reply: UInt32) {
        guard admit(header.type) else { return }
        let name = VirtioGPU.commandName(header.type)
        var line = "gpu3d: \(name) ctx=\(header.context)"
        if header.flags & VirtioGPU.flagFence != 0 {
            line += " fence=\(header.fence) ring=\(header.ringIndex)"
        }
        line += " \(Self.arguments(header.type, request))"
        line += " -> \(Self.replyName(reply))"
        sink(line)
    }

    /// Logs a fence the device created (`created` true) or completed. `context` nil is a global fence.
    func fence(created: Bool, context: UInt32?, ringIndex: UInt8, fenceID: UInt64, status: Int32 = 0) {
        let key = created ? Event.fenceCreated : Event.fenceRetired
        guard admit(key) else { return }
        let timeline = context.map { "ctx=\($0) ring=\(ringIndex)" } ?? "global"
        let verb = created ? "created rc=\(status)" : "retired"
        sink("gpu3d: FENCE \(verb) \(timeline) id=\(fenceID)")
    }

    /// Logs a `readPixels` that the backend refused, with its arguments.
    func readFailed(resourceID: UInt32, width: UInt32, height: UInt32, stride: Int) {
        guard admit(Event.readFailed) else { return }
        sink("gpu3d: READ_PIXELS failed res=\(resourceID) \(width)x\(height) stride=\(stride)")
    }

    /// Logs a blob scanout's source and layout, or why its frame copy was refused. The device
    /// calls it only when the detail changes, so it is not sampled.
    func blobScanout(_ detail: String) {
        sink("gpu3d: BLOB_SCANOUT \(detail)")
    }

    // MARK: - Scanout frames

    /// The last frame hash and the flushes since it changed, per blob scanout resource.
    private var frames: [UInt32: (hash: UInt64, unchanged: Int)] = [:]

    /// FNV-1a (64 bit) over every 64th row of a frame of `height` rows of `rowBytes` bytes. The
    /// sample keeps the cost of a flush small; a change in one row is seen only when that row is sampled.
    public static func frameHash(_ pixels: [UInt8], rowBytes: Int, height: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        guard rowBytes > 0 else { return hash }
        for row in stride(from: 0, to: height, by: 64) {
            let start = row * rowBytes
            guard start + rowBytes <= pixels.count else { break }
            for index in start..<(start + rowBytes) {
                hash ^= UInt64(pixels[index])
                hash = hash &* 0x0000_0100_0000_01B3
            }
        }
        return hash
    }

    /// Logs a blob scanout flush's frame hash: the first hash of a resource, then each change. Unchanged
    /// flushes are counted and logged at 1, 2, 4, 8, ... so that a frozen frame shows as a stalled count.
    func scanoutFrame(resourceID: UInt32, hash: UInt64) {
        let text = "0x" + String(hash, radix: 16).leftPadded(to: 16)
        guard let state = frames[resourceID] else {
            frames[resourceID] = (hash, 0)
            sink("gpu3d: BLOB_SCANOUT frame res=\(resourceID) hash=\(text) first")
            return
        }
        guard state.hash == hash else {
            sink("gpu3d: BLOB_SCANOUT frame res=\(resourceID) hash=\(text) changed after unchanged=\(state.unchanged)")
            frames[resourceID] = (hash, 0)
            return
        }
        let unchanged = state.unchanged + 1
        frames[resourceID] = (hash, unchanged)
        if unchanged & (unchanged - 1) == 0 {
            sink("gpu3d: BLOB_SCANOUT frame res=\(resourceID) hash=\(text) unchanged=\(unchanged)")
        }
    }

    // MARK: - Arguments

    /// The key arguments of a command, from its request bytes (virtio 1.2, 5.7.6).
    static func arguments(_ type: UInt32, _ bytes: [UInt8]) -> String {
        switch type {
        case C.resourceCreate3D:
            return "res=\(u32(bytes, 24)) target=\(u32(bytes, 28)) format=\(u32(bytes, 32))"
                + " bind=\(hex(u32(bytes, 36))) \(u32(bytes, 40))x\(u32(bytes, 44)) depth=\(u32(bytes, 48))"
                + " array=\(u32(bytes, 52)) last=\(u32(bytes, 56)) samples=\(u32(bytes, 60))"
                + " flags=\(hex(u32(bytes, 64)))"
        case C.resourceCreate2D:
            return "res=\(u32(bytes, 24)) format=\(u32(bytes, 28)) \(u32(bytes, 32))x\(u32(bytes, 36))"
        case C.resourceUnref, C.resourceDetachBacking:
            return "res=\(u32(bytes, 24))"
        case C.resourceAttachBacking:
            return "res=\(u32(bytes, 24)) entries=\(u32(bytes, 28))"
        case C.setScanout:
            return "scanout=\(u32(bytes, 40)) res=\(u32(bytes, 44)) rect=\(rect(bytes, 24))"
        case C.setScanoutBlob:
            let strides = (0..<4).map { u32(bytes, 64 + 4 * $0) }
            let offsets = (0..<4).map { u32(bytes, 80 + 4 * $0) }
            return "scanout=\(u32(bytes, 40)) res=\(u32(bytes, 44)) rect=\(rect(bytes, 24))"
                + " \(u32(bytes, 48))x\(u32(bytes, 52)) format=\(u32(bytes, 56))"
                + " strides=\(strides) offsets=\(offsets)"
        case C.resourceFlush:
            return "res=\(u32(bytes, 40)) rect=\(rect(bytes, 24))"
        case C.transferToHost2D:
            return "res=\(u32(bytes, 48)) rect=\(rect(bytes, 24)) offset=\(u64(bytes, 40))"
        case C.ctxCreate:
            return "init=\(hex(u32(bytes, 28))) name=\(cString(bytes, 32, 64))"
        case C.ctxAttachResource, C.ctxDetachResource:
            return "res=\(u32(bytes, 24))"
        case C.transferToHost3D, C.transferFromHost3D:
            return "res=\(u32(bytes, 56)) level=\(u32(bytes, 60)) box=\(box(bytes, 24))"
                + " offset=\(u64(bytes, 48)) stride=\(u32(bytes, 64)) layerStride=\(u32(bytes, 68))"
        case C.submit3D:
            return "size=\(u32(bytes, 24))"
        case C.resourceCreateBlob:
            return "res=\(u32(bytes, 24)) mem=\(u32(bytes, 28)) flags=\(hex(u32(bytes, 32)))"
                + " entries=\(u32(bytes, 36)) id=\(u64(bytes, 40)) size=\(u64(bytes, 48))"
        case C.resourceMapBlob:
            return "res=\(u32(bytes, 24)) offset=\(u64(bytes, 32))"
        case C.resourceUnmapBlob:
            return "res=\(u32(bytes, 24))"
        case C.getCapsetInfo:
            return "index=\(u32(bytes, 24))"
        case C.getCapset:
            return "id=\(u32(bytes, 24)) version=\(u32(bytes, 28))"
        default:
            return ""
        }
    }

    static func replyName(_ type: UInt32) -> String {
        switch type {
        case VirtioGPU.Response.okNoData: return "OK_NODATA"
        case VirtioGPU.Response.okDisplayInfo: return "OK_DISPLAY_INFO"
        case VirtioGPU.Response.okCapsetInfo: return "OK_CAPSET_INFO"
        case VirtioGPU.Response.okCapset: return "OK_CAPSET"
        case VirtioGPU.Response.okMapInfo: return "OK_MAP_INFO"
        default: return hex(type)
        }
    }

    // MARK: - Byte helpers (little endian, bounds checked: a short request reads as zero)

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }

    private static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= bytes.count else { return 0 }
        return (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
    }

    private static func rect(_ bytes: [UInt8], _ offset: Int) -> String {
        "\(u32(bytes, offset)),\(u32(bytes, offset + 4)) \(u32(bytes, offset + 8))x\(u32(bytes, offset + 12))"
    }

    private static func box(_ bytes: [UInt8], _ offset: Int) -> String {
        let x = u32(bytes, offset), y = u32(bytes, offset + 4), z = u32(bytes, offset + 8)
        let w = u32(bytes, offset + 12), h = u32(bytes, offset + 16), d = u32(bytes, offset + 20)
        return "\(x),\(y),\(z) \(w)x\(h)x\(d)"
    }

    private static func cString(_ bytes: [UInt8], _ offset: Int, _ length: Int) -> String {
        guard offset < bytes.count else { return "" }
        let end = min(bytes.count, offset + length)
        let slice = bytes[offset..<end].prefix { $0 != 0 }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func hex(_ value: UInt32) -> String {
        "0x" + String(value, radix: 16)
    }
}

private extension String {
    /// The string with zeros on the left up to `length` characters.
    func leftPadded(to length: Int) -> String {
        String(repeating: "0", count: max(0, length - count)) + self
    }
}
