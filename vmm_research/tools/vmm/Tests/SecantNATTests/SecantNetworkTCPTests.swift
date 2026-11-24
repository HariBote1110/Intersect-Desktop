import Darwin
import Foundation
import Testing
@testable import SecantNAT

private final class TCPFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[UInt8]] = []

    func append(_ frame: [UInt8]) {
        lock.lock()
        storage.append(frame)
        lock.unlock()
    }

    func drain() -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        let frames = storage
        storage.removeAll(keepingCapacity: true)
        return frames
    }
}

/// A FIFO of frames with the NIC's tail-drop policy: once `depth` frames wait,
/// the newest arrival is discarded, as the USB NCM receive queue does.
private final class TailDropFrameQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let depth: Int
    private var frames: [[UInt8]] = []
    private var discarded = 0

    init(depth: Int) {
        self.depth = depth
    }

    func offer(_ frame: [UInt8]) {
        lock.lock()
        if frames.count >= depth {
            discarded += 1
        } else {
            frames.append(frame)
        }
        lock.unlock()
    }

    func drain() -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        let drained = frames
        frames.removeAll(keepingCapacity: true)
        return drained
    }

    var discardedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return discarded
    }
}

private final class TCPEchoServer: @unchecked Sendable {
    /// When set, each accepted connection is sent these bytes instead of echoing.
    private let sourceData: [UInt8]?
    private let lock = NSLock()

    init(sourceData: [UInt8]? = nil) {
        self.sourceData = sourceData
    }

    private var listeningSocket: Int32 = -1
    private var worker: Thread?
    private var storedPort: UInt16 = 0

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return storedPort
    }

    func start() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var reuse: Int32 = 1
        _ = setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listener, 4) == 0 else {
            let error = errno
            close(listener)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let queried = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listener, $0, &length)
            }
        }
        guard queried == 0 else {
            let error = errno
            close(listener)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }

        lock.lock()
        listeningSocket = listener
        storedPort = UInt16(bigEndian: actual.sin_port)
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.serve(listener)
        }
        thread.name = "SecantNAT TCP echo test server"
        worker = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        let listener = listeningSocket
        listeningSocket = -1
        lock.unlock()
        if listener >= 0 {
            shutdown(listener, SHUT_RDWR)
            close(listener)
        }
    }

    private func serve(_ listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }

            if let sourceData {
                sourceData.withUnsafeBytes { raw in
                    var sent = 0
                    while sent < raw.count {
                        let result = write(client, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                        if result <= 0 { break }
                        sent += result
                    }
                }
                shutdown(client, SHUT_RDWR)
                close(client)
                continue
            }

            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                let received = buffer.withUnsafeMutableBytes {
                    read(client, $0.baseAddress, $0.count)
                }
                if received <= 0 {
                    break
                }

                var sent = 0
                while sent < received {
                    let result = buffer.withUnsafeBytes {
                        write(client, $0.baseAddress!.advanced(by: sent), received - sent)
                    }
                    if result <= 0 {
                        break
                    }
                    sent += result
                }
                if sent < received {
                    break
                }
            }
            shutdown(client, SHUT_RDWR)
            close(client)
        }
    }
}

private let tcpGuestIP = IPv4Address(10, 0, 2, 15)
private let tcpGatewayIP = IPv4Address(10, 0, 2, 2)
private let tcpGuestMAC = MACAddress([0x52, 0x54, 0x00, 0x12, 0x34, 0x56])!
private let tcpGatewayMAC = MACAddress([0x52, 0x55, 0x0a, 0x00, 0x02, 0x02])!

private func makeGuestFrame(_ segment: TCPSegment) -> [UInt8] {
    let tcp = segment.serialise(source: tcpGuestIP, destination: tcpGatewayIP)
    let ip = buildIPv4(
        source: tcpGuestIP,
        destination: tcpGatewayIP,
        protocolNumber: 6,
        identification: 1,
        payload: tcp
    )
    return buildEthernet(destination: tcpGatewayMAC, source: tcpGuestMAC, etherType: 0x0800, payload: ip)
}

