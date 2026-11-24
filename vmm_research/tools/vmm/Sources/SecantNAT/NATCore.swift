import Foundation

/// The pure, socket-free user-mode NAT core.
///
/// This type is not thread-safe; the caller serialises access.
public final class NATCore {
    private static let gatewayMAC = MACAddress([0x52, 0x55, 0x0a, 0x00, 0x02, 0x02])!
    private static let gatewayIP = IPv4Address(10, 0, 2, 2)
    private static let dnsIP = IPv4Address(10, 0, 2, 3)
    private static let guestIP = IPv4Address(10, 0, 2, 15)
    private static let broadcastIP = IPv4Address(255, 255, 255, 255)
    private static let networkMask: UInt32 = 0xffff_ff00
    private static let networkPrefix: UInt32 = IPv4Address(10, 0, 2, 0).value
    private static let multicastPrefix: UInt32 = 0xe000_0000
    private static let multicastMask: UInt32 = 0xf000_0000

    private var dhcpServer = DHCPServer()
    private var nextIdentification: UInt16 = 0
    private let dnsServers: [IPv4Address]

    public let tcp: TCPTable
    public var now: () -> Double = { ProcessInfo.processInfo.systemUptime }

    public private(set) var guestMAC: MACAddress?
    public private(set) var droppedFrames: Int = 0

    public var onOutbound: ((NATOutbound) -> Void)? {
        didSet {
            tcp.onHostAction = { [weak self] action in
                self?.onOutbound?(.tcp(action))
            }
        }
    }

    public init(dnsServers: [IPv4Address] = [], initialSequence: @escaping () -> UInt32 = { UInt32.random(in: .min ... .max) }) {
        self.dnsServers = dnsServers
        self.tcp = TCPTable(initialSequence: initialSequence)
        self.tcp.onHostAction = { [weak self] action in
            self?.onOutbound?(.tcp(action))
        }
    }

    public convenience init() {
        self.init(dnsServers: [])
    }

    /// Handles a single Ethernet frame from the guest and returns any frames to
    /// send back.
    public func handleGuestFrame(_ frame: [UInt8]) -> [[UInt8]] {
        guard let ethernet = EthernetHeader(frame: frame) else {
            droppedFrames += 1
            return []
        }

        guestMAC = ethernet.source

        switch ethernet.etherType {
        case 0x0806:
            return handleARP(frame: frame)
        case 0x0800:
            return handleIPv4(frame: frame)
        default:
            droppedFrames += 1
            return []
        }
    }

    /// Delivers a UDP payload received on the host side back to the guest.
    ///
    /// Returns the Ethernet frame to send to the guest, or `nil` when the guest
    /// MAC is unknown or the resulting IPv4 packet would exceed the MTU of 1500.
    public func deliverUDP(_ key: UDPFlowKey, payload: [UInt8]) -> [UInt8]? {
        guard let guestMAC = guestMAC else {
            return nil
        }

        let udpDatagram = buildUDP(
            source: key.visibleAddress,
            sourcePort: key.visiblePort,
            destination: Self.guestIP,
            destinationPort: key.guestPort,
            payload: payload
        )
        let ipPacket = buildIPv4(
            source: key.visibleAddress,
            destination: Self.guestIP,
            protocolNumber: 17,
            identification: allocateIdentification(),
            payload: udpDatagram
        )

        guard ipPacket.count <= 1500 else {
            return nil
        }

        let frame = buildEthernet(
            destination: guestMAC,
            source: Self.gatewayMAC,
            etherType: 0x0800,
            payload: ipPacket
        )
        return frame
    }

