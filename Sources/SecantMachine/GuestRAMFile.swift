import Darwin
import SecantCore

/// Writes all of guest RAM to `path`. Returns the byte count, or nil on failure.
package func writeGuestRAM(_ memory: GuestMemory, to path: String) -> Int? {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    guard let start = memory.pointer(at: memory.base, length: memory.size) else { return nil }
    // V4f: write(2) fails with EINVAL above INT_MAX, so a 4 GiB dump goes out
    // in 1 GiB pieces (see ChunkedWrite.swift).
    return writeInChunks(start: UnsafeRawPointer(start), count: memory.size,
                         maxChunk: 1 << 30) { pointer, length in
        write(descriptor, pointer, length)
    }
}