private func parseTCPFrame(_ frame: [UInt8]) -> TCPSegment? {
    guard let ethernet = EthernetHeader(frame: frame),
          ethernet.etherType == 0x0800,
          let ip = IPv4Header(packet: frame.dropFirst(EthernetHeader.size)),
          ip.protocolNumber == 6
    else {
        return nil
    }

    let packet = frame.dropFirst(EthernetHeader.size)
    let tcpStart = packet.startIndex + ip.headerLength
    let tcpEnd = packet.startIndex + Int(ip.totalLength)
    guard tcpStart <= tcpEnd, tcpEnd <= packet.endIndex else { return nil }
    return TCPSegment(
        bytes: packet[tcpStart..<tcpEnd],
        source: ip.source,
        destination: ip.destination
    )
}

private func waitForFrame(
    _ collector: TCPFrameCollector,
    timeout: TimeInterval,
    matching predicate: (TCPSegment) -> Bool
) -> TCPSegment? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        for frame in collector.drain() {
            if let segment = parseTCPFrame(frame), predicate(segment) {
                return segment
            }
        }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return nil
}

private func waitForAnyFrame(_ collector: TCPFrameCollector, timeout: TimeInterval) -> [TCPSegment] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let segments = collector.drain().compactMap(parseTCPFrame)
        if !segments.isEmpty {
            return segments
        }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return []
}

@Test func guestTCPConnectionEchoesDataAndClosedPortResets() throws {
    let server = TCPEchoServer()
    try server.start()
    defer { server.stop() }

    let collector = TCPFrameCollector()
    let network = try SecantNetwork(
        onFrame: { collector.append($0) },
        dnsServers: [],
        dnsPort: 53
    )
    defer { network.stop() }

    let arpRequest: [UInt8] = [
        0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x01,
        0x52, 0x54, 0x00, 0x12, 0x34, 0x56,
        10, 0, 2, 15,
        0, 0, 0, 0, 0, 0,
        10, 0, 2, 2
    ]
    let arpFrame = buildEthernet(
        destination: .broadcast,
        source: tcpGuestMAC,
        etherType: 0x0806,
        payload: arpRequest
    )
    network.send(frame: arpFrame)

    let guestPort: UInt16 = 41_000
    let serverPort = server.port
    let guestISN: UInt32 = 700_000
    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: guestPort,
        destinationPort: serverPort,
        sequence: guestISN,
        acknowledgement: 0,
        flags: [.syn],
        window: 65_535,
        mss: 1400
    )))

    guard let synAck = waitForFrame(collector, timeout: 2, matching: { $0.flags.contains(.syn) && $0.flags.contains(.ack) }) else {
        Issue.record("Timed out waiting for TCP SYN-ACK")
        return
    }
    #expect(synAck.acknowledgement == guestISN &+ 1)

    var guestNext = guestISN &+ 1
    var guestAcknowledgement = synAck.sequence &+ 1
    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: guestPort,
        destinationPort: serverPort,
        sequence: guestNext,
        acknowledgement: guestAcknowledgement,
        flags: [.ack],
        window: 65_535
    )))

    let data = (0..<200_000).map { UInt8(truncatingIfNeeded: ($0 * 37 + 11) & 0xff) }
    var sent = 0
    var echoed: [UInt8] = []
    // The NAT's acknowledgement of our data: the window counts from here.
    var acknowledgedByRemote = guestNext
    var remoteWindow: UInt32 = 65_535
    let deadline = Date().addingTimeInterval(5)

    while Date() < deadline && echoed.count < data.count {
        while sent < data.count && (guestNext &- acknowledgedByRemote) < remoteWindow {
            let inFlight = Int(guestNext &- acknowledgedByRemote)
            let count = min(1400, data.count - sent, Int(remoteWindow) - inFlight)
            guard count > 0 else { break }

            let chunk = Array(data[sent..<(sent + count)])
            network.send(frame: makeGuestFrame(TCPSegment(
                sourcePort: guestPort,
                destinationPort: serverPort,
                sequence: guestNext,
                acknowledgement: guestAcknowledgement,
                flags: [.ack, .psh],
                window: 65_535,
                payload: chunk
            )))
            sent += count
            guestNext = guestNext &+ UInt32(count)
        }

        for segment in waitForAnyFrame(collector, timeout: 0.01) {
            if segment.flags.contains(.rst) {
                Issue.record("Guest TCP connection was reset")
                return
            }
            if segment.flags.contains(.ack) {
                // Sequence comparisons wrap, so only move forwards.
                if Int32(bitPattern: segment.acknowledgement &- acknowledgedByRemote) > 0 {
                    acknowledgedByRemote = segment.acknowledgement
                }
                remoteWindow = UInt32(segment.window)
            }
            if !segment.payload.isEmpty {
                echoed.append(contentsOf: segment.payload)
                guestAcknowledgement = segment.sequence &+ UInt32(segment.payload.count)
                network.send(frame: makeGuestFrame(TCPSegment(
                    sourcePort: guestPort,
                    destinationPort: serverPort,
                    sequence: guestNext,
                    acknowledgement: guestAcknowledgement,
                    flags: [.ack],
                    window: 65_535
                )))
            }
            if segment.flags.contains(.fin) {
                guestAcknowledgement = segment.sequence &+ UInt32(segment.payload.count) &+ 1
                network.send(frame: makeGuestFrame(TCPSegment(
                    sourcePort: guestPort,
                    destinationPort: serverPort,
                    sequence: guestNext,
                    acknowledgement: guestAcknowledgement,
                    flags: [.ack],
                    window: 65_535
                )))
            }
        }
    }

    #expect(echoed.count == data.count)
    #expect(echoed == data)

    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: guestPort,
        destinationPort: serverPort,
        sequence: guestNext,
        acknowledgement: guestAcknowledgement,
        flags: [.fin, .ack],
        window: 65_535
    )))
    guestNext = guestNext &+ 1

    guard let fin = waitForFrame(collector, timeout: 2, matching: { $0.flags.contains(.fin) }) else {
        Issue.record("Timed out waiting for TCP FIN")
        return
    }
    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: guestPort,
        destinationPort: serverPort,
        sequence: guestNext,
        acknowledgement: fin.sequence &+ 1,
        flags: [.ack],
        window: 65_535
    )))

    let closedPort: UInt16 = 1
    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: guestPort,
        destinationPort: closedPort,
        sequence: 900_000,
        acknowledgement: 0,
        flags: [.syn],
        window: 65_535
    )))
    let reset = waitForFrame(collector, timeout: 2, matching: { $0.flags.contains(.rst) })
    #expect(reset != nil)
}

