import Foundation
import Testing
import IntersectAgent

// MARK: - Helpers

private struct Chunk: Equatable {
    var port: UInt32
    var data: [UInt8]
}

/// Splits wire bytes into chunks, checking the chunk headers are well formed.
private func splitChunks(_ bytes: [UInt8]) -> [Chunk] {
    var chunks: [Chunk] = []
    var index = 0
    while index < bytes.count {
        guard index + 8 <= bytes.count else { return chunks }
        let port = littleEndianUInt32(bytes, at: index)
        let size = Int(littleEndianUInt32(bytes, at: index + 4))
        let start = index + 8
        guard start + size <= bytes.count else { return chunks }
        chunks.append(Chunk(port: port, data: Array(bytes[start..<(start + size)])))
        index = start + size
    }
    return chunks
}

private func littleEndianUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
    guard index >= 0, index + 4 <= bytes.count else { return 0 }
    return UInt32(bytes[index])
        | UInt32(bytes[index + 1]) << 8
        | UInt32(bytes[index + 2]) << 16
        | UInt32(bytes[index + 3]) << 24
}

private func littleEndianUInt64(_ bytes: [UInt8], at index: Int) -> UInt64 {
    UInt64(littleEndianUInt32(bytes, at: index))
        | UInt64(littleEndianUInt32(bytes, at: index + 4)) << 32
}

private func messageHeader(
    protocol protocolVersion: UInt32 = 1,
    type: UInt32,
    opaque: UInt64 = 0,
    size: UInt32
) -> [UInt8] {
    var bytes: [UInt8] = []
    for value in [protocolVersion, type, UInt32(opaque & 0xFFFF_FFFF), UInt32(opaque >> 32), size] {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 24) & 0xFF))
    }
    return bytes
}

/// Chunked wire bytes for a hand-made message, always using port 1.
private func chunked(_ body: [UInt8], port: UInt32 = 1, chunkSize: Int = 1024) -> [UInt8] {
    var bytes: [UInt8] = []
    var index = 0
    while index < body.count {
        let end = min(index + chunkSize, body.count)
        let slice = Array(body[index..<end])
        bytes += littleEndianBytes(UInt32(port))
        bytes += littleEndianBytes(UInt32(slice.count))
        bytes += slice
        index = end
    }
    return bytes
}

private func littleEndianBytes(_ value: UInt32) -> [UInt8] {
    [
        UInt8(value & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 24) & 0xFF)
    ]
}

private func payload(count: Int) -> [UInt8] {
    (0..<count).map { UInt8($0 % 251) }
}

// MARK: - encode

@Suite("VDAgentFramer.encode")
struct VDAgentFramerEncodeTests {
    @Test("ヘッダの各フィールドがリトルエンディアンで並ぶ")
    func headerFields() {
        let bytes = VDAgentFramer.encode(
            VDAgentMessage(type: 7, payload: [0xAA, 0xBB, 0xCC])
        )
        #expect(bytes.count == 8 + 20 + 3)
        #expect(littleEndianUInt32(bytes, at: 0) == 1, "chunk port")
        #expect(littleEndianUInt32(bytes, at: 4) == 23, "chunk size")
        #expect(littleEndianUInt32(bytes, at: 8) == 1, "protocol")
        #expect(littleEndianUInt32(bytes, at: 12) == 7, "type")
        #expect(littleEndianUInt64(bytes, at: 16) == 0, "opaque")
        #expect(littleEndianUInt32(bytes, at: 24) == 3, "payload size")
        let payload = bytes.count > 28 ? Array(bytes[28...]) : []
        #expect(payload == [0xAA, 0xBB, 0xCC])
    }

    @Test("opaque は 0、type と payload の長さが反映される")
    func opaqueIsZeroAndSizeIsPayloadLength() {
        let bytes = VDAgentFramer.encode(
            VDAgentMessage(type: VDAgentMessageType.clipboardRequest, payload: [1, 0, 0, 0])
        )
        #expect(littleEndianUInt32(bytes, at: 12) == VDAgentMessageType.clipboardRequest)
        #expect(littleEndianUInt64(bytes, at: 16) == 0)
        #expect(littleEndianUInt32(bytes, at: 24) == 4)
    }

