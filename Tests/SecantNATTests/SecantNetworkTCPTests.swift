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
    /// Lose a burst of `dropBurst` consecutive data frames out of every `dropEvery`
    /// data frames on the wire, in addition to tail drop. Zero disables it.
    private let dropEvery: Int
    private let dropBurst: Int
    private var dataFrames = 0

    init(depth: Int, dropEvery: Int = 0, dropBurst: Int = 1) {
        self.depth = depth
        self.dropEvery = dropEvery
        self.dropBurst = dropBurst
    }

    func offer(_ frame: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        if dropEvery > 0, let segment = parseTCPFrame(frame), !segment.payload.isEmpty {
            let position = dataFrames % dropEvery
            dataFrames += 1
            if position < dropBurst {
                discarded += 1
                return
            }
        }
        if frames.count >= depth {
            discarded += 1
        } else {
            frames.append(frame)
        }
    }

    func drain() -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        let drained = frames
        frames.removeAll(keepingCapacity: true)
        return drained
    }

    /// Hands over the oldest frames that fit in `budget` bytes, leaving the rest queued.
    func take(budget: inout Double) -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        var index = 0
        var taken: [[UInt8]] = []
        while index < frames.count, budget >= Double(frames[index].count) {
            budget -= Double(frames[index].count)
            taken.append(frames[index])
            index += 1
        }
        frames.removeFirst(index)
        return taken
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
            // A reset connection must fail the write, not kill the test process.
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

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