@Test func tcpRetransmissionTimeoutDoesNotTriggerExclusiveAccessConflict() throws {
    let collector = TCPFrameCollector()
    let network = try SecantNetwork(onFrame: { collector.append($0) }, dnsServers: [])
    defer { network.stop() }

    let closedPort: UInt16 = 9
    network.send(frame: makeGuestFrame(TCPSegment(
        sourcePort: 41_001,
        destinationPort: closedPort,
        sequence: 123_456,
        acknowledgement: 0,
        flags: [.syn],
        window: 65_535,
        mss: 1400
    )))
    Thread.sleep(forTimeInterval: 0.25)

    let reset = waitForFrame(collector, timeout: 2) { $0.flags.contains(.rst) }
    #expect(reset != nil, "a closed TCP port must reset the SYN")
    let deadline = Date().addingTimeInterval(1.5)
    while Date() < deadline {
        network.send(frame: makeGuestFrame(TCPSegment(
            sourcePort: 41_001,
            destinationPort: closedPort,
            sequence: 123_457,
            acknowledgement: 0,
            flags: [.syn],
            window: 65_535,
            mss: 1400
        )))
        Thread.sleep(forTimeInterval: 0.05)
    }
}

/// A guest that accepts only in-order data and ACKs every frame it takes from
/// the NCM queue, like a TCP stack without delayed ACKs.
private final class SimulatedTCPReceiver {
    let guestPort: UInt16
    let serverPort: UInt16
    let guestISN: UInt32 = 700_000
    /// The bytes the server is expected to send, in order.
    private let expected: [UInt8]
    private(set) var guestAck: UInt32 = 0
    private(set) var established = false
    private(set) var received = 0
    /// False once any delivered byte differs from `expected`.
    private(set) var intact = true

    init(guestPort: UInt16, serverPort: UInt16, expected: [UInt8]) {
        self.guestPort = guestPort
        self.serverPort = serverPort
        self.expected = expected
    }