    /// Delivers an ICMP echo reply received on the host side back to the guest.
    ///
    /// Returns the Ethernet frame to send to the guest, or `nil` when the guest
    /// MAC is unknown.
    public func deliverEchoReply(from visibleAddress: IPv4Address, identifier: UInt16, sequence: UInt16, data: [UInt8]) -> [UInt8]? {
        guard let guestMAC = guestMAC else {
            return nil
        }

        var icmpPayload: [UInt8] = [UInt8](repeating: 0, count: 8 + data.count)
        // Type 0: echo reply, code 0.
        icmpPayload[0] = 0
        icmpPayload[1] = 0
        icmpPayload[2] = 0
        icmpPayload[3] = 0
        icmpPayload[4] = UInt8((identifier >> 8) & 0xff)
        icmpPayload[5] = UInt8(identifier & 0xff)
        icmpPayload[6] = UInt8((sequence >> 8) & 0xff)
        icmpPayload[7] = UInt8(sequence & 0xff)
        if !data.isEmpty {
            icmpPayload.replaceSubrange(8..<(8 + data.count), with: data)
        }

        let checksum = internetChecksum(icmpPayload[...])
        icmpPayload[2] = UInt8((checksum >> 8) & 0xff)
        icmpPayload[3] = UInt8(checksum & 0xff)

        let ipPacket = buildIPv4(
            source: visibleAddress,
            destination: Self.guestIP,
            protocolNumber: 1,
            identification: allocateIdentification(),
            payload: icmpPayload
        )
        let frame = buildEthernet(
            destination: guestMAC,
            source: Self.gatewayMAC,
            etherType: 0x0800,
            payload: ipPacket
        )
        return frame
    }

    /// Converts TCP segments from the table into Ethernet frames for the guest.
    public func tcpFrames(_ segments: [TCPSegment], key: TCPConnectionKey) -> [[UInt8]] {
        guard let guestMAC = guestMAC else {
            return []
        }
        var frames: [[UInt8]] = []
        frames.reserveCapacity(segments.count)
        for segment in segments {
            let tcpBytes = segment.serialise(source: key.visibleAddress, destination: Self.guestIP)
            let ipPacket = buildIPv4(
                source: key.visibleAddress,
                destination: Self.guestIP,
                protocolNumber: 6,
                identification: allocateIdentification(),
                payload: tcpBytes
            )
            guard ipPacket.count <= 1500 else {
                continue
            }
            let frame = buildEthernet(
                destination: guestMAC,
                source: Self.gatewayMAC,
                etherType: 0x0800,
                payload: ipPacket
            )
            frames.append(frame)
        }
        return frames
    }

    private func handleARP(frame: [UInt8]) -> [[UInt8]] {
        let payloadOffset = EthernetHeader.size
        guard frame.count >= payloadOffset + ARPPacket.size else {
            droppedFrames += 1
            return []
        }

        guard let arp = ARPPacket(packet: frame[payloadOffset...]) else {
            droppedFrames += 1
            return []
        }

        guard arp.operation == 1 else {
            droppedFrames += 1
            return []
        }

        let target = arp.targetIP
        let onNetwork = (target.value & Self.networkMask) == Self.networkPrefix
        if !onNetwork || target == Self.guestIP {
            // ARP for 10.0.2.15 or outside the network produces nothing.
            return []
        }

        var replyPayload: [UInt8] = []
        replyPayload.reserveCapacity(ARPPacket.size)
        // Hardware type: Ethernet.
        replyPayload.append(0x00)
        replyPayload.append(0x01)
        // Protocol type: IPv4.
        replyPayload.append(0x08)
        replyPayload.append(0x00)
        // Hardware and protocol address lengths.
        replyPayload.append(6)
        replyPayload.append(4)
        // Operation: reply.
        replyPayload.append(0x00)
        replyPayload.append(0x02)
        // Sender MAC/IP: the gateway MAC answers for the requested address.
        replyPayload.append(contentsOf: Self.gatewayMAC.bytes)
        replyPayload.append(contentsOf: target.bytes)
        // Target MAC/IP: the original requester.
        replyPayload.append(contentsOf: arp.senderMAC.bytes)
        replyPayload.append(contentsOf: arp.senderIP.bytes)

        let replyFrame = buildEthernet(
            destination: arp.senderMAC,
            source: Self.gatewayMAC,
            etherType: 0x0806,
            payload: replyPayload
        )
        return [replyFrame]
    }

