import Testing
@testable import SecantNAT

@Suite("Checksum and packet parsing")
struct ChecksumAndPacketsTests {

    // MARK: - RFC 1071 helper (test-local, independent of the package implementation)

    private func rfc1071Checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            let word = (UInt32(bytes[index]) << 8) | UInt32(bytes[index + 1])
            sum += word
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }

    // MARK: - Checksum

    @Test("RFC 1071 example bytes produce 0x220d")
    func rfc1071Example() {
        let bytes: [UInt8] = [0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7]
        let result = internetChecksum(bytes[...])
        #expect(result == 0x220d)
    }

    @Test("Odd length is padded with zero")
    func oddLength() {
        // Same as the example but with an extra final byte 0x01; the odd byte is padded with 0x00.
        let bytes: [UInt8] = [0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7, 0x01]
        let expected = rfc1071Checksum(bytes)
        let result = internetChecksum(bytes[...])
        #expect(result == expected)
    }

    @Test("Checksum handles large and unaligned slices with an initial sum")
    func largeSlicesAndInitialSum() {
        let bytes = (0..<140_003).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ ($0 >> 8)) }
        for start in 0...3 {
            for length in [0, 1, 2, 1459, 1460, 65535, 140_000] {
                for initial: UInt32 in [0, 1, 0xffff, 0xffff_ffff] {
                    var sum = UInt64(initial)
                    var index = start
                    let end = start + length
                    while index + 1 < end {
                        sum += UInt64(bytes[index]) << 8 | UInt64(bytes[index + 1])
                        index += 2
                    }
                    if index < end { sum += UInt64(bytes[index]) << 8 }
                    while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
                    #expect(internetChecksum(bytes[start..<end], initial: initial) == ~UInt16(sum))
                }
            }
        }
    }

    @Test("Buffer with its own checksum inserted sums to zero")
    func selfChecksumSumsToZero() {
        // Build a minimal IPv4 header with checksum field zeroed, compute checksum, insert it,
        // then verify the checksum over the whole header is 0xFFFF (ones' complement zero).
        var header: [UInt8] = [
            0x45, 0x00,             // version/IHL, TOS
            0x00, 0x1c,             // total length 28
            0x1c, 0x46,             // identification
            0x40, 0x00,             // flags/fragment offset (DF)
            0x40, 0x11,             // TTL 64, protocol UDP (17)
            0x00, 0x00,             // header checksum (to be filled)
            0x0a, 0x00, 0x02, 0x0f, // source 10.0.2.15
            0x0a, 0x00, 0x02, 0x02  // destination 10.0.2.2
        ]
        let checksum = internetChecksum(header[...])
        header[10] = UInt8(checksum >> 8)
        header[11] = UInt8(checksum & 0xFF)
        let verification = internetChecksum(header[...])
        #expect(verification == 0)
    }

    // MARK: - Ethernet parser rejection

    @Test("13-byte frame is rejected")
    func shortFrame() {
        let frame = [UInt8](repeating: 0, count: 13)
        let parsed = EthernetHeader(frame: frame[...])
        #expect(parsed == nil)
    }

    // MARK: - IPv4 parser rejection

    @Test("IPv4 version 6 is rejected")
    func ipv6VersionRejected() {
        let frame = makeIPv4Frame(versionIHL: 0x65)
        let eth = EthernetHeader(frame: frame[...])
        #expect(eth != nil)
        let ip = IPv4Header(packet: frame[14...])
        #expect(ip == nil)
    }

    @Test("IHL 4 is rejected")
    func ihlTooSmall() {
        let frame = makeIPv4Frame(versionIHL: 0x44)
        let ip = IPv4Header(packet: frame[14...])
        #expect(ip == nil)
    }

    @Test("totalLength larger than the frame is rejected")
    func totalLengthBeyondFrame() {
        // totalLength says 60 bytes but only 20 bytes of IPv4 are present.
        var frame = makeIPv4Frame()
        frame[16] = 0x00
        frame[17] = 0x3c // 60
        // Recompute checksum so the failure is due to totalLength, not checksum.
        frame[24] = 0
        frame[25] = 0
        let csum = rfc1071Checksum(Array(frame[14..<34]))
        frame[24] = UInt8(csum >> 8)
        frame[25] = UInt8(csum & 0xFF)
        let ip = IPv4Header(packet: frame[14...])
        #expect(ip == nil)
    }

    @Test("Corrupted header checksum is rejected")
    func corruptedChecksum() {
        var frame = makeIPv4Frame()
        frame[24] ^= 0xFF
        let ip = IPv4Header(packet: frame[14...])
        #expect(ip == nil)
    }

    @Test("IHL 6 (options) is accepted and payload is read after options")
    func ihlWithOptions() {
        // IHL 6 means 24-byte header. Build a UDP packet with 4 bytes of options.
        let options: [UInt8] = [0x00, 0x00, 0x00, 0x00] // NOP padding
        let udpPayload: [UInt8] = [0xde, 0xad, 0xbe, 0xef]
        let udpHeader: [UInt8] = [
            0x00, 0x44, // source port 68
            0x00, 0x43, // destination port 67
            0x00, 0x0c, // length 12
            0x00, 0x00  // checksum (not validated by parser)
        ]
        let ipPayload = options + udpHeader + udpPayload
        let totalLength = 20 + ipPayload.count
        let ipHeader: [UInt8] = [
            0x46, 0x00, // version 4, IHL 6
            UInt8(totalLength >> 8), UInt8(totalLength & 0xFF),
            0x00, 0x01, // identification
            0x00, 0x00, // flags/fragment
            0x40, 0x11, // TTL 64, UDP
            0x00, 0x00, // checksum
            0x0a, 0x00, 0x02, 0x0f, // 10.0.2.15
            0x0a, 0x00, 0x02, 0x02  // 10.0.2.2
        ]
        // IHL 6 header is 24 bytes: 20 base + 4 options already in ipPayload conceptually,
        // but we must put options inside the IP header region.
        var fullIP = Array(ipHeader.prefix(20)) + options
        // Fix IHL in the assembled header (already 0x46)
        fullIP[2] = UInt8(totalLength >> 8)
        fullIP[3] = UInt8(totalLength & 0xFF)
        // Recompute checksum over 24-byte header
        fullIP[10] = 0
        fullIP[11] = 0
        let csum = rfc1071Checksum(Array(fullIP[0..<24]))
        fullIP[10] = UInt8(csum >> 8)
        fullIP[11] = UInt8(csum & 0xFF)
        let fullPacket = fullIP + udpHeader + udpPayload

        let ip = IPv4Header(packet: fullPacket[...])
        #expect(ip != nil)
        #expect(ip?.ihl == 6)
        #expect(ip?.headerLength == 24)
        #expect(ip?.protocolNumber == 17)
        let payloadStart = 24
        let payload = Array(fullPacket[payloadStart...])
        #expect(payload == udpHeader + udpPayload)
    }

    // MARK: - Helpers

    /// Builds a minimal 34-byte Ethernet + IPv4 frame with a valid header checksum.
    private func makeIPv4Frame(versionIHL: UInt8 = 0x45) -> [UInt8] {
        var frame: [UInt8] = [
            // Ethernet header (14 bytes)
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // dst
            0x52, 0x55, 0x0a, 0x00, 0x02, 0x0f, // src
            0x08, 0x00,                         // IPv4
            // IPv4 header (20 bytes)
            versionIHL, 0x00,                   // version/IHL, TOS
            0x00, 0x14,                         // total length 20
            0x00, 0x01,                         // identification
            0x00, 0x00,                         // flags/fragment
            0x40, 0x11,                         // TTL 64, UDP
            0x00, 0x00,                         // checksum
            0x0a, 0x00, 0x02, 0x0f,             // source 10.0.2.15
            0x0a, 0x00, 0x02, 0x02              // destination 10.0.2.2
        ]
        let csum = rfc1071Checksum(Array(frame[14..<34]))
        frame[24] = UInt8(csum >> 8)
        frame[25] = UInt8(csum & 0xFF)
        return frame
    }
}
