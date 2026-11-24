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

    private var dhcpServer = DHCPServer()
    private var nextIdentification: UInt16 = 0

    public private(set) var guestMAC: MACAddress?
    public private(set) var droppedFrames: Int = 0

    public init() {}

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

        guard udp.destinationPort == 67 else {
            droppedFrames += 1
            return []
        }

        let payloadStart = transport.startIndex + UDPHeader.size
        let payloadEnd = transport.startIndex + Int(udp.length)
        guard payloadEnd <= transport.endIndex else {
            droppedFrames += 1
            return []
        }

        let dhcpPayload = transport[payloadStart..<payloadEnd]
        guard let replyPayload = dhcpServer.handle(dhcpPayload) else {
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
        guard destination == Self.gatewayIP || destination == Self.dnsIP else {
            droppedFrames += 1
            return []
        }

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

    private func allocateIdentification() -> UInt16 {
        let value = nextIdentification
        nextIdentification &+= 1
        return value
    }
}