    private func handleIPv4(frame: [UInt8]) -> [[UInt8]] {
        let payloadOffset = EthernetHeader.size
        guard frame.count > payloadOffset else {
            droppedFrames += 1
            return []
        }

        let ipSlice = frame[payloadOffset...]
        guard let ipHeader = IPv4Header(packet: ipSlice) else {
            droppedFrames += 1
            return []
        }

        if ipHeader.isFragment {
            droppedFrames += 1
            return []
        }

        let totalLength = Int(ipHeader.totalLength)
        guard ipSlice.count >= totalLength else {
            droppedFrames += 1
            return []
        }

        let transportStart = ipSlice.startIndex + ipHeader.headerLength
        let transportEnd = ipSlice.startIndex + totalLength
        let transportSlice = ipSlice[transportStart..<transportEnd]

        switch ipHeader.protocolNumber {
        case 17:
            return handleUDP(ipHeader: ipHeader, transport: transportSlice)
        case 6:
            return handleTCP(ipHeader: ipHeader, transport: transportSlice)
        case 1:
            return handleICMP(ipHeader: ipHeader, transport: transportSlice)
        default:
            droppedFrames += 1
            return []
        }
    }

    private func handleUDP(ipHeader: IPv4Header, transport: ArraySlice<UInt8>) -> [[UInt8]] {
        guard let udp = UDPHeader(datagram: transport) else {
            droppedFrames += 1
            return []
        }

        let payloadStart = transport.startIndex + UDPHeader.size
        let payloadEnd = transport.startIndex + Int(udp.length)
        guard payloadEnd <= transport.endIndex else {
            droppedFrames += 1
            return []
        }

        let payload = Array(transport[payloadStart..<payloadEnd])

        if udp.destinationPort == 67 {
            guard let replyPayload = dhcpServer.handle(payload[...]) else {
                return []
            }

            let udpDatagram = buildUDP(
                source: Self.gatewayIP,
                sourcePort: 67,
                destination: Self.broadcastIP,
                destinationPort: 68,
                payload: replyPayload
            )
            let ipPacket = buildIPv4(
                source: Self.gatewayIP,
                destination: Self.broadcastIP,
                protocolNumber: 17,
                identification: allocateIdentification(),
                payload: udpDatagram
            )
            let frame = buildEthernet(
                destination: MACAddress.broadcast,
                source: Self.gatewayMAC,
                etherType: 0x0800,
                payload: ipPacket
            )
            return [frame]
        }

        guard ipHeader.source == Self.guestIP else {
            droppedFrames += 1
            return []
        }

        let destination = ipHeader.destination

        if destination == Self.broadcastIP || isMulticast(destination) {
            droppedFrames += 1
            return []
        }

        let onNetwork = (destination.value & Self.networkMask) == Self.networkPrefix
        if onNetwork {
            if destination == Self.dnsIP && udp.destinationPort == 53 {
                guard !dnsServers.isEmpty else {
                    droppedFrames += 1
                    return []
                }
                let key = UDPFlowKey(
                    guestPort: udp.sourcePort,
                    visibleAddress: destination,
                    visiblePort: udp.destinationPort
                )
                onOutbound?(.udp(key, address: dnsServers[0], port: 53, payload: payload))
                return []
            }

            if destination == Self.gatewayIP {
                let key = UDPFlowKey(
                    guestPort: udp.sourcePort,
                    visibleAddress: destination,
                    visiblePort: udp.destinationPort
                )
                let loopback = IPv4Address(127, 0, 0, 1)
                onOutbound?(.udp(key, address: loopback, port: udp.destinationPort, payload: payload))
                return []
            }

            droppedFrames += 1
            return []
        }

        let key = UDPFlowKey(
            guestPort: udp.sourcePort,
            visibleAddress: destination,
            visiblePort: udp.destinationPort
        )
        onOutbound?(.udp(key, address: destination, port: udp.destinationPort, payload: payload))
        return []
    }

