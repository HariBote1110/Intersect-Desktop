import Darwin
import Foundation

/// The points on the host-input-to-guest-reaction path that the latency trace stamps.
public enum LatencyEvent: String, Sendable {
    /// A keyboard report was enqueued for the guest (detail: usage code or 0).
    case inputKey
    /// A tablet report was enqueued (detail: 1 if it coalesced into the queue tail, else 0).
    case inputPointer
    /// xHCI completed an interrupt-IN TD with HID data (detail: 1 if a TD was already
    /// waiting when the data became ready, 0 if it completed when the guest posted a TD).
    case hidComplete
    /// Data was ready but no TD was available to complete.
    case hidNoTD
    /// TRANSFER_TO_HOST_2D on the scanout resource (detail: width * height).
    case gpuTransfer
    /// RESOURCE_FLUSH on the scanout resource (detail: width * height).
    case gpuFlush
    /// A cursor queue command (detail: 0x0300 UPDATE_CURSOR or 0x0301 MOVE_CURSOR).
    case gpuCursor
    /// A display capture tick found changed rows (detail: number of changed rows).
    case captureChanged
    /// The main thread assigned new layer contents.
    case present
    /// The main thread placed the hardware cursor overlay for a cursor change (detail: 1 if shown, 0 if hidden).
    case cursorPresent
}

public enum LatencyTraceError: Error, CustomStringConvertible {
    case cannotCreate(String)

    public var description: String {
        switch self {
        case let .cannotCreate(path): "latency trace file cannot be created: \(path)"
        }
    }
}

/// Opt-in latency trace. `shared` is nil unless the CLI asked for `--trace-latency`,
/// so every hook is a single optional check when tracing is off.
///
/// `record` stamps the event under a short lock and appends it to memory only; the
/// file is written by a timer on its own queue every second, and by `flush`. No
/// file I/O happens on the recording path.
public final class LatencyTrace: @unchecked Sendable {
    /// Set once at start-up, before the devices run.
    nonisolated(unsafe) public static var shared: LatencyTrace?

    private struct Entry {
        let stamp: UInt64
        let event: LatencyEvent
        let detail: Int
    }

    private let fileHandle: FileHandle
    private let recordLock = NSLock()
    private var pending: [Entry] = []
    /// Serialises writes, so batches reach the file in the order they were taken.
    private let writeLock = NSLock()
    private var timer: DispatchSourceTimer?

    public init(path: String) throws {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path)
        else {
            throw LatencyTraceError.cannotCreate(path)
        }
        fileHandle = handle

        let source = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "secant.latency-trace", qos: .utility)
        )
        source.schedule(deadline: .now() + 1, repeating: 1)
        source.setEventHandler { [weak self] in self?.flush() }
        source.resume()
        timer = source
    }

    deinit {
        timer?.cancel()
        flush()
        try? fileHandle.close()
    }

    /// Stamps and queues one event. Safe to call from any thread.
    public func record(_ event: LatencyEvent, _ detail: Int = 0) {
        recordLock.lock()
        pending.append(Entry(stamp: clock_gettime_nsec_np(CLOCK_UPTIME_RAW), event: event, detail: detail))
        recordLock.unlock()
    }

    /// Writes every queued event to the file now.
    public func flush() {
        writeLock.lock()
        defer { writeLock.unlock() }

        recordLock.lock()
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        recordLock.unlock()

        guard !batch.isEmpty else { return }
        var text = ""
        text.reserveCapacity(batch.count * 32)
        for entry in batch {
            text += "\(entry.stamp)\t\(entry.event.rawValue)\t\(entry.detail)\n"
        }
        try? fileHandle.write(contentsOf: Data(text.utf8))
    }
}
