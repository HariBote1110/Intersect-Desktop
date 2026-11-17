import Foundation

/// チャンクの組み立てと分解。
public struct VDAgentFramer: Sendable {
    public init(maximumMessageSize: Int = 1 << 20) {
        self.maximumMessageSize = max(0, maximumMessageSize)
    }

    /// 1 つのメッセージを、port 1 のチャンク（データ 1024 バイト以下）の並びに変える
    public static func encode(_ message: VDAgentMessage) -> [UInt8] {
        let body = VDAgentWire.body(of: message)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(body.count + (body.count / VDAgentWire.maximumChunkSize + 1) * 8)
        var index = 0
        repeat {
            let end = min(index + VDAgentWire.maximumChunkSize, body.count)
            bytes += VDAgentWire.chunkHeader(port: VDAgentWire.clientPort, size: end - index)
            bytes += body[index..<end]
            index = end
        } while index < body.count
        return bytes
    }

    /// 受け取ったバイト列（任意の位置で切れていてよい）を足し、組み上がったメッセージを返す。
    /// エラーを投げた後の状態は不定（呼び出し側は接続を切ってやり直す）
    public mutating func feed(_ bytes: [UInt8]) throws -> [VDAgentMessage] {
        buffer.append(contentsOf: bytes)
        var messages: [VDAgentMessage] = []
        while true {
            let headerStart = cursor
            guard headerStart + VDAgentWire.chunkHeaderSize <= buffer.count else { break }
            let port = VDAgentWire.readUInt32(buffer, at: headerStart)
            let size = Int(VDAgentWire.readUInt32(buffer, at: headerStart + 4))
            let bodyStart = headerStart + VDAgentWire.chunkHeaderSize
            guard bodyStart + size <= buffer.count else { break }

            if port == VDAgentWire.clientPort {
                messageBytes.append(contentsOf: buffer[bodyStart..<(bodyStart + size)])
            }
            cursor = bodyStart + size
            try drain(&messages)
        }
        compact()
        return messages
    }

    /// Takes every complete message out of `messageBytes`.
    private mutating func drain(_ messages: inout [VDAgentMessage]) throws {
        while messageBytes.count - messageCursor >= VDAgentWire.messageHeaderSize {
            let start = messageCursor
            let protocolVersion = VDAgentWire.readUInt32(messageBytes, at: start)
            guard protocolVersion == VDAgentWire.protocolVersion else {
                throw VDAgentFramingError.unsupportedProtocol(protocolVersion)
            }

            let type = VDAgentWire.readUInt32(messageBytes, at: start + 4)
            let declaredSize = VDAgentWire.readUInt32(messageBytes, at: start + 16)
            guard Int(declaredSize) <= maximumMessageSize else {
                throw VDAgentFramingError.messageTooLarge(declaredSize)
            }

            let size = Int(declaredSize)
            guard messageBytes.count - start >= VDAgentWire.messageHeaderSize + size else { return }

            let payloadStart = start + VDAgentWire.messageHeaderSize
            let payload = Array(messageBytes[payloadStart..<(payloadStart + size)])
            messages.append(VDAgentMessage(type: type, payload: payload))
            messageCursor = payloadStart + size
        }
        if messageCursor == messageBytes.count {
            messageBytes.removeAll(keepingCapacity: true)
            messageCursor = 0
        }
    }

    /// Drops the consumed prefix so the buffers do not grow without bound.
    private mutating func compact() {
        if cursor == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
        } else if cursor >= 4096 {
            buffer.removeFirst(cursor)
            cursor = 0
        }
        if messageCursor >= 4096 {
            messageBytes.removeFirst(messageCursor)
            messageCursor = 0
        }
    }

    private let maximumMessageSize: Int

    /// Raw bytes received but not yet framed into chunks.
    private var buffer: [UInt8] = []
    private var cursor = 0

    /// Port 1 payload bytes received but not yet framed into messages.
    private var messageBytes: [UInt8] = []
    private var messageCursor = 0
}
