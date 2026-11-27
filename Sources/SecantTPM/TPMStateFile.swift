import Darwin
import Foundation

/// The file that holds a saved NV image. A save is durable: the image is written to a temporary file in the
/// same directory, flushed, renamed over the target, and the directory is flushed. The old file stays until the rename.
public struct TPMStateFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Returns the saved image, or nil when there is no file. Throws when the size is wrong.
    public func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        guard data.count == TPMEngine.nvImageSize else {
            throw TPMEngineError.stateSizeMismatch(expected: TPMEngine.nvImageSize, actual: data.count)
        }
        return data
    }

    public func save(_ data: Data) throws {
        guard data.count == TPMEngine.nvImageSize else {
            throw TPMEngineError.stateSizeMismatch(expected: TPMEngine.nvImageSize, actual: data.count)
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try Self.writeFlushed(data, to: temporary)
            guard rename(temporary.path, url.path) == 0 else {
                throw Self.posixError()
            }
            try Self.flushDirectory(directory)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Creates `file` exclusively, writes all of `data`, and flushes it to the disk.
    private static func writeFlushed(_ data: Data, to file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try flushToDisk(handle.fileDescriptor)
    }

    /// Flushes the directory entry, so that a rename made in it survives a crash.
    private static func flushDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw posixError()
        }
        defer { close(descriptor) }
        try flushToDisk(descriptor)
    }

    /// Flushes `descriptor` through to the drive. F_FULLFSYNC is stronger than fsync on macOS;
    /// where a file system refuses it, fsync is the fallback.
    private static func flushToDisk(_ descriptor: Int32) throws {
        if fcntl(descriptor, F_FULLFSYNC) == -1 {
            guard fsync(descriptor) == 0 else {
                throw posixError()
            }
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
    }
}
