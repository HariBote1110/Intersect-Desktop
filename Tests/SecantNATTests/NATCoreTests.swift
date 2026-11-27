import Testing
@testable import SecantNAT

@Suite("NATCore")
struct NATCoreTests {

    // MARK: - RFC 1071 checksum helper (test-local, no package builders)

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

    private func verifyChecksum(_ bytes: [UInt8]) -> Bool {
        return rfc1071Checksum(bytes) == 0
    }

    // MARK: - Byte builders (test-local)

    private func u16be(_ value: UInt16) -> [UInt8] {
        [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    private func u32be(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    private func macBytes(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8, _ b4: UInt8, _ b5: UInt8) -> [UInt8] {
        [b0, b1, b2, b3, b4, b5]
    }

    private let guestMAC: [UInt8] = [0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01]
    private let gatewayMAC: [UInt8] = [0x52, 0x55, 0x0a, 0x00, 0x02, 0x02]
    private let broadcastMAC: [UInt8] = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff]

    private func ipv4Bytes(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> [UInt8] {
        [a, b, c, d]
    }

    private func buildEthernet(destination: [UInt8], source: [UInt8], etherType: UInt16, payload: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = []
        frame.append(contentsOf: destination)
        frame.append(contentsOf: source)
        frame.append(contentsOf: u16be(etherType))
        frame.append(contentsOf: payload)
        return frame
    }

    private func buildIPv4(
        source: [UInt8],
        destination: [UInt8],
        protocolNumber: UInt8,
        identification: UInt16,
        ttl: UInt8 = 64,
        flagsFragment: UInt16 = 0,
        payload: [UInt8]
    ) -> [UInt8] {
        let totalLength = UInt16(20 + payload.count)
        var header: [UInt8] = []
        header.append(0x45) // version 4, IHL 5
        header.append(0x00) // TOS
        header.append(contentsOf: u16be(totalLength))
        header.append(contentsOf: u16be(identification))
        header.append(contentsOf: u16be(flagsFragment))
        header.append(ttl)
        header.append(protocolNumber)
        header.append(contentsOf: u16be(0)) // checksum placeholder
        header.append(contentsOf: source)
        header.append(contentsOf: destination)
        let cksum = rfc1071Checksum(header)
        header[10] = UInt8((cksum >> 8) & 0xFF)
        header[11] = UInt8(cksum & 0xFF)
        header.append(contentsOf: payload)
        return header
    }

    private func buildUDP(
        sourceIP: [UInt8],
        sourcePort: UInt16,
        destinationIP: [UInt8],
        destinationPort: UInt16,
        payload: [UInt8]
    ) -> [UInt8] {
        let udpLength = UInt16(8 + payload.count)
        var udp: [UInt8] = []
        udp.append(contentsOf: u16be(sourcePort))
        udp.append(contentsOf: u16be(destinationPort))
        udp.append(contentsOf: u16be(udpLength))
        udp.append(contentsOf: u16be(0)) // checksum placeholder
        udp.append(contentsOf: payload)

        // Pseudo-header checksum
        var pseudo: [UInt8] = []
        pseudo.append(contentsOf: sourceIP)
        pseudo.append(contentsOf: destinationIP)
        pseudo.append(0x00)
        pseudo.append(17) // UDP protocol
        pseudo.append(contentsOf: u16be(udpLength))
        pseudo.append(contentsOf: udp)

        var sum = rfc1071ChecksumSum(pseudo)
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        var cksum = ~UInt16(sum & 0xFFFF)
        if cksum == 0 {
            cksum = 0xFFFF
        }
        udp[6] = UInt8((cksum >> 8) & 0xFF)
        udp[7] = UInt8(cksum & 0xFF)
        return udp
    }

    private func rfc1071ChecksumSum(_ bytes: [UInt8]) -> UInt32 {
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
        return sum
    }

    private func buildICMPEchoRequest(identifier: UInt16, sequence: UInt16, data: [UInt8]) -> [UInt8] {
        var icmp: [UInt8] = []
        icmp.append(8) // type echo request
        icmp.append(0) // code
        icmp.append(contentsOf: u16be(0)) // checksum placeholder
        icmp.append(contentsOf: u16be(identifier))
        icmp.append(contentsOf: u16be(sequence))
        icmp.append(contentsOf: data)
        let cksum = rfc1071Checksum(icmp)
        icmp[2] = UInt8((cksum >> 8) & 0xFF)
        icmp[3] = UInt8(cksum & 0xFF)
        return icmp
    }

    private func buildARPRequest(
        senderMAC: [UInt8],
        senderIP: [UInt8],
        targetIP: [UInt8]
    ) -> [UInt8] {
        var arp: [UInt8] = []
        arp.append(contentsOf: u16be(1))       // htype Ethernet
        arp.append(contentsOf: u16be(0x0800))  // ptype IPv4
        arp.append(6)                           // hlen
        arp.append(4)                           // plen
        arp.append(contentsOf: u16be(1))       // op request
        arp.append(contentsOf: senderMAC)       // sha
        arp.append(contentsOf: senderIP)        // spa
        arp.append(contentsOf: [0, 0, 0, 0, 0, 0]) // tha
        arp.append(contentsOf: targetIP)        // tpa
        return arp
    }

    // MARK: - Frame parsing helpers for assertions

    private func parseEthernet(_ frame: [UInt8]) -> (destination: [UInt8], source: [UInt8], etherType: UInt16, payload: ArraySlice<UInt8>) {
        let destination = Array(frame[0..<6])
        let source = Array(frame[6..<12])
        let etherType = (UInt16(frame[12]) << 8) | UInt16(frame[13])
        let payload = frame[14...]
        return (destination, source, etherType, payload)
    }

    private func parseIPv4(_ packet: ArraySlice<UInt8>) -> (
        ihl: Int, protocolNumber: UInt8, source: [UInt8], destination: [UInt8],
        totalLength: Int, headerBytes: [UInt8], payload: ArraySlice<UInt8>
    ) {
        let bytes = Array(packet)
        let ihl = Int(bytes[0] & 0x0F) * 4
        let totalLength = Int((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        let protocolNumber = bytes[9]
        let source = Array(bytes[12..<16])
        let destination = Array(bytes[16..<20])
        let headerBytes = Array(bytes[0..<ihl])
        let payload = bytes[ihl..<totalLength]
        return (ihl, protocolNumber, source, destination, totalLength, headerBytes, ArraySlice(payload))
    }

    private func parseUDP(_ packet: ArraySlice<UInt8>) -> (sourcePort: UInt16, destinationPort: UInt16, length: UInt16, checksum: UInt16, payload: ArraySlice<UInt8>) {
        let bytes = Array(packet)
        let sourcePort = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let destinationPort = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let length = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
        let checksum = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let payload = bytes[8..<Int(length)]
        return (sourcePort, destinationPort, length, checksum, ArraySlice(payload))
    }

    private func parseARP(_ payload: ArraySlice<UInt8>) -> (
        htype: UInt16, ptype: UInt16, hlen: UInt8, plen: UInt8, op: UInt16,
        sha: [UInt8], spa: [UInt8], tha: [UInt8], tpa: [UInt8]
    ) {
        let bytes = Array(payload)
        let htype = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let ptype = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let hlen = bytes[4]
        let plen = bytes[5]
        let op = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let sha = Array(bytes[8..<14])
        let spa = Array(bytes[14..<18])
        let tha = Array(bytes[18..<24])
        let tpa = Array(bytes[24..<28])
        return (htype, ptype, hlen, plen, op, sha, spa, tha, tpa)
    }

    // MARK: - ARP tests

    @Test("ARP request for 10.0.2.2 yields reply from gateway")
    func arpRequestGateway() {
        let core = NATCore()
        let arp = buildARPRequest(
            senderMAC: guestMAC,
            senderIP: ipv4Bytes(10, 0, 2, 15),
            targetIP: ipv4Bytes(10, 0, 2, 2)
        )
        let frame = buildEthernet(destination: broadcastMAC, source: guestMAC, etherType: 0x0806, payload: arp)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let reply = replies[0]
        let eth = parseEthernet(reply)
        #expect(eth.etherType == 0x0806)
        #expect(eth.source == gatewayMAC)
        #expect(eth.destination == guestMAC)

        let arpReply = parseARP(eth.payload)
        #expect(arpReply.op == 2)
        #expect(arpReply.sha == gatewayMAC)
        #expect(arpReply.spa == ipv4Bytes(10, 0, 2, 2))
        #expect(arpReply.tha == guestMAC)
        #expect(arpReply.tpa == ipv4Bytes(10, 0, 2, 15))
    }

    @Test("ARP request for 10.0.2.3 yields reply")
    func arpRequestDNS() {
        let core = NATCore()
        let arp = buildARPRequest(
            senderMAC: guestMAC,
            senderIP: ipv4Bytes(10, 0, 2, 15),
            targetIP: ipv4Bytes(10, 0, 2, 3)
        )
        let frame = buildEthernet(destination: broadcastMAC, source: guestMAC, etherType: 0x0806, payload: arp)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let eth = parseEthernet(replies[0])
        let arpReply = parseARP(eth.payload)
        #expect(arpReply.op == 2)
        #expect(arpReply.sha == gatewayMAC)
        #expect(arpReply.spa == ipv4Bytes(10, 0, 2, 3))
    }

    @Test("ARP request for 10.0.2.15 yields nothing")
    func arpRequestGuest() {
        let core = NATCore()
        let arp = buildARPRequest(
            senderMAC: guestMAC,
            senderIP: ipv4Bytes(10, 0, 2, 15),
            targetIP: ipv4Bytes(10, 0, 2, 15)
        )
        let frame = buildEthernet(destination: broadcastMAC, source: guestMAC, etherType: 0x0806, payload: arp)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
    }

    // MARK: - DHCP helpers

    private func buildDHCPDiscover(xid: UInt32, clientMAC: [UInt8]) -> [UInt8] {
        return buildDHCPMessage(
            op: 1,
            xid: xid,
            clientMAC: clientMAC,
            options: [
                [53, 1, 1], // DHCP Discover
                [255]
            ]
        )
    }

    private func buildDHCPRequest(xid: UInt32, clientMAC: [UInt8], requestedIP: [UInt8]?) -> [UInt8] {
        var options: [[UInt8]] = [[53, 1, 3]] // DHCP Request
        if let ip = requestedIP {
            options.append([50, 4] + ip)
        }
        options.append([255])
        return buildDHCPMessage(op: 1, xid: xid, clientMAC: clientMAC, options: options)
    }

    private func buildDHCPInform(xid: UInt32, clientMAC: [UInt8]) -> [UInt8] {
        return buildDHCPMessage(
            op: 1,
            xid: xid,
            clientMAC: clientMAC,
            options: [
                [53, 1, 8], // DHCP Inform
                [255]
            ]
        )
    }

    private func buildDHCPMessage(op: UInt8, xid: UInt32, clientMAC: [UInt8], options: [[UInt8]]) -> [UInt8] {
        var msg: [UInt8] = []
        msg.append(op)           // op
        msg.append(1)            // htype
        msg.append(6)            // hlen
        msg.append(0)            // hops
        msg.append(contentsOf: u32be(xid))
        msg.append(contentsOf: u16be(0)) // secs
        msg.append(contentsOf: u16be(0x8000)) // flags broadcast
        msg.append(contentsOf: [0, 0, 0, 0]) // ciaddr
        msg.append(contentsOf: [0, 0, 0, 0]) // yiaddr
        msg.append(contentsOf: [0, 0, 0, 0]) // siaddr
        msg.append(contentsOf: [0, 0, 0, 0]) // giaddr
        var chaddr = clientMAC
        while chaddr.count < 16 { chaddr.append(0) }
        msg.append(contentsOf: chaddr)
        // sname 64 bytes + file 128 bytes
        msg.append(contentsOf: [UInt8](repeating: 0, count: 192))
        // magic cookie
        msg.append(contentsOf: [0x63, 0x82, 0x53, 0x63])
        for opt in options {
            msg.append(contentsOf: opt)
        }
        return msg
    }

    private func buildDHCPFrame(dhcpPayload: [UInt8], clientMAC: [UInt8]) -> [UInt8] {
        let udp = buildUDP(
            sourceIP: ipv4Bytes(0, 0, 0, 0),
            sourcePort: 68,
            destinationIP: ipv4Bytes(255, 255, 255, 255),
            destinationPort: 67,
            payload: dhcpPayload
        )
        let ip = buildIPv4(
            source: ipv4Bytes(0, 0, 0, 0),
            destination: ipv4Bytes(255, 255, 255, 255),
            protocolNumber: 17,
            identification: 0,
            payload: udp
        )
        return buildEthernet(destination: broadcastMAC, source: clientMAC, etherType: 0x0800, payload: ip)
    }

    private func extractDHCPOptions(_ dhcpPayload: [UInt8]) -> [(code: UInt8, data: [UInt8])] {
        // BOOTP fixed part: 236 bytes, then magic cookie 4 bytes
        let optionsStart = 240
        guard dhcpPayload.count > optionsStart else { return [] }
        var result: [(code: UInt8, data: [UInt8])] = []
        var i = optionsStart
        while i < dhcpPayload.count {
            let code = dhcpPayload[i]
            if code == 0 {
                i += 1
                continue
            }
            if code == 255 {
                result.append((code: 255, data: []))
                break
            }
            if i + 1 >= dhcpPayload.count { break }
            let len = Int(dhcpPayload[i + 1])
            if i + 2 + len > dhcpPayload.count { break }
            let data = Array(dhcpPayload[(i + 2)..<(i + 2 + len)])
            result.append((code: code, data: data))
            i += 2 + len
        }
        return result
    }

    // MARK: - DHCP tests

    @Test("DHCP DISCOVER yields OFFER with correct fields and options")
    func dhcpDiscover() {
        let core = NATCore()
        let xid: UInt32 = 0x12345678
        let discover = buildDHCPDiscover(xid: xid, clientMAC: guestMAC)
        let frame = buildDHCPFrame(dhcpPayload: discover, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let reply = replies[0]
        let eth = parseEthernet(reply)
        #expect(eth.destination == broadcastMAC)
        #expect(eth.source == gatewayMAC)
        #expect(eth.etherType == 0x0800)

        let ip = parseIPv4(eth.payload)
        #expect(ip.source == ipv4Bytes(10, 0, 2, 2))
        #expect(ip.destination == ipv4Bytes(255, 255, 255, 255))
        #expect(ip.protocolNumber == 17)
        #expect(verifyChecksum(ip.headerBytes))

        let udp = parseUDP(ip.payload)
        #expect(udp.sourcePort == 67)
        #expect(udp.destinationPort == 68)

        // Verify UDP checksum
        let udpBytes = Array(ip.payload.prefix(Int(udp.length)))
        var pseudo: [UInt8] = []
        pseudo.append(contentsOf: ip.source)
        pseudo.append(contentsOf: ip.destination)
        pseudo.append(0)
        pseudo.append(17)
        pseudo.append(contentsOf: u16be(udp.length))
        pseudo.append(contentsOf: udpBytes)
        #expect(rfc1071Checksum(pseudo) == 0)

        let dhcp = Array(udp.payload)
        #expect(dhcp.count >= 300)
        #expect(dhcp[0] == 2) // op BOOTREPLY
        // xid echoed
        let replyXid = (UInt32(dhcp[4]) << 24) | (UInt32(dhcp[5]) << 16) | (UInt32(dhcp[6]) << 8) | UInt32(dhcp[7])
        #expect(replyXid == xid)
        // flags copied
        let flags = (UInt16(dhcp[10]) << 8) | UInt16(dhcp[11])
        #expect(flags == 0x8000)
        // chaddr copied
        #expect(Array(dhcp[28..<34]) == guestMAC)
        // yiaddr
        #expect(Array(dhcp[16..<20]) == ipv4Bytes(10, 0, 2, 15))
        // siaddr
        #expect(Array(dhcp[20..<24]) == ipv4Bytes(10, 0, 2, 2))
        // magic cookie
        #expect(Array(dhcp[236..<240]) == [0x63, 0x82, 0x53, 0x63])

        let options = extractDHCPOptions(dhcp)
        #expect(options.count == 7)
        #expect(options[0].code == 53 && options[0].data == [2]) // OFFER
        #expect(options[1].code == 54 && options[1].data == ipv4Bytes(10, 0, 2, 2))
        #expect(options[2].code == 51 && options[2].data == u32be(86400))
        #expect(options[3].code == 1 && options[3].data == ipv4Bytes(255, 255, 255, 0))
        #expect(options[4].code == 3 && options[4].data == ipv4Bytes(10, 0, 2, 2))
        #expect(options[5].code == 6 && options[5].data == ipv4Bytes(10, 0, 2, 3))
        #expect(options[6].code == 255)
    }

    @Test("DHCP REQUEST with option 50 = 10.0.2.15 yields ACK")
    func dhcpRequestAck() {
        let core = NATCore()
        let xid: UInt32 = 0xAABBCCDD
        let request = buildDHCPRequest(xid: xid, clientMAC: guestMAC, requestedIP: ipv4Bytes(10, 0, 2, 15))
        let frame = buildDHCPFrame(dhcpPayload: request, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let eth = parseEthernet(replies[0])
        let ip = parseIPv4(eth.payload)
        let udp = parseUDP(ip.payload)
        let dhcp = Array(udp.payload)
        let options = extractDHCPOptions(dhcp)
        #expect(options[0].code == 53 && options[0].data == [5]) // ACK
        #expect(Array(dhcp[16..<20]) == ipv4Bytes(10, 0, 2, 15))
    }

    @Test("DHCP REQUEST with option 50 = 10.0.2.99 yields NAK without lease option")
    func dhcpRequestNak() {
        let core = NATCore()
        let xid: UInt32 = 0x11111111
        let request = buildDHCPRequest(xid: xid, clientMAC: guestMAC, requestedIP: ipv4Bytes(10, 0, 2, 99))
        let frame = buildDHCPFrame(dhcpPayload: request, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let eth = parseEthernet(replies[0])
        let ip = parseIPv4(eth.payload)
        let udp = parseUDP(ip.payload)
        let dhcp = Array(udp.payload)
        let options = extractDHCPOptions(dhcp)
        #expect(options[0].code == 53 && options[0].data == [6]) // NAK
        // No lease option (51)
        let hasLease = options.contains { $0.code == 51 }
        #expect(!hasLease)
    }

    @Test("DHCP INFORM yields ACK with yiaddr 0")
    func dhcpInform() {
        let core = NATCore()
        let xid: UInt32 = 0x22222222
        let inform = buildDHCPInform(xid: xid, clientMAC: guestMAC)
        let frame = buildDHCPFrame(dhcpPayload: inform, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let eth = parseEthernet(replies[0])
        let ip = parseIPv4(eth.payload)
        let udp = parseUDP(ip.payload)
        let dhcp = Array(udp.payload)
        #expect(Array(dhcp[16..<20]) == [0, 0, 0, 0]) // yiaddr 0
        let options = extractDHCPOptions(dhcp)
        #expect(options[0].code == 53 && options[0].data == [5]) // ACK
        let hasLease = options.contains { $0.code == 51 }
        #expect(!hasLease)
    }

    @Test("DHCP with truncated options yields nothing")
    func dhcpTruncatedOptions() {
        let core = NATCore()
        // Build a DHCP message with a truncated option: option 53, length 1, but no data byte
        var msg: [UInt8] = []
        msg.append(1) // op
        msg.append(1) // htype
        msg.append(6) // hlen
        msg.append(0) // hops
        msg.append(contentsOf: u32be(0x33333333))
        msg.append(contentsOf: u16be(0))
        msg.append(contentsOf: u16be(0))
        msg.append(contentsOf: [UInt8](repeating: 0, count: 16)) // ciaddr..giaddr
        var chaddr = guestMAC
        while chaddr.count < 16 { chaddr.append(0) }
        msg.append(contentsOf: chaddr)
        msg.append(contentsOf: [UInt8](repeating: 0, count: 192))
        msg.append(contentsOf: [0x63, 0x82, 0x53, 0x63]) // magic cookie
        msg.append(53) // option code
        msg.append(1)  // length says 1 byte follows
        // missing data byte - truncated

        let frame = buildDHCPFrame(dhcpPayload: msg, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
    }

    @Test("DHCP with wrong magic cookie yields nothing")
    func dhcpWrongMagicCookie() {
        let core = NATCore()
        var msg: [UInt8] = []
        msg.append(1)
        msg.append(1)
        msg.append(6)
        msg.append(0)
        msg.append(contentsOf: u32be(0x44444444))
        msg.append(contentsOf: u16be(0))
        msg.append(contentsOf: u16be(0))
        msg.append(contentsOf: [UInt8](repeating: 0, count: 16))
        var chaddr = guestMAC
        while chaddr.count < 16 { chaddr.append(0) }
        msg.append(contentsOf: chaddr)
        msg.append(contentsOf: [UInt8](repeating: 0, count: 192))
        msg.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // wrong magic cookie
        msg.append(contentsOf: [53, 1, 1, 255])

        let frame = buildDHCPFrame(dhcpPayload: msg, clientMAC: guestMAC)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
    }

    // MARK: - ICMP tests

    @Test("ICMP echo request to 10.0.2.2 yields echo reply")
    func icmpEchoToGateway() {
        let core = NATCore()
        // First send any frame so core learns guest MAC
        let arp = buildARPRequest(senderMAC: guestMAC, senderIP: ipv4Bytes(10, 0, 2, 15), targetIP: ipv4Bytes(10, 0, 2, 2))
        let arpFrame = buildEthernet(destination: broadcastMAC, source: guestMAC, etherType: 0x0806, payload: arp)
        _ = core.handleGuestFrame(arpFrame)

        let data = [UInt8](repeating: 0xAB, count: 32)
        let icmp = buildICMPEchoRequest(identifier: 0x1234, sequence: 7, data: data)
        let ip = buildIPv4(
            source: ipv4Bytes(10, 0, 2, 15),
            destination: ipv4Bytes(10, 0, 2, 2),
            protocolNumber: 1,
            identification: 42,
            payload: icmp
        )
        let frame = buildEthernet(destination: gatewayMAC, source: guestMAC, etherType: 0x0800, payload: ip)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.count == 1)

        let reply = replies[0]
        let eth = parseEthernet(reply)
        #expect(eth.destination == guestMAC)
        #expect(eth.source == gatewayMAC)
        #expect(eth.etherType == 0x0800)

        let replyIP = parseIPv4(eth.payload)
        #expect(replyIP.source == ipv4Bytes(10, 0, 2, 2))
        #expect(replyIP.destination == ipv4Bytes(10, 0, 2, 15))
        #expect(replyIP.protocolNumber == 1)
        #expect(verifyChecksum(replyIP.headerBytes))

        let icmpReply = Array(replyIP.payload)
        #expect(icmpReply[0] == 0) // type echo reply
        #expect(icmpReply[1] == 0) // code
        let id = (UInt16(icmpReply[4]) << 8) | UInt16(icmpReply[5])
        let seq = (UInt16(icmpReply[6]) << 8) | UInt16(icmpReply[7])
        #expect(id == 0x1234)
        #expect(seq == 7)
        #expect(Array(icmpReply[8..<40]) == data)
        #expect(verifyChecksum(icmpReply))
    }

    @Test("ICMP echo request to 8.8.8.8 yields no frame but one outbound echo, and is not dropped")
    func icmpEchoToInternet() {
        let core = NATCore()
        var outbound: [NATOutbound] = []
        core.onOutbound = { outbound.append($0) }
        let icmp = buildICMPEchoRequest(identifier: 0x0001, sequence: 1, data: [0x01, 0x02])
        let ip = buildIPv4(
            source: ipv4Bytes(10, 0, 2, 15),
            destination: ipv4Bytes(8, 8, 8, 8),
            protocolNumber: 1,
            identification: 1,
            payload: icmp
        )
        let frame = buildEthernet(destination: gatewayMAC, source: guestMAC, etherType: 0x0800, payload: ip)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
        #expect(core.droppedFrames == 0)
        #expect(outbound == [.icmpEcho(visibleAddress: IPv4Address(8, 8, 8, 8), address: IPv4Address(8, 8, 8, 8),
                                       identifier: 0x0001, sequence: 1, data: [0x01, 0x02])])
    }

    // MARK: - IPv6 and fragment tests

    @Test("IPv6 frame yields nothing and increments droppedFrames")
    func ipv6FrameDropped() {
        let core = NATCore()
        let payload = [UInt8](repeating: 0, count: 40)
        let frame = buildEthernet(destination: gatewayMAC, source: guestMAC, etherType: 0x86DD, payload: payload)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
        #expect(core.droppedFrames == 1)
    }

    @Test("Fragmented UDP to port 67 yields nothing")
    func fragmentedDHCPDropped() {
        let core = NATCore()
        let dhcp = buildDHCPDiscover(xid: 0x55555555, clientMAC: guestMAC)
        let udp = buildUDP(
            sourceIP: ipv4Bytes(0, 0, 0, 0),
            sourcePort: 68,
            destinationIP: ipv4Bytes(255, 255, 255, 255),
            destinationPort: 67,
            payload: dhcp
        )
        // Set MF flag (bit 13) in flags/fragment offset field: 0x2000
        let ip = buildIPv4(
            source: ipv4Bytes(0, 0, 0, 0),
            destination: ipv4Bytes(255, 255, 255, 255),
            protocolNumber: 17,
            identification: 99,
            flagsFragment: 0x2000,
            payload: udp
        )
        let frame = buildEthernet(destination: broadcastMAC, source: guestMAC, etherType: 0x0800, payload: ip)
        let replies = core.handleGuestFrame(frame)
        #expect(replies.isEmpty)
    }
}
