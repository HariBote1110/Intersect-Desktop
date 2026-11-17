import Foundation

/// Message types carried inside `VDAgentMessage.type`.
public enum VDAgentMessageType {
    public static let clipboard: UInt32 = 4
    public static let announceCapabilities: UInt32 = 6
    public static let clipboardGrab: UInt32 = 7
    public static let clipboardRequest: UInt32 = 8
    public static let clipboardRelease: UInt32 = 9
    public static let maxClipboard: UInt32 = 11
}

/// Bit numbers inside the capability array.
public enum VDAgentCapability {
    /// The old push-style clipboard. Not announced.
    public static let clipboard = 3
    public static let clipboardByDemand = 5
    /// Not announced: announcing it changes the clipboard message layout.
    public static let clipboardSelection = 6
    public static let guestLineEndLF = 8
    public static let guestLineEndCRLF = 9
    public static let maxClipboard = 10
}

/// Clipboard data types used in `CLIPBOARD_GRAB`, `CLIPBOARD_REQUEST` and `CLIPBOARD`.
public enum VDAgentClipboardType {
    public static let none: UInt32 = 0
    public static let utf8Text: UInt32 = 1
}

public struct VDAgentMessage: Equatable, Sendable {
    public var type: UInt32
    public var payload: [UInt8]

    public init(type: UInt32, payload: [UInt8]) {
        self.type = type
        self.payload = payload
    }
}

public enum VDAgentFramingError: Error, Equatable, Sendable {
    case unsupportedProtocol(UInt32)
    case messageTooLarge(UInt32)
}

/// Little-endian wire helpers shared by the framer and the session.
enum VDAgentWire {
    static let protocolVersion: UInt32 = 1
    /// The only port the host writes to, and the only port it reads from.
    static let clientPort: UInt32 = 1
    static let maximumChunkSize = 1024
    static let messageHeaderSize = 20
    static let chunkHeaderSize = 8

    static func u32(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ]
    }

    static func u64(_ value: UInt64) -> [UInt8] {
        u32(UInt32(value & 0xFFFF_FFFF)) + u32(UInt32((value >> 32) & 0xFFFF_FFFF))
    }

    static func readUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | UInt32(bytes[index + 1]) << 8
            | UInt32(bytes[index + 2]) << 16
            | UInt32(bytes[index + 3]) << 24
    }

    static func readInt32(_ bytes: [UInt8], at index: Int) -> Int32 {
        Int32(bitPattern: readUInt32(bytes, at: index))
    }

    /// The message header followed by the payload, without any chunk headers.
    static func body(of message: VDAgentMessage) -> [UInt8] {
        u32(protocolVersion)
            + u32(message.type)
            + u64(0)
            + u32(UInt32(message.payload.count))
            + message.payload
    }

    static func chunkHeader(port: UInt32, size: Int) -> [UInt8] {
        u32(port) + u32(UInt32(size))
    }

    static func has(capability: Int, in words: [UInt32]) -> Bool {
        guard capability >= 0 else { return false }
        let word = capability / 32
        guard word < words.count else { return false }
        return words[word] & (1 << UInt32(capability % 32)) != 0
    }
}
