import Darwin
import Foundation
import Testing
@testable import SecantNAT

// MARK: - Frame collector

private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [[UInt8]] = []

    var onFrame: @Sendable ([UInt8]) -> Void {
        { [self] frame in
            self.append(frame)
        }
    }

    func append(_ frame: [UInt8]) {
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    func snapshot() -> [[UInt8]] {
        lock.lock()
        let copy = frames
        lock.unlock()
        return copy
    }
}

// MARK: - UDP echo server

private enum UDPEchoServerError: Error {
    case socketCreationFailed
    case bindFailed
    case getsocknameFailed
}

private final class UDPEchoServer: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var running = false
    private var thread: Thread?

    let port: UInt16

    init() throws {
        let socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFD >= 0 else {
            throw UDPEchoServerError.socketCreationFailed
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(socketFD)
            throw UDPEchoServerError.bindFailed
        }

        var boundAddress = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketFD, $0, &boundLength)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(socketFD)
            throw UDPEchoServerError.getsocknameFailed
        }

        var receiveTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
        _ = withUnsafePointer(to: &receiveTimeout) {
            setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_RCVTIMEO,
                $0,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }

        self.fd = socketFD
        self.port = UInt16(bigEndian: boundAddress.sin_port)
        self.running = true

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "UDPEchoServer"
        self.thread = thread
        thread.start()
    }

    private func runLoop() {
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            lock.lock()
            let shouldRun = running
            let socketFD = fd
            lock.unlock()

            guard shouldRun, socketFD >= 0 else { break }

            var fromAddress = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &fromAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(socketFD, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }

            if received > 0 {
                _ = withUnsafePointer(to: &fromAddress) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(socketFD, buffer, received, 0, $0, fromLength)
                    }
                }
            } else if received < 0 {
                let error = errno
                if error == EAGAIN || error == EWOULDBLOCK || error == EINTR {
                    continue
                }
                break
            }
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let socketFD = fd
        fd = -1
        lock.unlock()

        if wasRunning, socketFD >= 0 {
            Darwin.close(socketFD)
        }
    }

    deinit {
        stop()
    }
}

// MARK: - Helpers

private let guestMAC = MACAddress([0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01])!
private let gatewayMAC = MACAddress([0x52, 0x55, 0x0a, 0x00, 0x02, 0x02])!
private let guestIP = IPv4Address(10, 0, 2, 15)
private let gatewayIP = IPv4Address(10, 0, 2, 2)
private let dnsVisibleIP = IPv4Address(10, 0, 2, 3)

private func makeARPRequest(senderMAC: MACAddress, senderIP: IPv4Address, targetIP: IPv4Address) -> [UInt8] {
    var arp: [UInt8] = []
    arp.reserveCapacity(ARPPacket.size)
    arp.append(contentsOf: [0x00, 0x01]) // hardware type Ethernet
    arp.append(contentsOf: [0x08, 0x00]) // protocol type IPv4
    arp.append(6) // hardware length
    arp.append(4) // protocol length
    arp.append(contentsOf: [0x00, 0x01]) // operation: request
    arp.append(contentsOf: senderMAC.bytes)
    arp.append(contentsOf: senderIP.bytes)
    arp.append(contentsOf: [0, 0, 0, 0, 0, 0]) // target MAC
    arp.append(contentsOf: targetIP.bytes)
    return buildEthernet(destination: .broadcast, source: senderMAC, etherType: 0x0806, payload: arp)
}

private func makeUDPFrame(
    sourceMAC: MACAddress,
    destinationMAC: MACAddress,
    sourceIP: IPv4Address,
    sourcePort: UInt16,
    destinationIP: IPv4Address,
    destinationPort: UInt16,
    payload: [UInt8]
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
        identification: 0x1234,
        payload: udp
    )
    return buildEthernet(destination: destinationMAC, source: sourceMAC, etherType: 0x0800, payload: ip)
}

private struct ParsedUDPFrame {
    let ethernet: EthernetHeader
    let ipv4: IPv4Header
    let udp: UDPHeader
    let payload: [UInt8]
}

private func parseUDPFrame(_ frame: [UInt8]) -> ParsedUDPFrame? {
    guard let ethernet = EthernetHeader(frame: frame), ethernet.etherType == 0x0800 else {
        return nil
    }
    let ipStart = EthernetHeader.size
    guard frame.count >= ipStart + 20 else { return nil }
    let ipSlice = Array(frame[ipStart...])
    guard let ipv4 = IPv4Header(packet: ipSlice), ipv4.protocolNumber == 17 else {
        return nil
    }

    let udpStart = ipStart + ipv4.headerLength
    guard frame.count >= udpStart + UDPHeader.size else { return nil }
    let udpSlice = Array(frame[udpStart...])
    guard let udp = UDPHeader(datagram: udpSlice) else { return nil }

    let payloadStart = udpStart + UDPHeader.size
    let payloadEnd = udpStart + Int(udp.length)
    guard frame.count >= payloadEnd else { return nil }
    let payload = Array(frame[payloadStart..<payloadEnd])

    return ParsedUDPFrame(ethernet: ethernet, ipv4: ipv4, udp: udp, payload: payload)
}

