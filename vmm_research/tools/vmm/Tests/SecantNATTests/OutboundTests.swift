import Foundation
import Testing
@testable import SecantNAT

// MARK: - Test helpers

private let guestMAC = MACAddress([0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01])!
private let gatewayMAC = MACAddress([0x52, 0x55, 0x0a, 0x00, 0x02, 0x02])!
private let guestIP = IPv4Address(10, 0, 2, 15)
private let gatewayIP = IPv4Address(10, 0, 2, 2)
private let dnsVisibleIP = IPv4Address(10, 0, 2, 3)

/// RFC 1071 Internet checksum helper for test verification.
private func rfc1071(_ bytes: [UInt8]) -> UInt16 {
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
        sum = (sum & 0xffff) + (sum >> 16)
    }
    return ~UInt16(truncatingIfNeeded: sum)
}

private func udpChecksumIsValid(datagram: [UInt8], source: IPv4Address, destination: IPv4Address) -> Bool {
    var pseudoHeader: [UInt8] = []
    pseudoHeader.append(contentsOf: source.bytes)
    pseudoHeader.append(contentsOf: destination.bytes)
    pseudoHeader.append(0)
    pseudoHeader.append(17)
    let length = UInt16(datagram.count)
    pseudoHeader.append(UInt8((length >> 8) & 0xff))
    pseudoHeader.append(UInt8(length & 0xff))
    var checksummed = pseudoHeader
    checksummed.append(contentsOf: datagram)
    return rfc1071(checksummed) == 0
}

private func makeARPRequest(
    senderMAC: MACAddress = guestMAC,
    senderIP: IPv4Address = guestIP,
    targetIP: IPv4Address = gatewayIP
) -> [UInt8] {
    var arp: [UInt8] = []
    arp.append(contentsOf: [0x00, 0x01]) // hardware type: Ethernet
    arp.append(contentsOf: [0x08, 0x00]) // protocol type: IPv4
    arp.append(6) // hardware length
    arp.append(4) // protocol length
    arp.append(contentsOf: [0x00, 0x01]) // operation: request
    arp.append(contentsOf: senderMAC.bytes)
    arp.append(contentsOf: senderIP.bytes)
    arp.append(contentsOf: [0, 0, 0, 0, 0, 0]) // target MAC
    arp.append(contentsOf: targetIP.bytes)
    return buildEthernet(destination: .broadcast, source: senderMAC, etherType: 0x0806, payload: arp)
}

private func makeGuestUDPFrame(
    sourcePort: UInt16,
    destinationIP: IPv4Address,
    destinationPort: UInt16,
    payload: [UInt8],
    sourceIP: IPv4Address = guestIP,
    sourceMAC: MACAddress = guestMAC,
    destinationMAC: MACAddress = gatewayMAC
) -> [UInt8] {
    let udp = buildUDP(
        source: sourceIP,
        sourcePort: sourcePort,
        destination: destinationIP,
        destinationPort: destinationPort,
        payload: payload
    )
    let ip = buildIPv4(
        source: sourceIP,
        destination: destinationIP,
        protocolNumber: 17,
        identification: 1,
        payload: udp
    )
    return buildEthernet(destination: destinationMAC, source: sourceMAC, etherType: 0x0800, payload: ip)
}

private func makeGuestICMPEchoFrame(
    destination: IPv4Address,
    identifier: UInt16,
    sequence: UInt16,
    data: [UInt8],
    sourceIP: IPv4Address = guestIP,
    sourceMAC: MACAddress = guestMAC
) -> [UInt8] {
    var icmp: [UInt8] = [UInt8](repeating: 0, count: 8 + data.count)
    icmp[0] = 8 // echo request
    icmp[1] = 0
    icmp[2] = 0
    icmp[3] = 0
    icmp[4] = UInt8((identifier >> 8) & 0xff)
    icmp[5] = UInt8(identifier & 0xff)
    icmp[6] = UInt8((sequence >> 8) & 0xff)
    icmp[7] = UInt8(sequence & 0xff)
    for (offset, byte) in data.enumerated() {
        icmp[8 + offset] = byte
    }
    let checksum = rfc1071(icmp)
    icmp[2] = UInt8((checksum >> 8) & 0xff)
    icmp[3] = UInt8(checksum & 0xff)

    let ip = buildIPv4(
        source: sourceIP,
        destination: destination,
        protocolNumber: 1,
        identification: 2,
        payload: icmp
    )
    return buildEthernet(destination: gatewayMAC, source: sourceMAC, etherType: 0x0800, payload: ip)
}

private final class OutboundCollector: @unchecked Sendable {
    var items: [NATOutbound] = []
}

