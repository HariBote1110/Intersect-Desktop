import Foundation

/// A single decoded message carried on the virtio-serial clipboard port.
public enum ClipboardMessage: Equatable, Sendable {
    /// UTF-8 text clipboard payload (`T <base64>`).
    case text(String)
    /// PNG-encoded image clipboard payload (`I <base64>`).
    case image(Data)
    /// Start of a host-to-guest file transfer (`FB <id> <size> <base64(relativePath)>`).
    case fileBegin(id: String, name: String, size: UInt64)
    /// One chunk of a file transfer (`FD <id> <base64(bytes)>`).
    case fileChunk(id: String, data: Data)
    /// End of a file transfer (`FE <id>`).
    case fileEnd(id: String)
}

/// The line format of the shared clipboard & drag-and-drop port, in both directions.
///
/// One message per line followed by `\n`:
/// - `T <base64 of UTF-8 text>`
/// - `I <base64 of PNG bytes>`
/// - `FB <id> <byteSize> <base64 of UTF-8 relative path>`
/// - `FD <id> <base64 of chunk bytes>`
/// - `FE <id>`
///
/// Lines that are not understood are ignored, so older endpoints keep working when
/// new message kinds are added. A line longer than `maximumLineLength` is dropped
/// whole, and the decoder resumes at the next newline.
public enum ClipboardFrame {
    /// Longest encoded line accepted, not counting the newline.
    public static let maximumLineLength = 16 << 20

    /// Default raw byte chunk size for file transfers (64 KiB).
    public static let fileChunkSize = 64 * 1024

    /// The line that carries `text`, or nil when its encoding would be too long
    /// for the decoder on the other side.
    public static func encode(_ text: String) -> Data? {
        encode(.text(text))
    }

    /// The line that carries a PNG image, or nil when `pngData` is empty or its
    /// encoding would exceed `maximumLineLength`.
    public static func encodeImage(_ pngData: Data) -> Data? {
        encode(.image(pngData))
    }

    /// Encodes any `ClipboardMessage` into a single newline-terminated line, or nil
    /// when invalid or larger than `maximumLineLength`.
    public static func encode(_ message: ClipboardMessage) -> Data? {
        let line: String
        switch message {
        case .text(let text):
            let encoded = Data(text.utf8).base64EncodedString()
            line = "T " + encoded
        case .image(let pngData):
            guard !pngData.isEmpty else { return nil }
            let encoded = pngData.base64EncodedString()
            line = "I " + encoded
        case .fileBegin(let id, let name, let size):
            guard isValidTransferID(id), let safeName = sanitizedRelativePath(name) else {
                return nil
            }
            let encodedName = Data(safeName.utf8).base64EncodedString()
            line = "FB \(id) \(size) \(encodedName)"
        case .fileChunk(let id, let data):
            guard isValidTransferID(id) else { return nil }
            let encoded = data.base64EncodedString()
            line = "FD \(id) \(encoded)"
        case .fileEnd(let id):
            guard isValidTransferID(id) else { return nil }
            line = "FE \(id)"
        }
        guard line.utf8.count <= maximumLineLength else { return nil }
        return Data((line + "\n").utf8)
    }

    /// Validates a transfer identifier (1...64 ASCII alphanumeric, `-`, or `_` characters).
    public static func isValidTransferID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 64 else { return false }
        return id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)      // 0-9
            || (byte >= 0x41 && byte <= 0x5A)   // A-Z
            || (byte >= 0x61 && byte <= 0x7A)   // a-z
            || byte == 0x2D || byte == 0x5F     // - or _
        }
    }

    /// Normalizes a relative path for file transfer and rejects traversal or absolute paths.
    public static func sanitizedRelativePath(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.hasPrefix("\\") else { return nil }
        guard !raw.contains("\0"), !raw.contains("\\") else { return nil }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return nil }
            if part.contains(":") { return nil }
        }
        return parts.joined(separator: "/")
    }

    /// Splits a byte stream into lines and decodes supported clipboard/file messages.
    /// A line may arrive in pieces, in any split.
    public struct Decoder: Sendable {
        private let maximumLineLength: Int
        private var line = Data()
        /// Set while the bytes of an overlong line are skipped.
        private var discarding = false

        public init(maximumLineLength: Int = ClipboardFrame.maximumLineLength) {
            self.maximumLineLength = maximumLineLength
        }

        /// Consumes `data` and returns the texts of the completed `T` lines, in order.
        public mutating func append(_ data: Data) -> [String] {
            appendMessages(data).compactMap { message in
                if case .text(let text) = message { return text }
                return nil
            }
        }

        /// Consumes `data` and returns every recognized message completed by it, in order.
        public mutating func appendMessages(_ data: Data) -> [ClipboardMessage] {
            var messages: [ClipboardMessage] = []
            for byte in data {
                if byte == 0x0A {
                    if !discarding, let message = Self.parse(line: line) {
                        messages.append(message)
                    }
                    line.removeAll(keepingCapacity: true)
                    discarding = false
                } else if !discarding {
                    if line.count >= maximumLineLength {
                        discarding = true
                        line.removeAll(keepingCapacity: true)
                    } else {
                        line.append(byte)
                    }
                }
            }
            return messages
        }

        private static func parse(line: Data) -> ClipboardMessage? {
            guard let firstSpace = line.firstIndex(of: 0x20),
                  let tag = String(data: line[..<firstSpace], encoding: .ascii) else {
                return nil
            }
            let rest = line[line.index(after: firstSpace)...]

            switch tag {
            case "T":
                guard let bytes = Data(base64Encoded: Data(rest)),
                      let text = String(data: bytes, encoding: .utf8) else { return nil }
                return .text(text)

            case "I":
                guard !rest.isEmpty,
                      let bytes = Data(base64Encoded: Data(rest)),
                      !bytes.isEmpty else { return nil }
                return .image(bytes)

            case "FB":
                guard let str = String(data: Data(rest), encoding: .ascii) else { return nil }
                let fields = str.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3 else { return nil }
                let id = String(fields[0])
                guard ClipboardFrame.isValidTransferID(id),
                      let size = UInt64(fields[1]),
                      let nameBytes = Data(base64Encoded: String(fields[2])),
                      let rawName = String(data: nameBytes, encoding: .utf8),
                      let safeName = ClipboardFrame.sanitizedRelativePath(rawName) else {
                    return nil
                }
                return .fileBegin(id: id, name: safeName, size: size)

            case "FD":
                guard let str = String(data: Data(rest), encoding: .ascii) else { return nil }
                let fields = str.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2 else { return nil }
                let id = String(fields[0])
                guard ClipboardFrame.isValidTransferID(id),
                      let bytes = Data(base64Encoded: String(fields[1])) else {
                    return nil
                }
                return .fileChunk(id: id, data: bytes)

            case "FE":
                guard let id = String(data: Data(rest), encoding: .ascii),
                      ClipboardFrame.isValidTransferID(id) else { return nil }
                return .fileEnd(id: id)

            default:
                return nil
            }
        }
    }
}
