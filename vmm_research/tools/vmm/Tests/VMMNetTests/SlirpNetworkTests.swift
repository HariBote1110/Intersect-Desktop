import Foundation
import Testing

@testable import VMMNet

/// Frames are built byte by byte here, so a bug in the network layer cannot
/// hide behind a shared encoder: the test speaks the wire formats itself
/// (Ethernet II, RFC 826 ARP, RFC 791 IPv4, RFC 768 UDP, RFC 2131 DHCP).

// MARK: - Byte helpers

private func be16(_ value: UInt16) -> [UInt8] {
    [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
}

private func be32(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32(3 - $0))) }
}

private func read16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
}

private func read32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[offset + $1]) }
}

/// The ones-complement checksum of RFC 1071 over big-endian 16-bit words.
private func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
    var sum: UInt32 = 0
    var index = 0
    while index + 1 < bytes.count {
        sum += UInt32(read16(bytes, at: index))
        index += 2
    }
    if index < bytes.count {
        sum += UInt32(bytes[index]) << 8
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xFFFF) + (sum >> 16)
    }
    return ~UInt16(truncatingIfNeeded: sum)
}

private let guestMAC: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
private let broadcastMAC: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
private let guestIP: [UInt8] = [10, 0, 2, 15]
private let hostIP: [UInt8] = [10, 0, 2, 2]
private let dnsIP: [UInt8] = [10, 0, 2, 3]

// MARK: - Ethernet

private func ethernetFrame(destination: [UInt8], source: [UInt8],
                           etherType: UInt16, payload: [UInt8]) -> [UInt8] {
    destination + source + be16(etherType) + payload
}

// MARK: - ARP (RFC 826)

/// An ARP request: who has `targetIP`? Tell `senderIP` at `senderMAC`.
private func arpRequest(senderMAC: [UInt8], senderIP: [UInt8],
                        targetIP: [UInt8]) -> [UInt8] {
    var arp: [UInt8] = []
    arp += be16(1)          // hardware type: Ethernet
    arp += be16(0x0800)     // protocol type: IPv4
    arp += [6, 4]           // hardware / protocol address lengths
    arp += be16(1)          // opcode: request
    arp += senderMAC
    arp += senderIP
    arp += [0, 0, 0, 0, 0, 0]   // target hardware address: unknown
    arp += targetIP
    return ethernetFrame(destination: broadcastMAC, source: senderMAC,
                         etherType: 0x0806, payload: arp)
}

/// True when the frame is an ARP reply saying `senderIP` is at some MAC and
/// it is addressed to `targetIP` / `targetMAC`.
private func isARPReply(_ frame: [UInt8], senderIP: [UInt8],
                        targetIP: [UInt8], targetMAC: [UInt8]) -> Bool {
    guard frame.count >= 42, read16(frame, at: 12) == 0x0806 else { return false }
    let arp = 14
    guard read16(frame, at: arp) == 1, read16(frame, at: arp + 2) == 0x0800,
          frame[arp + 4] == 6, frame[arp + 5] == 4,
          read16(frame, at: arp + 6) == 2 else { return false }
    return Array(frame[(arp + 8)..<(arp + 14)]) != broadcastMAC
        && Array(frame[(arp + 14)..<(arp + 18)]) == senderIP
        && Array(frame[(arp + 18)..<(arp + 24)]) == targetMAC
        && Array(frame[(arp + 24)..<(arp + 28)]) == targetIP
}

// MARK: - IPv4 (RFC 791)

/// A 20-byte IPv4 header (no options) with its checksum filled in.
private func ipv4Header(source: [UInt8], destination: [UInt8],
                        protocolNumber: UInt8, payloadLength: Int,
                        identification: UInt16 = 0x1234) -> [UInt8] {
    var header: [UInt8] = []
    header += [0x45, 0x00]                      // version/IHL, DSCP/ECN
    header += be16(UInt16(20 + payloadLength))  // total length
    header += be16(identification)
    header += be16(0)                           // flags/fragment offset
    header += [64, protocolNumber]              // TTL, protocol
    header += [0, 0]                            // checksum: filled below
    header += source
    header += destination
    let checksum = internetChecksum(header)
    header[10] = UInt8(checksum >> 8)
    header[11] = UInt8(truncatingIfNeeded: checksum)
    return header
}

// MARK: - UDP (RFC 768)

