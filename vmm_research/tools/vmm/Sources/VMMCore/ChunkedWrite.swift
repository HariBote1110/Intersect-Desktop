import Foundation

// V4f: writing a large buffer through `write(2)` in pieces.
//
// Darwin's `write(2)` fails with EINVAL when the length exceeds INT_MAX, so a
// 4 GiB guest RAM dump cannot go out in one call. The loop lives here, away from
// the file descriptor, so that `swift test` can drive it with a fake writer.

/// Writes `count` bytes starting at `start` by calling `write` with pieces of at
/// most `maxChunk` bytes. A short write continues from where it stopped, and an
/// EINTR is retried.
///
/// - Parameter write: stands for `write(2)`. It returns the bytes accepted, or
///   -1 with `errno` set.
/// - Returns: the total bytes written, or nil on any other error or when a write
///   makes no progress.
public func writeInChunks(start: UnsafeRawPointer, count: Int, maxChunk: Int,
                          write: (UnsafeRawPointer, Int) -> Int) -> Int? {
    precondition(maxChunk > 0, "the chunk size must be positive")
    var written = 0
    while written < count {
        let length = min(maxChunk, count - written)
        let accepted = write(start + written, length)
        if accepted < 0 {
            if errno == EINTR { continue }
            return nil
        }
        guard accepted > 0 else { return nil }
        written += accepted
    }
    return written
}
