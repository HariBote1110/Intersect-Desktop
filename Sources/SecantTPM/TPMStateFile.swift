import Foundation

/// The file that holds a saved NV image. Saves are atomic: the old file stays until the new one is complete.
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
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