/// A UDP datagram with the checksum over the IPv4 pseudo-header.
private func udpDatagram(sourceIP: [UInt8], destinationIP: [UInt8],
                         sourcePort: UInt16, destinationPort: UInt16,
                         payload: [UInt8]) -> [UInt8] {
    let length = UInt16(8 + payload.count)
    var datagram: [UInt8] = []
    datagram += be16(sourcePort)
    datagram += be16(destinationPort)
    datagram += be16(length)
    datagram += [0, 0]      // checksum: filled below
    datagram += payload

    var pseudo: [UInt8] = []
    pseudo += sourceIP
    pseudo += destinationIP
    pseudo += [0, 17]       // zero, protocol: UDP
    pseudo += be16(length)
    pseudo += datagram
    var checksum = internetChecksum(pseudo)
    if checksum == 0 { checksum = 0xFFFF }   // RFC 768: a computed zero is sent as all ones
    datagram[6] = UInt8(checksum >> 8)
    datagram[7] = UInt8(truncatingIfNeeded: checksum)
    return datagram
}

// MARK: - DHCP (RFC 2131)

/// The DHCP magic cookie (RFC 2131 §3, table 1).
private let dhcpMagicCookie: [UInt8] = [99, 130, 83, 99]

/// A DHCPDISCOVER: BOOTP request, broadcast, with a fixed xid, the guest MAC
/// in chaddr, message type 1 and a parameter request list. The payload is
/// padded to 300 bytes, the smallest BOOTP payload a server must accept.
private func dhcpDiscover(xid: UInt32) -> [UInt8] {
    var bootp: [UInt8] = []
    bootp += [1, 1, 6, 0]               // op: request, htype: Ethernet, hlen, hops
    bootp += be32(xid)
    bootp += be16(0)                    // secs
    bootp += be16(0x8000)               // flags: broadcast reply
    bootp += [0, 0, 0, 0]               // ciaddr
    bootp += [0, 0, 0, 0]               // yiaddr
    bootp += [0, 0, 0, 0]               // siaddr
    bootp += [0, 0, 0, 0]               // giaddr
    bootp += guestMAC                   // chaddr...
    bootp += [UInt8](repeating: 0, count: 10)
    bootp += [UInt8](repeating: 0, count: 64)    // sname
    bootp += [UInt8](repeating: 0, count: 128)   // file
    bootp += dhcpMagicCookie
    bootp += [53, 1, 1]                 // option: DHCP message type = DISCOVER
    bootp += [55, 4, 1, 3, 6, 15]       // option: parameter request list
    bootp += [255]                      // end
    bootp += [UInt8](repeating: 0, count: 300 - bootp.count)
    return bootp
}

/// A DHCPDISCOVER frame ready for the wire: Ethernet broadcast, IPv4
/// 0.0.0.0 -> 255.255.255.255, UDP 68 -> 67.
private func dhcpDiscoverFrame(xid: UInt32) -> [UInt8] {
    let udp = udpDatagram(sourceIP: [0, 0, 0, 0], destinationIP: [255, 255, 255, 255],
                          sourcePort: 68, destinationPort: 67, payload: dhcpDiscover(xid: xid))
    let ip = ipv4Header(source: [0, 0, 0, 0], destination: [255, 255, 255, 255],
                        protocolNumber: 17, payloadLength: udp.count)
    return ethernetFrame(destination: broadcastMAC, source: guestMAC,
                         etherType: 0x0800, payload: ip + udp)
}

/// The BOOTP payload of a DHCP reply from the server port, or nil when the
/// frame is not one.
private func dhcpReplyPayload(_ frame: [UInt8]) -> [UInt8]? {
    guard frame.count >= 14 + 20 + 8 + 240, read16(frame, at: 12) == 0x0800 else { return nil }
    let ip = 14
    guard frame[ip] >> 4 == 4, frame[ip + 9] == 17 else { return nil }
    let headerLength = Int(frame[ip] & 0x0F) * 4
    let udp = ip + headerLength
    guard read16(frame, at: udp) == 67, read16(frame, at: udp + 2) == 68 else { return nil }
    let payload = udp + 8
    guard frame[payload] == 2 else { return nil }   // op: BOOTREPLY
    return Array(frame[payload...])
}

/// One DHCP option's value, or nil when it is absent.
private func dhcpOption(_ payload: [UInt8], code: UInt8) -> [UInt8]? {
    guard payload.count > 240, Array(payload[236..<240]) == dhcpMagicCookie else { return nil }
    var index = 240
    while index < payload.count {
        let option = payload[index]
        if option == 255 { return nil }
        if option == 0 { index += 1; continue }
        guard index + 1 < payload.count else { return nil }
        let length = Int(payload[index + 1])
        guard index + 2 + length <= payload.count else { return nil }
        if option == code {
            return Array(payload[(index + 2)..<(index + 2 + length)])
        }
        index += 2 + length
    }
    return nil
}