    /// Consumes one frame and returns the ACK frames the guest sends back.
    func consume(_ frame: [UInt8]) -> [[UInt8]] {
        guard let segment = parseTCPFrame(frame), !segment.flags.contains(.rst) else { return [] }
        if segment.flags.contains(.syn) && segment.flags.contains(.ack) {
            established = true
            guestAck = segment.sequence &+ 1
            return [ack()]
        }
        guard established else { return [] }

        let length = UInt32(segment.payload.count)
        if length > 0, segment.sequence == guestAck {
            guestAck = guestAck &+ length
            // memcmp, not a per-byte loop: a debug test build would spend more time
            // on the comparison than the network does.
            let same = segment.payload.withUnsafeBufferPointer { sent in
                expected.withUnsafeBufferPointer { reference in
                    memcmp(sent.baseAddress!, reference.baseAddress!.advanced(by: received), sent.count) == 0
                }
            }
            if !same { intact = false }
            received += segment.payload.count
        }
        if segment.flags.contains(.fin), segment.sequence &+ length == guestAck {
            guestAck = guestAck &+ 1
        }
        if length > 0 || segment.flags.contains(.fin) {
            return [ack()]
        }
        return []
    }

    private func ack() -> [UInt8] {
        makeGuestFrame(TCPSegment(
            sourcePort: guestPort,
            destinationPort: serverPort,
            sequence: guestISN &+ 1,
            acknowledgement: guestAck,
            flags: [.ack],
            window: 65_535
        ))
    }

    func syn() -> [UInt8] {
        makeGuestFrame(TCPSegment(
            sourcePort: guestPort,
            destinationPort: serverPort,
            sequence: guestISN,
            acknowledgement: 0,
            flags: [.syn],
            window: 65_535,
            mss: 1400,
            windowScale: 7
        ))
    }
}

@Test func fastHostStreamReachesGuestIntactThroughNCMQueue() throws {
    let total = 128 * 1024 * 1024
    let block = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
    let blocks = total / block.count
    var data: [UInt8] = []
    data.reserveCapacity(total)
    for _ in 0..<blocks { data.append(contentsOf: block) }

    let server = TCPEchoServer(sourceData: data)
    try server.start()
    defer { server.stop() }

    let queue = TailDropFrameQueue(depth: 1024)
    let network = try SecantNetwork(onFrame: { queue.offer($0) }, dnsServers: [])
    defer { network.stop() }

    let arpRequest: [UInt8] = [
        0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x01,
        0x52, 0x54, 0x00, 0x12, 0x34, 0x56,
        10, 0, 2, 15,
        0, 0, 0, 0, 0, 0,
        10, 0, 2, 2
    ]
    network.send(frame: buildEthernet(
        destination: .broadcast,
        source: tcpGuestMAC,
        etherType: 0x0806,
        payload: arpRequest
    ))

    let receiver = SimulatedTCPReceiver(guestPort: 42_000, serverPort: server.port, expected: data)
    network.send(frame: receiver.syn())

    let handshakeDeadline = Date().addingTimeInterval(2)
    while !receiver.established && Date() < handshakeDeadline {
        for frame in queue.drain() {
            for ackFrame in receiver.consume(frame) { network.send(frame: ackFrame) }
        }
        Thread.sleep(forTimeInterval: 0.001)
    }
    guard receiver.established else {
        Issue.record("Timed out waiting for TCP SYN-ACK")
        return
    }

    let start = Date()
    let deadline = start.addingTimeInterval(10)
    while receiver.received < total && Date() < deadline {
        let frames = queue.drain()
        if frames.isEmpty {
            Thread.sleep(forTimeInterval: 0.0002)
            continue
        }
        for frame in frames {
            for ackFrame in receiver.consume(frame) { network.send(frame: ackFrame) }
        }
    }
    let elapsed = Date().timeIntervalSince(start)
    let mbPerSecond = Double(receiver.received) / elapsed / 1_000_000
    print("Host to guest end-to-end: \(receiver.received) of \(total) bytes in \(String(format: "%.2f", elapsed))s, \(String(format: "%.1f", mbPerSecond)) MB/s, NCM queue discarded \(queue.discardedCount) frames")

    #expect(receiver.received == total)
    #expect(receiver.intact)
    #expect(elapsed < 10)
}