private func makeCoreWithLearnedGuest(dnsServers: [IPv4Address] = []) -> (NATCore, OutboundCollector) {
    let core = NATCore(dnsServers: dnsServers)
    let collector = OutboundCollector()
    core.onOutbound = { outbound in
        collector.items.append(outbound)
    }
    _ = core.handleGuestFrame(makeARPRequest())
    collector.items.removeAll()
    return (core, collector)
}

// MARK: - Tests

@Suite struct OutboundTests {

    @Test func udpToDNSWithConfiguredServerProducesOutbound() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [IPv4Address(1, 1, 1, 1)])
        let payload: [UInt8] = [0x01, 0x02, 0x03]
        let frame = makeGuestUDPFrame(
            sourcePort: 5000,
            destinationIP: dnsVisibleIP,
            destinationPort: 53,
            payload: payload
        )

        let responses = core.handleGuestFrame(frame)

        #expect(responses.isEmpty)
        #expect(collector.items.count == 1)
        let expectedKey = UDPFlowKey(guestPort: 5000, visibleAddress: dnsVisibleIP, visiblePort: 53)
        #expect(collector.items[0] == .udp(expectedKey, address: IPv4Address(1, 1, 1, 1), port: 53, payload: payload))
    }

    @Test func udpToDNSWithNoServersIsDropped() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let frame = makeGuestUDPFrame(
            sourcePort: 5000,
            destinationIP: dnsVisibleIP,
            destinationPort: 53,
            payload: [0x01]
        )
        let droppedBefore = core.droppedFrames

        _ = core.handleGuestFrame(frame)

        #expect(collector.items.isEmpty)
        #expect(core.droppedFrames == droppedBefore + 1)
    }

    @Test func udpToGatewayLoopsBackToHostLoopback() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let payload: [UInt8] = [0xaa, 0xbb]
        let frame = makeGuestUDPFrame(
            sourcePort: 1234,
            destinationIP: gatewayIP,
            destinationPort: 9999,
            payload: payload
        )

        _ = core.handleGuestFrame(frame)

        #expect(collector.items.count == 1)
        let expectedKey = UDPFlowKey(guestPort: 1234, visibleAddress: gatewayIP, visiblePort: 9999)
        #expect(collector.items[0] == .udp(expectedKey, address: IPv4Address(127, 0, 0, 1), port: 9999, payload: payload))
    }

    @Test func udpToExternalAddressPreservesAddressAndPort() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let external = IPv4Address(93, 184, 216, 34)
        let payload: [UInt8] = [0x10, 0x20]
        let frame = makeGuestUDPFrame(
            sourcePort: 4000,
            destinationIP: external,
            destinationPort: 123,
            payload: payload
        )

        _ = core.handleGuestFrame(frame)

        let expectedKey = UDPFlowKey(guestPort: 4000, visibleAddress: external, visiblePort: 123)
        #expect(collector.items == [.udp(expectedKey, address: external, port: 123, payload: payload)])
    }

    @Test func udpToOtherInternalAddressIsDropped() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let frame = makeGuestUDPFrame(
            sourcePort: 4001,
            destinationIP: IPv4Address(10, 0, 2, 77),
            destinationPort: 80,
            payload: [0x01]
        )
        let droppedBefore = core.droppedFrames

        _ = core.handleGuestFrame(frame)

        #expect(collector.items.isEmpty)
        #expect(core.droppedFrames == droppedBefore + 1)
    }

    @Test func udpToBroadcastIsDropped() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let frame = makeGuestUDPFrame(
            sourcePort: 4002,
            destinationIP: IPv4Address(255, 255, 255, 255),
            destinationPort: 1234,
            payload: [0x01]
        )
        let droppedBefore = core.droppedFrames

        _ = core.handleGuestFrame(frame)

        #expect(collector.items.isEmpty)
        #expect(core.droppedFrames == droppedBefore + 1)
    }

    @Test func icmpEchoToExternalProducesOutboundAndNoFrames() {
        let (core, collector) = makeCoreWithLearnedGuest(dnsServers: [])
        let data: [UInt8] = [1, 2, 3, 4]
        let frame = makeGuestICMPEchoFrame(
            destination: IPv4Address(8, 8, 8, 8),
            identifier: 0x1234,
            sequence: 0x0001,
            data: data
        )

        let responses = core.handleGuestFrame(frame)

        #expect(responses.isEmpty)
        #expect(collector.items.count == 1)
        #expect(collector.items[0] == .icmpEcho(
            visibleAddress: IPv4Address(8, 8, 8, 8),
            address: IPv4Address(8, 8, 8, 8),
            identifier: 0x1234,
            sequence: 0x0001,
            data: data
        ))
    }

    @Test func deliverUDPBuildsValidFrameToGuest() {
        let (core, _) = makeCoreWithLearnedGuest(dnsServers: [IPv4Address(1, 1, 1, 1)])
        let key = UDPFlowKey(guestPort: 5000, visibleAddress: dnsVisibleIP, visiblePort: 53)
        let payload: [UInt8] = [0xde, 0xad, 0xbe, 0xef]

        guard let frame = core.deliverUDP(key, payload: payload) else {
            Issue.record("Expected a delivered UDP frame")
            return
        }

        guard let ethernet = EthernetHeader(frame: frame) else {
            Issue.record("Expected a valid Ethernet header")
            return
        }
        #expect(ethernet.destination == guestMAC)
        #expect(ethernet.source == gatewayMAC)
        #expect(ethernet.etherType == 0x0800)

        let ipBytes = Array(frame[EthernetHeader.size...])
        guard let ip = IPv4Header(packet: ipBytes) else {
            Issue.record("Expected a valid IPv4 header")
            return
        }
        #expect(ip.source == dnsVisibleIP)
        #expect(ip.destination == guestIP)
        #expect(ip.protocolNumber == 17)

        let ipHeaderLength = Int(ip.ihl) * 4
        let ipHeaderBytes = Array(frame[EthernetHeader.size..<(EthernetHeader.size + ipHeaderLength)])
        #expect(rfc1071(ipHeaderBytes) == 0)

        let udpOffset = EthernetHeader.size + ipHeaderLength
        let udpBytes = Array(frame[udpOffset...])
        guard let udp = UDPHeader(datagram: udpBytes) else {
            Issue.record("Expected a valid UDP header")
            return
        }
        #expect(udp.sourcePort == 53)
        #expect(udp.destinationPort == 5000)
        #expect(Int(udp.length) == UDPHeader.size + payload.count)

        let udpDatagram = Array(udpBytes.prefix(Int(udp.length)))
        #expect(Array(udpDatagram[UDPHeader.size...]) == payload)
        #expect(udpChecksumIsValid(datagram: udpDatagram, source: dnsVisibleIP, destination: guestIP))
    }

    @Test func deliverUDPBeforeGuestMACIsKnownReturnsNil() {
        let core = NATCore(dnsServers: [IPv4Address(1, 1, 1, 1)])
        let key = UDPFlowKey(guestPort: 5000, visibleAddress: dnsVisibleIP, visiblePort: 53)

        let frame = core.deliverUDP(key, payload: [0x01])

        #expect(frame == nil)
    }

    @Test func deliverEchoReplyBuildsValidTypeZeroFrame() {
        let (core, _) = makeCoreWithLearnedGuest(dnsServers: [])
        let data: [UInt8] = [10, 20, 30, 40]

        guard let frame = core.deliverEchoReply(
            from: IPv4Address(8, 8, 8, 8),
            identifier: 0xBEEF,
            sequence: 7,
            data: data
        ) else {
            Issue.record("Expected an echo reply frame")
            return
        }

        guard let ethernet = EthernetHeader(frame: frame) else {
            Issue.record("Expected a valid Ethernet header")
            return
        }
        #expect(ethernet.destination == guestMAC)
        #expect(ethernet.source == gatewayMAC)
        #expect(ethernet.etherType == 0x0800)

        let ipBytes = Array(frame[EthernetHeader.size...])
        guard let ip = IPv4Header(packet: ipBytes) else {
            Issue.record("Expected a valid IPv4 header")
            return
        }
        #expect(ip.source == IPv4Address(8, 8, 8, 8))
        #expect(ip.destination == guestIP)
        #expect(ip.protocolNumber == 1)

        let ipHeaderLength = Int(ip.ihl) * 4
        let ipHeaderBytes = Array(frame[EthernetHeader.size..<(EthernetHeader.size + ipHeaderLength)])
        #expect(rfc1071(ipHeaderBytes) == 0)

        let icmpOffset = EthernetHeader.size + ipHeaderLength
        let icmpBytes = Array(frame[icmpOffset...])
        #expect(icmpBytes.count == 8 + data.count)
        #expect(icmpBytes[0] == 0) // type: echo reply
        #expect(icmpBytes[1] == 0) // code

        let identifier = (UInt16(icmpBytes[4]) << 8) | UInt16(icmpBytes[5])
        let sequence = (UInt16(icmpBytes[6]) << 8) | UInt16(icmpBytes[7])
        #expect(identifier == 0xBEEF)
        #expect(sequence == 7)
        #expect(Array(icmpBytes[8...]) == data)
        #expect(rfc1071(icmpBytes) == 0)
    }
}
