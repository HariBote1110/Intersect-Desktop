import Darwin
import Foundation

// MARK: - Console output (S8)
//
// The machine does not write to the process's stdout or stderr itself. Every line it
// prints goes to a `SecantLogSink`, so a host can redirect, collect or drop it. The
// CLI keeps the default `.standard`, which reproduces the old output exactly.

/// Which of the process's two console streams a piece of output belongs to.
public enum SecantLogStream: Sendable {
    case standardOutput
    case standardError
}

/// Receives the console output of a machine. `write` gets the exact bytes, with any
/// newline already included, and must be safe to call from any thread: the vCPU and
/// orchestrator threads all write.
public struct SecantLogSink: Sendable {
    public var write: @Sendable (SecantLogStream, String) -> Void

    public init(write: @escaping @Sendable (SecantLogStream, String) -> Void) {
        self.write = write
    }

    /// The process's own streams. Standard output goes through the same stdio stream
    /// that `print` used, without a flush, so the bytes and their order against other
    /// stdout writes are unchanged. Standard error is an unbuffered write, as before.
    public static let standard = SecantLogSink { stream, text in
        switch stream {
        case .standardOutput:
            var text = text
            text.withUTF8 { buffer in
                _ = fwrite(buffer.baseAddress, 1, buffer.count, stdout)
            }
        case .standardError:
            FileHandle.standardError.write(Data(text.utf8))
        }
    }

    /// Drops every write.
    public static let discard = SecantLogSink { _, _ in }

    /// Writes `text` and a newline to standard output, as `print` did.
    package func writeLine(_ text: String) {
        write(.standardOutput, text + "\n")
    }

    /// Writes `text` to standard error exactly as given. The caller adds any newline.
    package func writeError(_ text: String) {
        write(.standardError, text)
    }
}

extension SecantMachine {
    /// Prints one line through the sink. Used in place of `print`.
    package func log(_ text: String) {
        logSink.writeLine(text)
    }

    /// Writes raw text to standard error through the sink. Used in place of
    /// `FileHandle.standardError.write`.
    package func logError(_ text: String) {
        logSink.writeError(text)
    }
}