// MARK: - Collector and waiting

/// Frames land here from the slirp thread; the test polls the array.
private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [[UInt8]] = []

    func add(_ frame: [UInt8]) {
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    var snapshot: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

/// Polls `condition` for up to `timeout` seconds, 10 ms at a time.
private func waitUntil(timeout: Double = 2.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

// MARK: - Tests

@Suite("SlirpNetwork")
struct SlirpNetworkTests {
    @Test("ARP: a request for the virtual host is answered within 2 s")
    func arpReply() throws {
        let collector = FrameCollector()
        let network = try SlirpNetwork(onFrame: { collector.add($0) })
        defer { network.stop() }

        network.send(frame: arpRequest(senderMAC: guestMAC, senderIP: guestIP, targetIP: hostIP))

        let answered = waitUntil {
            collector.snapshot.contains {
                isARPReply($0, senderIP: hostIP, targetIP: guestIP, targetMAC: guestMAC)
            }
        }
        #expect(answered, "no ARP reply naming 10.0.2.2 arrived within 2 s")
    }

    @Test("DHCP: a DISCOVER is offered 10.0.2.15 with the QEMU defaults")
    func dhcpOffer() throws {
        let collector = FrameCollector()
        let network = try SlirpNetwork(onFrame: { collector.add($0) })
        defer { network.stop() }

        let xid: UInt32 = 0x5149_4E43   // fixed transaction ID
        network.send(frame: dhcpDiscoverFrame(xid: xid))

        var offer: [UInt8]?
        let answered = waitUntil {
            for frame in collector.snapshot {
                if let payload = dhcpReplyPayload(frame), read32(payload, at: 4) == xid,
                   dhcpOption(payload, code: 53) == [2] {   // DHCPOFFER
                    offer = payload
                    return true
                }
            }
            return false
        }
        #expect(answered, "no DHCPOFFER with our xid arrived within 2 s")
        let payload = try #require(offer)
        #expect(Array(payload[16..<20]) == guestIP, "yiaddr must be 10.0.2.15")
        #expect(dhcpOption(payload, code: 54) == hostIP, "server identifier must be 10.0.2.2")
        #expect(dhcpOption(payload, code: 3) == hostIP, "router option must be 10.0.2.2")
        #expect(dhcpOption(payload, code: 6) == dnsIP, "DNS option must be 10.0.2.3")
    }

    @Test("UDP: a datagram that opens a new flow does not crash the stack, which still answers")
    func newUDPFlow() throws {
        let collector = FrameCollector()
        let network = try SlirpNetwork(onFrame: { collector.add($0) })
        defer { network.stop() }

        // libslirp opens a host socket for every new UDP flow (udp_attach) and
        // then registers it for polling through its callbacks. The callbacks
        // are read from the config version, so a stack that never sets them
        // jumps through a null pointer on the first such flow.
        let destination: [UInt8] = [192, 0, 2, 1]   // TEST-NET-1: no real host
        let udp = udpDatagram(sourceIP: guestIP, destinationIP: destination,
                              sourcePort: 40000, destinationPort: 9,
                              payload: [0x4E, 0x43, 0x4D])
        let ip = ipv4Header(source: guestIP, destination: destination,
                            protocolNumber: 17, payloadLength: udp.count)
        network.send(frame: ethernetFrame(destination: broadcastMAC, source: guestMAC,
                                          etherType: 0x0800, payload: ip + udp))

        // The slirp thread is still alive if it answers an ARP request after the datagram.
        network.send(frame: arpRequest(senderMAC: guestMAC, senderIP: guestIP, targetIP: hostIP))
        let answered = waitUntil {
            collector.snapshot.contains {
                isARPReply($0, senderIP: hostIP, targetIP: guestIP, targetMAC: guestMAC)
            }
        }
        #expect(answered, "no ARP reply arrived after a UDP flow was opened")
    }

    @Test("Shutdown: stop() twice is safe and send() after stop is ignored")
    func shutdownIsSafe() throws {
        let collector = FrameCollector()
        let network = try SlirpNetwork(onFrame: { collector.add($0) })

        network.stop()
        network.stop()

        // A frame handed over after the shutdown must be dropped quietly:
        // no crash, and nothing new reaches the guest side.
        network.send(frame: arpRequest(senderMAC: guestMAC, senderIP: guestIP, targetIP: hostIP))
        let quiet = waitUntil(timeout: 0.1) { !collector.snapshot.isEmpty }
        #expect(!quiet, "a frame sent after stop() must not produce a reply")
    }
}