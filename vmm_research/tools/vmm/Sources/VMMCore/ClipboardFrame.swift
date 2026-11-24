import Foundation

/// The line format of the shared clipboard on the clipboard port, in both directions.
///
/// One message per line: `T <base64 of the UTF-8 text>` followed by a newline.
/// Lines that are not understood are ignored, so a later version can add message
/// kinds without breaking this one. A line longer than `maximumLineLength` is
/// dropped whole, and the decoder resumes at the next newline.
public enum ClipboardFrame {
    /// Longest encoded line accepted, not counting the newline.
    public static let maximumLineLength = 16 << 20

    /// The line that carries `text`, or nil when its encoding would be too long
    /// for the decoder on the other side.
    public static func encode(_ text: String) -> Data? {
        let encoded = Data(text.utf8).base64EncodedString()
        let line = "T " + encoded
        guard line.utf8.count <= maximumLineLength else { return nil }
        return Data((line + "\n").utf8)
    }

    /// Splits a byte stream into lines and returns the texts of the complete `T`
    /// lines. A line may arrive in pieces, in any split.
    public struct Decoder {
        private let maximumLineLength: Int
        private var line = Data()
        /// Set while the bytes of an overlong line are skipped.
        private var discarding = false

        public init(maximumLineLength: Int = ClipboardFrame.maximumLineLength) {
            self.maximumLineLength = maximumLineLength
        }

        /// Consumes `data` and returns the texts of the lines it completes, in order.
        public mutating func append(_ data: Data) -> [String] {
            var texts: [String] = []
            for byte in data {
                if byte == 0x0A {
                    if !discarding, let text = Self.text(from: line) {
                        texts.append(text)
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
            return texts
        }

        /// The text of one `T` line, or nil for any other or malformed line.
        private static func text(from line: Data) -> String? {
            let prefix = Data("T ".utf8)
            guard line.starts(with: prefix) else { return nil }
            let encoded = line.dropFirst(prefix.count)
            guard let bytes = Data(base64Encoded: Data(encoded)) else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }
}
