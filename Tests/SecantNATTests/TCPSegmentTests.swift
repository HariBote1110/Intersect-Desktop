// Tests/SecantNATTests/TCPSegmentTests.swift

@testable import SecantNAT

import Testing

@Suite("TCPSegment")
struct TCPSegmentTests {
    private let source = IPv4Address(10, 0, 2, 15)
    private let destination = IPv4Address(10, 0, 2, 2)

    /// RFC 1071 internet checksum over `bytes`.
    private func checksum1071(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = bytes.startIndex
        let end = bytes.endIndex
        while index + 1 < end {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
            if sum > 0xFFFF {
                sum = (sum & 0xFFFF) + (sum >> 16)
            }
        }
        if index < end {
            // Odd final byte: padded on the right with a zero.
            sum += UInt32(bytes[index]) << 8
            if sum > 0xFFFF {
                sum = (sum & 0xFFFF) + (sum >> 16)
            }
        }
        while sum > 0xFFFF {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum)
    }

    /// Checksum of a TCP segment (checksum field zeroed) including its IPv4 pseudo header.
    private func tcpChecksum(source: IPv4Address, destination: IPv4Address, segment: [UInt8]) -> UInt16 {
        var pseudo: [UInt8] = []
        pseudo.reserveCapacity(segment.count + 12)
        pseudo.append(contentsOf: source.bytes)
        pseudo.append(contentsOf: destination.bytes)
        pseudo.append(0)
        pseudo.append(6) // TCP
        pseudo.append(UInt8((segment.count >> 8) & 0xff))
        pseudo.append(UInt8(segment.count & 0xff))
        pseudo.append(contentsOf: segment)
        return checksum1071(pseudo)
    }

    @Test func roundTripWithMSSAndWindowScale() throws {
        var original = TCPSegment(
            sourcePort: 49152,
            destinationPort: 443,
            sequence: 0x1000_0000,
            acknowledgement: 0x2000_0000,
            flags: TCPFlags(rawValue: 0x12),
            window: 65535,
            mss: 1460,
            windowScale: 7,
            payload: [UInt8](repeating: 0xab, count: 123)
        )
        let serialised = original.serialise(source: source, destination: destination)
        let parsed = try #require(
            TCPSegment(bytes: serialised[...], source: source, destination: destination)
        )
        #expect(parsed == original)
    }

    @Test func corruptByteFailsChecksum() {
        var original = TCPSegment(
            sourcePort: 49152,
            destinationPort: 443,
            sequence: 0x1000_0000,
            acknowledgement: 0,
            flags: .syn,
            window: 65535,
            mss: 1460,
            windowScale: nil,
            payload: [1, 2, 3]
        )
        let serialised = original.serialise(source: source, destination: destination)
        var corrupt = serialised
        corrupt[20] ^= 0xff
        #expect(
            TCPSegment(bytes: corrupt[...], source: source, destination: destination) == nil
        )
    }

    @Test func dataOffsetFourReturnsNil() {
        var raw = [UInt8](repeating: 0, count: 20)
        raw[0] = 0x00
        raw[1] = 0x01
        raw[2] = 0x00
        raw[3] = 0x50
        raw[12] = 0x40 // data offset 4 (a 16-byte header, invalid)
        raw[13] = 0x10 // ACK
        raw[14] = 0xff
        raw[15] = 0xff
        let checksum = tcpChecksum(source: source, destination: destination, segment: raw)
        raw[16] = UInt8((checksum >> 8) & 0xff)
        raw[17] = UInt8(checksum & 0xff)
        #expect(
            TCPSegment(bytes: raw[...], source: source, destination: destination) == nil
        )
    }

    @Test func unknownOptionIsSkipped() throws {
        // 20-byte header + 4-byte MSS option + 10-byte unknown option
        // (kind 8, length 10) + 2 padding bytes = 36 bytes, data offset 9.
        var raw = [UInt8](repeating: 0, count: 36)
        raw[0] = 0x00
        raw[1] = 0x01
        raw[2] = 0x00
        raw[3] = 0x50
        raw[12] = 0x90 // data offset 9
        raw[13] = 0x02 // SYN
        raw[14] = 0xff
        raw[15] = 0xff
        // MSS option: kind 2, length 4, value 1460.
        raw[20] = 2
        raw[21] = 4
        raw[22] = 0x05
        raw[23] = 0xb4
        // Unknown option: kind 8, length 10, eight bytes of option data.
        raw[24] = 8
        raw[25] = 10
        raw[26..<34] = ArraySlice(repeating: 0x41, count: 8)
        let checksum = tcpChecksum(source: source, destination: destination, segment: raw)
        raw[16] = UInt8((checksum >> 8) & 0xff)
        raw[17] = UInt8(checksum & 0xff)
        let parsed = try #require(
            TCPSegment(bytes: raw[...], source: source, destination: destination)
        )
        #expect(parsed.mss == 1460)
        #expect(parsed.windowScale == nil)
        #expect(parsed.flags.contains(.syn))
        #expect(parsed.payload.isEmpty)
    }
}
