import Darwin
import Foundation
import SecantCore

/// Size of the UEFI variable store the firmware expects: three 256 KiB blocks
/// (the variable store, the fault tolerant write area and its spare).
package let variableStoreSize: UInt64 = 0x000C_0000

/// The `--vars` file, kept open so that every commit lands on disk.
package final class VariableStore: @unchecked Sendable {
    package let descriptor: Int32
    private let path: String
    /// Where the pwrite failure is reported (the machine's sink).
    private let log: SecantLogSink
    private let lock = NSLock()
    private var commitCount = 0
    private var eraseCount = 0
    private var writtenBytes = 0

    package init(descriptor: Int32, path: String, log: SecantLogSink) {
        self.descriptor = descriptor
        self.path = path
        self.log = log
    }

    /// Writes `bytes` back at `offset`.
    private func write(bytes: ArraySlice<UInt8>, at offset: Int) {
        var written = 0
        let count = bytes.count
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while written < count {
                let result = pwrite(descriptor, base + written, count - written, off_t(offset + written))
                if result < 0 {
                    if errno == EINTR { continue }
                    log.writeError("ERROR: pwrite to \(path) failed:"
                        + " errno \(errno)\n")
                    return
                }
                written += result
            }
        }
    }

    /// Fills a brand-new store: the whole file is written and synced once, and
    /// the initial fill is not counted as a guest commit.
    package func initialise(contents: [UInt8]) {
        write(bytes: contents[0...], at: 0)
        _ = fsync(descriptor)
    }

    /// Writes a changed range of the flash back to the file. A range that spans
    /// a whole erase block is an erase, which is also synced.
    package func commit(range: Range<Int>, contents: [UInt8]) {
        guard range.lowerBound >= 0, range.upperBound <= contents.count else { return }
        write(bytes: contents[range], at: range.lowerBound)
        let isErase = range.count >= CFIFlash.blockSize
            && range.lowerBound % CFIFlash.blockSize == 0
        if isErase {
            _ = fsync(descriptor)
        }
        lock.lock()
        commitCount += 1
        writtenBytes += range.count
        if isErase { eraseCount += 1 }
        lock.unlock()
    }

    /// One line for the end-of-run summary.
    package func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "\(commitCount) commits (\(eraseCount) erases), \(writtenBytes) bytes written"
    }
}