    @Test("空の payload でもヘッダ 20 バイトのチャンクを 1 つ作る")
    func emptyPayload() throws {
        let bytes = VDAgentFramer.encode(
            VDAgentMessage(type: VDAgentMessageType.clipboardRelease, payload: [])
        )
        let chunks = splitChunks(bytes)
        #expect(chunks.count == 1)
        let chunk = try #require(chunks.first)
        #expect(chunk.port == 1)
        #expect(chunk.data.count == 20)
        #expect(littleEndianUInt32(chunk.data, at: 16) == 0, "payload size")
    }

    @Test("全体がちょうど 1024 バイトならチャンクは 1 つ")
    func exactlyOneChunk() throws {
        // 20 byte header + 1004 bytes of payload.
        let message = VDAgentMessage(type: 1, payload: payload(count: 1004))
        let chunks = splitChunks(VDAgentFramer.encode(message))
        #expect(chunks.count == 1)
        let chunk = try #require(chunks.first)
        #expect(chunk.data.count == 1024)
        #expect(chunks.allSatisfy { $0.port == 1 })
    }

    @Test("1 バイト超えると 2 つに分かれ、2 つ目は 1 バイト")
    func oneByteOver() {
        let message = VDAgentMessage(type: 1, payload: payload(count: 1005))
        let chunks = splitChunks(VDAgentFramer.encode(message))
        #expect(chunks.count == 2)
        #expect(chunks.map(\.data.count) == [1024, 1])
        #expect(chunks.allSatisfy { $0.port == 1 })
    }

    @Test("大きなメッセージは 1024 バイトずつに区切られ、最後だけ短い")
    func manyChunks() {
        // 20 + 5000 = 5020 bytes -> 4 * 1024 + 924.
        let message = VDAgentMessage(type: 4, payload: payload(count: 5000))
        let chunks = splitChunks(VDAgentFramer.encode(message))
        #expect(chunks.map(\.data.count) == [1024, 1024, 1024, 1024, 924])
        #expect(chunks.allSatisfy { $0.port == 1 })
        let joined = chunks.flatMap(\.data)
        #expect(joined == messageHeader(type: 4, size: 5000) + message.payload)
    }

    @Test("チャンクの区切りはヘッダとデータの境目を気にしない")
    func splitsAcrossHeaderBoundary() {
        // A 1024 byte chunk ends 1004 bytes into the header+payload stream.
        let message = VDAgentMessage(type: 2, payload: payload(count: 1500))
        let joined = splitChunks(VDAgentFramer.encode(message)).flatMap(\.data)
        guard joined.count >= 20 else {
            Issue.record("encode produced only \(joined.count) bytes of chunk data")
            return
        }
        #expect(Array(joined[0..<20]) == messageHeader(type: 2, size: 1500))
        #expect(Array(joined[20...]) == message.payload)
    }
}

// MARK: - feed