    private func handleTCP(ipHeader: IPv4Header, transport: ArraySlice<UInt8>) -> [[UInt8]] {
        guard let segment = TCPSegment(bytes: transport, source: ipHeader.source, destination: ipHeader.destination) else {
            droppedFrames += 1
            return []
        }

        guard ipHeader.source == Self.guestIP else {
            droppedFrames += 1
            return []
        }

        let destination = ipHeader.destination
        let key = TCPConnectionKey(
            guestPort: segment.sourcePort,
            visibleAddress: destination,
            visiblePort: segment.destinationPort
        )

        if destination == Self.broadcastIP || isMulticast(destination) {
            return tcpFrames([rstReply(for: segment, key: key)], key: key)
        }

        let onNetwork = (destination.value & Self.networkMask) == Self.networkPrefix
        let hostAddress: IPv4Address
        let hostPort: UInt16

        if onNetwork {
            if destination == Self.gatewayIP {
                hostAddress = IPv4Address(127, 0, 0, 1)
                hostPort = segment.destinationPort
            } else if destination == Self.dnsIP && segment.destinationPort == 53 {
                guard !dnsServers.isEmpty else {
                    return tcpFrames([rstReply(for: segment, key: key)], key: key)
                }
                hostAddress = dnsServers[0]
                hostPort = 53
            } else {
                return tcpFrames([rstReply(for: segment, key: key)], key: key)
            }
        } else {
            hostAddress = destination
            hostPort = segment.destinationPort
        }

        let replySegments = tcp.handleGuestSegment(
            segment,
            key: key,
            hostAddress: hostAddress,
            hostPort: hostPort,
            now: now()
        )
        return tcpFrames(replySegments, key: key)
    }

    private func rstReply(for segment: TCPSegment, key: TCPConnectionKey) -> TCPSegment {
        let sequence: UInt32
        let acknowledgement: UInt32
        var flags: TCPFlags = [.rst, .ack]
        if segment.flags.contains(.ack) {
            sequence = segment.acknowledgement
            acknowledgement = 0
            flags = [.rst]
        } else {
            var ackValue = segment.sequence &+ UInt32(segment.payload.count)
            if segment.flags.contains(.syn) { ackValue &+= 1 }
            if segment.flags.contains(.fin) { ackValue &+= 1 }
            sequence = 0
            acknowledgement = ackValue
        }
        return TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: sequence,
            acknowledgement: acknowledgement,
            flags: flags,
            window: 0
        )
    }

    private func handleICMP(ipHeader: IPv4Header, transport: ArraySlice<UInt8>) -> [[UInt8]] {
        guard transport.count >= 8 else {
            droppedFrames += 1
            return []
        }

        let type = transport[transport.startIndex]
        guard type == 8 else {
            droppedFrames += 1
            return []
        }

        let destination = ipHeader.destination

        if destination == Self.gatewayIP || destination == Self.dnsIP {
            guard let guestMAC = guestMAC else {
                droppedFrames += 1
                return []
            }

            var icmpPayload = Array(transport)
            // Convert echo request to echo reply: type 0, code preserved.
            icmpPayload[0] = 0
            // Zero the checksum field before recomputing.
            icmpPayload[2] = 0
            icmpPayload[3] = 0
            let checksum = internetChecksum(icmpPayload[...])
            icmpPayload[2] = UInt8((checksum >> 8) & 0xff)
            icmpPayload[3] = UInt8(checksum & 0xff)

            let ipPacket = buildIPv4(
                source: destination,
                destination: ipHeader.source,
                protocolNumber: 1,
                identification: allocateIdentification(),
                payload: icmpPayload
            )
            let frame = buildEthernet(
                destination: guestMAC,
                source: Self.gatewayMAC,
                etherType: 0x0800,
                payload: ipPacket
            )
            return [frame]
        }

        if destination == Self.broadcastIP || isMulticast(destination) || isOnNetwork(destination) {
            droppedFrames += 1
            return []
        }

        let identifier = (UInt16(transport[transport.startIndex + 4]) << 8)
            | UInt16(transport[transport.startIndex + 5])
        let sequence = (UInt16(transport[transport.startIndex + 6]) << 8)
            | UInt16(transport[transport.startIndex + 7])
        let dataStart = transport.startIndex + 8
        let data = Array(transport[dataStart..<transport.endIndex])

        onOutbound?(.icmpEcho(
            visibleAddress: destination,
            address: destination,
            identifier: identifier,
            sequence: sequence,
            data: data
        ))
        return []
    }

    private func isOnNetwork(_ address: IPv4Address) -> Bool {
        (address.value & Self.networkMask) == Self.networkPrefix
    }

    private func isMulticast(_ address: IPv4Address) -> Bool {
        (address.value & Self.multicastMask) == Self.multicastPrefix
    }

    private func allocateIdentification() -> UInt16 {
        let value = nextIdentification
        nextIdentification &+= 1
        return value
    }
}
