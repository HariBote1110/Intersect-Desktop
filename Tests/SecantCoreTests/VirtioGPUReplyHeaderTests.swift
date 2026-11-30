import Foundation
import Testing

@testable import SecantCore

/// The control reply header: the 24-byte value `ReplyHeader` must give the bytes the old
/// byte-array builder gave, for every response type and every kind of request.
@Suite("VirtioGPU reply header")
struct VirtioGPUReplyHeaderTests {
    /// The old `VirtioGPU.reply` (before `ReplyHeader`), kept verbatim as the golden reference.
    private static func legacyReply(type: UInt32, payload: [UInt8], to request: VirtioGPU.ControlHeader?) -> [UInt8] {
        var bytes = littleEndian32(type)
        if let request, request.flags & 1 != 0 {
            bytes += littleEndian32(1 | (request.flags & 2))
            bytes += littleEndian64(request.fence)
            bytes += littleEndian32(request.context)
            bytes += [request.ringIndex, 0, 0, 0]
        } else {
            bytes += littleEndian32(0)
            bytes += littleEndian64(0)
            bytes += littleEndian32(request?.context ?? 0)
            bytes += [0, 0, 0, 0]
        }
        return bytes + payload
    }

    private static func littleEndian32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static func littleEndian64(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static let types: [UInt32] = [
        0x1100, 0x1101, 0x1102, 0x1103, 0x1104, 0x1105, 0x1106, 0x1107, 0x1108,
        0x1200, 0x1201, 0x1202, 0x1203, 0x1204, 0x1205, 0x1206, 0x11FF,
    ]

    private static let requests: [VirtioGPU.ControlHeader?] = [
        nil,
        VirtioGPU.ControlHeader(type: 0x0207, flags: 0, fence: 0, context: 0, ringIndex: 0),
        VirtioGPU.ControlHeader(type: 0x0207, flags: 1, fence: 0xDEAD_BEEF_CAFE, context: 5, ringIndex: 3),
        VirtioGPU.ControlHeader(type: 0x0207, flags: 3, fence: 1, context: 0xFFFF_FFFF, ringIndex: 7),
        VirtioGPU.ControlHeader(type: 0x0207, flags: 2, fence: 99, context: 4, ringIndex: 9),
        VirtioGPU.ControlHeader(type: 0x0207, flags: 1, fence: UInt64.max, context: 0, ringIndex: 255),
    ]

    private static let payloads: [[UInt8]] = [
        [],
        [0x0A, 0x0B, 0x0C, 0x0D],
        (0..<16).map { UInt8($0 + 1) },
    ]

    @Test("the reply header is 24 bytes and the reply writes the same bytes as the old builder for every type, request and payload")
    func matchesLegacyBytes() {
        let ram = GPURAM()
        let gpu = try! VirtioGPU(width: 64, height: 64, memory: ram.memory)
        for type in Self.types {
            for request in Self.requests {
                for payload in Self.payloads {
                    let expected = Self.legacyReply(type: type, payload: payload, to: request)
                    let reply = gpu.reply(type: type, payload: payload, to: request)
                    #expect(reply.header.bytes == Array(expected.prefix(ReplyHeader.size)),
                            "header for type \(type) request \(String(describing: request))")
                    #expect(reply.header.bytes + reply.payload == expected)
                }
            }
        }
    }

    @Test("the header value is 24 bytes whatever the request")
    func headerSize() {
        for request in Self.requests {
            let header = ReplyHeader(type: 0x1100, request: request)
            #expect(header.bytes.count == 24)
            header.withUnsafeBytes { #expect($0.count == 24) }
        }
        #expect(ReplyHeader.size == 24)
    }
}