private func frameSourceAddress(_ frame: [UInt8]) -> IPv4Address? {
    guard EthernetHeader(frame: frame) != nil,
          let ip = IPv4Header(packet: frame.dropFirst(EthernetHeader.size))
    else {
        return nil
    }
    return ip.source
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

/// A guest that acknowledges cumulatively. Like a real TCP stack, it keeps
/// out-of-order data within its window until the gap before it is filled, so one
/// ACK can cover everything that arrived behind a lost segment.
private final class SimulatedTCPReceiver {
    let guestPort: UInt16
    let serverPort: UInt16
    let guestISN: UInt32
    /// The bytes the server is expected to send, in order.
    private let expected: [UInt8]
    /// Sequence number of the server's first data byte (its SYN-ACK's sequence + 1).
    private var hostBase: UInt32 = 0
    private(set) var established = false
    /// Bytes delivered in order so far.
    private(set) var received = 0
    /// False once any delivered byte differs from `expected`.
    private(set) var intact = true
    /// Data segments whose bytes are all already received (the NAT's retransmissions).
    private(set) var duplicateSegments = 0
    /// Data segments that start beyond the next expected byte (a hole ahead of them).
    private(set) var outOfOrderSegments = 0
    private(set) var hostFinSeen = false
    /// Segments whose IP source is not the gateway the guest connected to.
    private(set) var wrongSourceFrames = 0
    /// Out-of-order data, keyed by its offset in the stream.
    private var buffered: [Int: [UInt8]] = [:]
    /// Stream offset just past the host's FIN, once seen.
    private var finOffset: Int?

    init(guestPort: UInt16, serverPort: UInt16, expected: [UInt8], guestISN: UInt32 = 700_000) {
        self.guestPort = guestPort
        self.serverPort = serverPort
        self.expected = expected
        self.guestISN = guestISN
    }

    /// The next byte the guest needs, as an acknowledgement number.
    var guestAck: UInt32 {
        hostBase &+ UInt32(received) &+ (hostFinSeen ? 1 : 0)
    }

    /// Consumes one frame and returns the ACK frames the guest sends back.
    func consume(_ frame: [UInt8]) -> [[UInt8]] {
        guard let segment = parseTCPFrame(frame), !segment.flags.contains(.rst) else { return [] }
        guard segment.destinationPort == guestPort, segment.sourcePort == serverPort else { return [] }
        // A guest only accepts segments from the address it connected to.
        guard frameSourceAddress(frame) == tcpGatewayIP else {
            wrongSourceFrames += 1
            return []
        }
        if segment.flags.contains(.syn) && segment.flags.contains(.ack) {
            established = true
            hostBase = segment.sequence &+ 1
            return [ack()]
        }
        guard established else { return [] }

        let length = segment.payload.count
        let offset = Int(Int32(bitPattern: segment.sequence &- hostBase))
        if length > 0 {
            accept(offset: offset, bytes: segment.payload)
        }
        if segment.flags.contains(.fin) {
            finOffset = offset + length
        }
        if let fin = finOffset, fin == received {
            hostFinSeen = true
        }
        if length > 0 || segment.flags.contains(.fin) {
            return [ack()]
        }
        return []
    }

    private func accept(offset: Int, bytes: [UInt8]) {
        let end = offset + bytes.count
        if end <= received {
            duplicateSegments += 1
        } else if offset > received {
            outOfOrderSegments += 1
            if (buffered[offset]?.count ?? 0) < bytes.count {
                buffered[offset] = bytes
            }
        } else {
            appendInOrder(bytes, from: received - offset)
            absorbBuffered()
        }
    }

    /// Moves buffered data that now continues the stream into `received`.
    private func absorbBuffered() {
        var progressed = true
        while progressed && !buffered.isEmpty {
            progressed = false
            for (offset, bytes) in buffered where offset <= received {
                buffered.removeValue(forKey: offset)
                if offset + bytes.count > received {
                    appendInOrder(bytes, from: received - offset)
                }
                progressed = true
            }
        }
    }

    /// Appends `bytes[start...]`, which begins exactly at `received`.
    private func appendInOrder(_ bytes: [UInt8], from start: Int) {
        let count = bytes.count - start
        guard received + count <= expected.count else {
            intact = false
            received += count
            return
        }
        // memcmp, not a per-byte loop: a debug test build would spend more time
        // on the comparison than the network does.
        let same = bytes.withUnsafeBufferPointer { sent in
            expected.withUnsafeBufferPointer { reference in
                memcmp(sent.baseAddress!.advanced(by: start), reference.baseAddress!.advanced(by: received), count) == 0
            }
        }
        if !same { intact = false }
        received += count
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

    /// The guest's own FIN, sent once it has the host's FIN, so the NAT retires the connection.
    func finFrame() -> [UInt8] {
        makeGuestFrame(TCPSegment(
            sourcePort: guestPort,
            destinationPort: serverPort,
            sequence: guestISN &+ 1,
            acknowledgement: guestAck,
            flags: [.fin, .ack],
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

/// Hands frames from the NCM-model queue to the guest at a fixed byte rate, as a
/// USB device that the guest drains no faster than `bytesPerSecond`.
private final class RateLimitedDrain {
    private let bytesPerSecond: Double
    private let maxBurst: Double
    private var budget: Double = 0
    private var last = Date()

    init(bytesPerSecond: Double, maxBurst: Double = 1024 * 1024) {
        self.bytesPerSecond = bytesPerSecond
        self.maxBurst = maxBurst
    }

    func frames(from queue: TailDropFrameQueue) -> [[UInt8]] {
        let now = Date()
        budget = min(budget + now.timeIntervalSince(last) * bytesPerSecond, maxBurst)
        last = now
        return queue.take(budget: &budget)
    }
}

/// Runs `downloads` back-to-back transfers of `bytesEach` from the host to a simulated
/// guest and checks that the later ones keep their speed. Each download opens a new
/// connection: on a fresh guest port, or on the same port as the one before (after its FIN).
/// Returns the throughput of each download in MB/s. The speed comparison is left to the caller,
/// which may measure again; the correctness checks here apply to every attempt.
private func runBackToBackDownloads(reusePort: Bool, downloads: Int = 3, bytesEach: Int = 32 * 1024 * 1024, dropEvery: Int = 0, dropBurst: Int = 1) async throws -> [Double] {
    let total = bytesEach
    let block = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
    var data: [UInt8] = []
    data.reserveCapacity(total)
    for _ in 0..<(total / block.count) { data.append(contentsOf: block) }

    let server = TCPEchoServer(sourceData: data)
    try server.start()
    defer { server.stop() }

    let queue = TailDropFrameQueue(depth: 1024, dropEvery: dropEvery, dropBurst: dropBurst)
    let network = try SecantNetwork(onFrame: { queue.offer($0) }, dnsServers: [])
    defer { network.stop() }

    let arpRequest: [UInt8] = [
        0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x01,
        0x52, 0x54, 0x00, 0x12, 0x34, 0x56,
        10, 0, 2, 15,
        0, 0, 0, 0, 0, 0,
        10, 0, 2, 2
    ]
    network.send(frame: buildEthernet(destination: .broadcast, source: tcpGuestMAC, etherType: 0x0806, payload: arpRequest))

    let clock = RateLimitedDrain(bytesPerSecond: 300_000_000)
    var throughputs: [Double] = []

    for index in 0..<downloads {
        let guestPort: UInt16 = reusePort ? 42_000 : UInt16(42_000 + index)
        let receiver = SimulatedTCPReceiver(
            guestPort: guestPort,
            serverPort: server.port,
            expected: data,
            guestISN: UInt32(700_000 + index * 1_000_000)
        )
        let droppedBefore = queue.discardedCount
        network.send(frame: receiver.syn())

        let handshakeDeadline = Date().addingTimeInterval(30)
        while !receiver.established && Date() < handshakeDeadline {
            for frame in clock.frames(from: queue) {
                for ackFrame in receiver.consume(frame) { network.send(frame: ackFrame) }
            }
            try await Task.sleep(nanoseconds: 200_000)
        }
        guard receiver.established else {
            Issue.record("Download \(index): timed out waiting for TCP SYN-ACK")
            return throughputs
        }

        let start = Date()
        let deadline = start.addingTimeInterval(30)
        var completedAt: Date?
        while !(receiver.received == total && receiver.hostFinSeen) && Date() < deadline {
            let frames = clock.frames(from: queue)
            if frames.isEmpty {
                try await Task.sleep(nanoseconds: 200_000)
            }
            for frame in frames {
                for ackFrame in receiver.consume(frame) { network.send(frame: ackFrame) }
            }
            if completedAt == nil && receiver.received == total {
                completedAt = Date()
            }
        }
        let elapsed = (completedAt ?? Date()).timeIntervalSince(start)
        let mbPerSecond = Double(receiver.received) / elapsed / 1_000_000
        throughputs.append(mbPerSecond)
        print("Download \(index) (port \(guestPort)): \(receiver.received) of \(total) bytes in \(String(format: "%.2f", elapsed))s, \(String(format: "%.1f", mbPerSecond)) MB/s, duplicate segments \(receiver.duplicateSegments), out-of-order segments \(receiver.outOfOrderSegments), wrong-source segments \(receiver.wrongSourceFrames), NCM queue discarded \(queue.discardedCount - droppedBefore) frames")

        #expect(receiver.received == total, "download \(index) stopped short")
        #expect(receiver.intact, "download \(index) delivered altered bytes")
        #expect(receiver.wrongSourceFrames == 0, "download \(index) sent \(receiver.wrongSourceFrames) segments from an address the guest did not connect to")
        guard receiver.received == total, receiver.hostFinSeen else { return throughputs }

        // Close the guest side so the NAT retires the connection before the next download.
        network.send(frame: receiver.finFrame())
        let closeDeadline = Date().addingTimeInterval(0.3)
        while Date() < closeDeadline {
            for frame in clock.frames(from: queue) {
                for ackFrame in receiver.consume(frame) { network.send(frame: ackFrame) }
            }
            try await Task.sleep(nanoseconds: 200_000)
        }
    }

    return throughputs
}

/// The byte-level checks of the back-to-back downloads on both port patterns. Runs in every
/// build: it asserts what arrived (byte count, content, source address), not how fast, and
/// its timeouts are generous enough that a loaded machine does not fail it.
@Test func backToBackDownloadsDeliverIntactBytesOnFreshAndReusedPorts() async throws {
    for reusePort in [false, true] {
        _ = try await runBackToBackDownloads(reusePort: reusePort, dropEvery: 1500, dropBurst: 8)
    }
}

#if !DEBUG
/// Whether every download after the first ran at least half as fast as the first.
private func keepsHalfTheFirstSpeed(_ throughputs: [Double], downloads: Int) -> Bool {
    guard throughputs.count == downloads, let first = throughputs.first else { return false }
    return throughputs.dropFirst().allSatisfy { $0 >= first * 0.5 }
}

/// A throughput benchmark, so it runs only in release builds, like the other timing
/// benchmarks in this repo (`swift test -c release --filter backToBackDownloads`).
/// Transfers are kept small so the test does not starve the timing-sensitive tests
/// that run alongside it.
///
/// The speed check compares downloads within one run, but a run can still dip below
/// the bound, so each port pattern gets up to three measurements and passes if any of
/// them meets the bound.
@Test func backToBackDownloadsKeepTheirSpeedOnFreshAndReusedPorts() async throws {
    let attempts = 3
    let downloads = 3
    for reusePort in [false, true] {
        var held = false
        for attempt in 1...attempts {
            let throughputs = try await runBackToBackDownloads(reusePort: reusePort, downloads: downloads, dropEvery: 1500, dropBurst: 8)
            if keepsHalfTheFirstSpeed(throughputs, downloads: downloads) {
                held = true
                break
            }
            print("Attempt \(attempt) (reusePort \(reusePort)) under half speed, measuring again: \(throughputs.map { String(format: "%.1f", $0) }) MB/s")
        }
        #expect(held, "reusePort \(reusePort): no attempt of \(attempts) kept later downloads at half the first one's speed")
    }
}
#endif

private final class UploadServer: @unchecked Sendable {
    private let listener: Int32
    let port: UInt16
    private let lock = NSLock()
    private var receivedBytes = 0
    private var valid = true

    init(expected: [UInt8]) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0, listen(listener, 1) == 0 else { throw POSIXError(.EIO) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var buffer = [UInt8](repeating: 0, count: 65536)
            var position = 0
            var intact = true
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                if position + count > expected.count || !expected.withUnsafeBytes({ reference in
                    buffer.withUnsafeBytes { actual in
                        memcmp(actual.baseAddress!, reference.baseAddress! + position, count) == 0
                    }
                }) {
                    intact = false
                }
                position += count
                lock.lock()
                receivedBytes = position
                valid = intact
                lock.unlock()
            }
        }
    }

    func snapshot() -> (Int, Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (receivedBytes, valid)
    }

    func stop() { shutdown(listener, SHUT_RDWR); close(listener) }
}

@Test func guestUploadThroughSecantNetwork() throws {
    let performanceRun = ProcessInfo.processInfo.environment["SECANT_PERF"] == "1"
    let total = performanceRun ? 256 * 1024 * 1024 : 8 * 1024 * 1024
    let expected = (0..<total).map { index -> UInt8 in
        var value = UInt32(index) &+ 0x9e3779b9
        value = (value ^ (value >> 16)) &* 0x85ebca6b
        value = (value ^ (value >> 13)) &* 0xc2b2ae35
        return UInt8(truncatingIfNeeded: value ^ (value >> 16))
    }
    let server = try UploadServer(expected: expected)
    defer { server.stop() }
    let collector = TCPFrameCollector()
    let sends = UploadSendCounter()
    let network = try SecantNetwork(onFrame: { collector.append($0) }, dnsServers: [], dnsPort: 53,
                                    onTCPSend: { sends.record($0) })
    defer { network.stop() }
    let port: UInt16 = 43_000
    let isn: UInt32 = 800_000
    network.send(frame: makeGuestFrame(TCPSegment(sourcePort: port, destinationPort: server.port,
        sequence: isn, acknowledgement: 0, flags: [.syn], window: 65535, mss: 1460, windowScale: 7)))
    guard let syn = waitForFrame(collector, timeout: 5, matching: { $0.flags.contains(.syn) }) else {
        Issue.record("upload handshake timed out")
        return
    }
    let scale = Int(syn.windowScale ?? 0)
    var window = UInt32(syn.window)
    var acknowledged = isn &+ 1
    var next = acknowledged
    let hostAck = syn.sequence &+ 1
    network.send(frame: makeGuestFrame(TCPSegment(sourcePort: port, destinationPort: server.port,
        sequence: next, acknowledgement: hostAck, flags: [.ack], window: 65535)))
    var sent = 0
    var acks = 0
    let start = Date()
    let deadline = start.addingTimeInterval(30)
    var lastAckProgress = start
    var retransmissionTimeout = 0.2
    var duplicateAcks = 0
    var fastRetransmissions = 0
    var timeoutRetransmissions = 0
    while Date() < deadline && server.snapshot().0 < total {
        while sent < total {
            let inFlight = Int(next &- acknowledged)
            let count = min(1460, total - sent, Int(window) - inFlight)
            if count <= 0 { break }
            let payload = Array(expected[sent..<(sent + count)])
            network.send(frame: makeGuestFrame(TCPSegment(sourcePort: port, destinationPort: server.port,
                sequence: next, acknowledgement: hostAck, flags: [.ack], window: 65535, payload: payload)))
            sent += count
            next = next &+ UInt32(count)
        }
        let frames = collector.drain()
        if frames.isEmpty { Thread.sleep(forTimeInterval: 0.0001) }
        for frame in frames {
            guard let segment = parseTCPFrame(frame), segment.flags.contains(.ack) else { continue }
            acks += 1
            if Int32(bitPattern: segment.acknowledgement &- acknowledged) > 0 {
                acknowledged = segment.acknowledgement
                lastAckProgress = Date()
                retransmissionTimeout = 0.2
                duplicateAcks = 0
            } else if segment.acknowledgement == acknowledged {
                duplicateAcks += 1
                if duplicateAcks == 3 {
                    let offset = Int(acknowledged &- (isn &+ 1))
                    if offset < sent {
                        let count = min(1460, sent - offset)
                        let payload = Array(expected[offset..<(offset + count)])
                        network.send(frame: makeGuestFrame(TCPSegment(sourcePort: port, destinationPort: server.port,
                            sequence: acknowledged, acknowledgement: hostAck, flags: [.ack], window: 65535, payload: payload)))
                        fastRetransmissions += 1
                    }
                }
            }
            window = UInt32(segment.window) << scale
        }
        let acknowledgedBytes = Int(acknowledged &- (isn &+ 1))
        if acknowledgedBytes < sent && Date().timeIntervalSince(lastAckProgress) >= retransmissionTimeout {
            var offset = acknowledgedBytes
            while offset < sent {
                let count = min(1460, sent - offset)
                let payload = Array(expected[offset..<(offset + count)])
                network.send(frame: makeGuestFrame(TCPSegment(sourcePort: port, destinationPort: server.port,
                    sequence: (isn &+ 1) &+ UInt32(offset), acknowledgement: hostAck, flags: [.ack], window: 65535, payload: payload)))
                offset += count
            }
            timeoutRetransmissions += 1
            lastAckProgress = Date()
            retransmissionTimeout = min(retransmissionTimeout * 2, 2.0)
        }
    }
    let elapsed = Date().timeIntervalSince(start)
    let (received, intact) = server.snapshot()
    let speed = Double(received) / elapsed / 1_000_000
    let (calls, bytes) = sends.snapshot()
    print("Upload: \(received) bytes, \(String(format: "%.2f", speed)) MB/s, ACKs \(acks), ACKs/MB \(Double(acks) / (Double(received) / 1_000_000)), host sends \(calls), sends/MB \(Double(calls) / (Double(received) / 1_000_000)), bytes/send \(calls == 0 ? 0 : bytes / calls), SYN window \(syn.window), scale \(scale), last window \(window), guest fast retransmits \(fastRetransmissions), timeout recovery rounds \(timeoutRetransmissions)")
    #expect(received == total)
    #expect(intact)
    #expect(fastRetransmissions == 0, "guest needed \(fastRetransmissions) fast retransmissions")
    #expect(timeoutRetransmissions == 0, "guest needed \(timeoutRetransmissions) timeout recovery rounds")
    if performanceRun {
        #expect(speed >= 18.28, "host-only upload must reach twice the 9.14 MB/s baseline")
    }
}

private final class UploadSendCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var bytes = 0

    func record(_ written: Int) {
        lock.lock()
        calls += 1
        bytes += max(written, 0)
        lock.unlock()
    }

    func snapshot() -> (Int, Int) {
        lock.lock()
        defer { lock.unlock() }
        return (calls, bytes)
    }
}