@Suite("VDAgentFramer.feed")
struct VDAgentFramerFeedTests {
    @Test("まとめて渡すと 1 つのメッセージになる")
    func wholeMessageAtOnce() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 6, payload: [1, 2, 3, 4])
        let messages = try framer.feed(VDAgentFramer.encode(message))
        #expect(messages == [message])
    }

    @Test("1 バイトずつ渡しても同じ結果になる")
    func oneByteAtATime() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 7, payload: payload(count: 2000))
        var received: [VDAgentMessage] = []
        for byte in VDAgentFramer.encode(message) {
            received += try framer.feed([byte])
        }
        #expect(received == [message])
    }

    @Test("壊れない範囲のまとまりで渡しても同じ結果になる")
    func arbitrarySlices() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 8, payload: payload(count: 3000))
        let bytes = VDAgentFramer.encode(message)
        var received: [VDAgentMessage] = []
        var index = 0
        let sliceSizes = [3, 8, 1, 1024, 7, 200, 1000, 5]
        var sliceIndex = 0
        while index < bytes.count {
            let end = min(index + sliceSizes[sliceIndex % sliceSizes.count], bytes.count)
            received += try framer.feed(Array(bytes[index..<end]))
            index = end
            sliceIndex += 1
        }
        #expect(received == [message])
    }

    @Test("メッセージ 2 つを 1 回で渡すと 2 つ返る")
    func twoMessagesInOneCall() throws {
        var framer = VDAgentFramer()
        let first = VDAgentMessage(type: 4, payload: [1, 0, 0, 0, 0x41])
        let second = VDAgentMessage(type: 9, payload: [])
        let messages = try framer.feed(VDAgentFramer.encode(first) + VDAgentFramer.encode(second))
        #expect(messages == [first, second])
    }

    @Test("メッセージが 2 つに分かれて届いても組み上がる")
    func splitDelivery() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 11, payload: payload(count: 40))
        let bytes = VDAgentFramer.encode(message)
        guard bytes.count > 35 else {
            Issue.record("encode returned only \(bytes.count) bytes")
            return
        }
        #expect(try framer.feed(Array(bytes[0..<10])) == [])
        #expect(try framer.feed(Array(bytes[10..<35])) == [])
        #expect(try framer.feed(Array(bytes[35...])) == [message])
    }

    @Test("port 1 以外のチャンクは中身ごと読み捨てる")
    func ignoresOtherPorts() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 4, payload: [9, 8, 7])
        let other = chunked([0xFF, 0xFF, 0xFF, 0xFF, 0xFF], port: 2)
        let messages = try framer.feed(other + VDAgentFramer.encode(message))
        #expect(messages == [message])
    }

    @Test("port 1 のメッセージの途中に挟まった port 2 のチャンクも壊さない")
    func dropsOtherPortInTheMiddle() throws {
        var framer = VDAgentFramer()
        let message = VDAgentMessage(type: 4, payload: payload(count: 100))
        let body = messageHeader(type: 4, size: 100) + message.payload
        let firstPart = chunked(Array(body[0..<50]))
        let secondPart = chunked(Array(body[50...]))
        let intruder = chunked([1, 2, 3, 4, 5, 6, 7], port: 2)
        let garbageOnPortOne = chunked([], port: 3)
        let messages = try framer.feed(firstPart + intruder + secondPart + garbageOnPortOne)
        #expect(messages == [message])
    }

    @Test("port 1 と port 2 が同じチャンクに混ざらず、port 2 だけが捨てられる")
    func onlyPortTwoDropped() throws {
        var framer = VDAgentFramer()
        let first = VDAgentMessage(type: 4, payload: [1])
        let second = VDAgentMessage(type: 4, payload: [2])
        let bytes = VDAgentFramer.encode(first) + chunked([0xDE, 0xAD], port: 2)
            + VDAgentFramer.encode(second)
        #expect(try framer.feed(bytes) == [first, second])
    }

    @Test("protocol が 1 でなければ unsupportedProtocol")
    func unsupportedProtocol() {
        var framer = VDAgentFramer()
        let body = messageHeader(protocol: 2, type: 4, size: 0)
        #expect(throws: VDAgentFramingError.unsupportedProtocol(2)) {
            try framer.feed(chunked(body))
        }
    }

    @Test("上限を超える size は messageTooLarge")
    func tooLarge() {
        var framer = VDAgentFramer(maximumMessageSize: 16)
        let body = messageHeader(type: 4, size: 17)
        #expect(throws: VDAgentFramingError.messageTooLarge(17)) {
            try framer.feed(chunked(body))
        }
    }

    @Test("上限ちょうどの size は受け付ける")
    func exactlyAtLimit() throws {
        var framer = VDAgentFramer(maximumMessageSize: 16)
        let message = VDAgentMessage(type: 4, payload: payload(count: 16))
        #expect(try framer.feed(VDAgentFramer.encode(message)) == [message])
    }

    @Test("既定の上限は 1 MiB")
    func defaultLimitIsOneMiB() {
        var framer = VDAgentFramer()
        let body = messageHeader(type: 4, size: (1 << 20) + 1)
        #expect(throws: VDAgentFramingError.messageTooLarge((1 << 20) + 1)) {
            try framer.feed(chunked(body))
        }
    }

    @Test("encode と feed の往復")
    func roundTrip() throws {
        var framer = VDAgentFramer()
        let messages = [
            VDAgentMessage(type: 1, payload: []),
            VDAgentMessage(type: 4, payload: [0x68, 0x69]),
            VDAgentMessage(type: 255, payload: payload(count: 4096))
        ]
        let bytes = messages.flatMap(VDAgentFramer.encode)
        #expect(try framer.feed(bytes) == messages)
    }

    @Test("一度エラーを投げても、その後の状態は不定でよい")
    func errorLeavesUndefinedState() {
        var framer = VDAgentFramer()
        let body = messageHeader(protocol: 3, type: 4, size: 0)
        #expect(throws: VDAgentFramingError.unsupportedProtocol(3)) {
            try framer.feed(chunked(body))
        }
        // Nothing is required of the framer after the error.
    }
}