private func waitForUDPFrame(
    in collector: FrameCollector,
    timeout: TimeInterval = 2.0,
    where predicate: (ParsedUDPFrame) -> Bool
) -> ParsedUDPFrame? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        for frame in collector.snapshot() {
            if let parsed = parseUDPFrame(frame), predicate(parsed) {
                return parsed
            }
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return nil
}

// MARK: - Tests

@Suite("SecantNetwork")
struct SecantNetworkTests {
    @Test func udpEchoViaLoopback() throws {
        let echoServer = try UDPEchoServer()
        defer { echoServer.stop() }

        let collector = FrameCollector()
        let network = try SecantNetwork(
            onFrame: collector.onFrame,
            dnsServers: [IPv4Address(127, 0, 0, 1)]
        )
        defer { network.stop() }

        let arpRequest = makeARPRequest(
            senderMAC: guestMAC,
            senderIP: guestIP,
            targetIP: gatewayIP
        )
        network.send(frame: arpRequest)
        Thread.sleep(forTimeInterval: 0.05)

        let payload = Array("hello".utf8)
        let udpFrame = makeUDPFrame(
            sourceMAC: guestMAC,
            destinationMAC: gatewayMAC,
            sourceIP: guestIP,
            sourcePort: 40_000,
            destinationIP: gatewayIP,
            destinationPort: echoServer.port,
            payload: payload
        )
        network.send(frame: udpFrame)

        let response = waitForUDPFrame(in: collector, timeout: 2.0) { parsed in
            parsed.ipv4.source == gatewayIP
                && parsed.udp.sourcePort == echoServer.port
                && parsed.ipv4.destination == guestIP
                && parsed.udp.destinationPort == 40_000
                && parsed.payload == payload
        }

        #expect(response != nil)
        if let response {
            #expect(response.ethernet.destination == guestMAC)
            #expect(response.ethernet.source == gatewayMAC)
        }
    }

    @Test func dnsPathUsesDnsPortOverride() throws {
        let dnsEchoServer = try UDPEchoServer()
        defer { dnsEchoServer.stop() }

        let collector = FrameCollector()
        let network = try SecantNetwork(
            onFrame: collector.onFrame,
            dnsServers: [IPv4Address(127, 0, 0, 1)],
            dnsPort: dnsEchoServer.port
        )
        defer { network.stop() }

        let arpRequest = makeARPRequest(
            senderMAC: guestMAC,
            senderIP: guestIP,
            targetIP: gatewayIP
        )
        network.send(frame: arpRequest)
        Thread.sleep(forTimeInterval: 0.05)

        let payload = Array("dns-query".utf8)
        let udpFrame = makeUDPFrame(
            sourceMAC: guestMAC,
            destinationMAC: gatewayMAC,
            sourceIP: guestIP,
            sourcePort: 12_345,
            destinationIP: dnsVisibleIP,
            destinationPort: 53,
            payload: payload
        )
        network.send(frame: udpFrame)

        let response = waitForUDPFrame(in: collector, timeout: 2.0) { parsed in
            parsed.ipv4.source == dnsVisibleIP
                && parsed.udp.sourcePort == 53
                && parsed.ipv4.destination == guestIP
                && parsed.udp.destinationPort == 12_345
                && parsed.payload == payload
        }

        #expect(response != nil)
    }

    @Test func stopIsIdempotentAndSendAfterStopIsIgnored() throws {
        let collector = FrameCollector()
        let network = try SecantNetwork(onFrame: collector.onFrame, dnsServers: [])

        network.stop()
        network.stop()

        let arpRequest = makeARPRequest(
            senderMAC: guestMAC,
            senderIP: guestIP,
            targetIP: gatewayIP
        )
        network.send(frame: arpRequest)

        let payload = Array("ignored".utf8)
        let udpFrame = makeUDPFrame(
            sourceMAC: guestMAC,
            destinationMAC: gatewayMAC,
            sourceIP: guestIP,
            sourcePort: 40_001,
            destinationIP: gatewayIP,
            destinationPort: 9_999,
            payload: payload
        )
        network.send(frame: udpFrame)

        Thread.sleep(forTimeInterval: 0.1)
        #expect(collector.snapshot().isEmpty)
    }

    @Test func resolvConfParsingExtractsIPv4Nameservers() {
        let sample = """
        nameserver 192.168.1.1
        # a comment
        nameserver 2001:4860:4860::8888
        """
        let servers = SecantNetwork.parseResolvConf(contents: sample)
        #expect(servers == [IPv4Address(192, 168, 1, 1)])
    }
}
