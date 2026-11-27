import Foundation
import Testing

@testable import SecantCore

/// V4f: `write(2)` on Darwin returns EINVAL for a length above INT_MAX, so a
/// 4 GiB guest RAM dump must be written in pieces. The loop is a decision, so it
/// lives in SecantCore and is tested with a fake writer in place of `write(2)`.
@Suite("Chunked write")
struct ChunkedWriteTests {
    /// A pointer that the fake writers never dereference.
    private let base = UnsafeRawPointer(bitPattern: 0x1000)!

    @Test("No single write exceeds the chunk size")
    func chunksAreBounded() {
        var lengths: [Int] = []
        let result = writeInChunks(start: base, count: 10, maxChunk: 4) { _, length in
            lengths.append(length)
            return length
        }
        #expect(result == 10)
        #expect(lengths.allSatisfy { $0 <= 4 })
        #expect(lengths.reduce(0, +) == 10)
    }

    @Test("A 4 GiB dump is split into writes of at most 1 GiB")
    func fourGiBIsSplit() {
        let gib = 1 << 30
        var largest = 0
        var total = 0
        let result = writeInChunks(start: base, count: 4 * gib, maxChunk: gib) { _, length in
            largest = max(largest, length)
            total += length
            return length
        }
        #expect(result == 4 * gib)
        #expect(largest == gib)
        #expect(total == 4 * gib)
    }

    @Test("A partial write continues from where the last one stopped")
    func partialWritesContinue() {
        var offsets: [Int] = []
        var delivered = 0
        let result = writeInChunks(start: base, count: 10, maxChunk: 4) { pointer, length in
            offsets.append(pointer - base)
            let accepted = min(length, 3)
            delivered += accepted
            return accepted
        }
        #expect(result == 10)
        #expect(delivered == 10)
        // Each call starts exactly where the bytes before it ended: 4 bytes asked,
        // 3 taken, so the next call starts at 3, and so on to the last single byte.
        #expect(offsets == [0, 3, 6, 9])
    }

    @Test("EINTR is retried and the write then completes")
    func interruptedWriteIsRetried() {
        var calls = 0
        let result = writeInChunks(start: base, count: 6, maxChunk: 6) { _, length in
            calls += 1
            if calls == 1 {
                errno = EINTR
                return -1
            }
            return length
        }
        #expect(result == 6)
        #expect(calls == 2)
    }

    @Test("Any other error gives nil")
    func otherErrorFails() {
        let result = writeInChunks(start: base, count: 6, maxChunk: 6) { _, _ in
            errno = EIO
            return -1
        }
        #expect(result == nil)
    }

    @Test("A write that makes no progress gives nil")
    func zeroProgressFails() {
        let result = writeInChunks(start: base, count: 6, maxChunk: 6) { _, _ in 0 }
        #expect(result == nil)
    }
}
