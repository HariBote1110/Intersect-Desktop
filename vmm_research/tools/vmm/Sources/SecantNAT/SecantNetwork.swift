import Darwin
import Foundation

/// Host-side bridge for `NATCore`.
///
/// A dedicated thread owns the `NATCore` instance and every socket. Frames from the guest are
/// queued through a pipe and drained on that thread, keeping the core pure and single-threaded.
public final class SecantNetwork: @unchecked Sendable {
    private let onFrame: @Sendable ([UInt8]) -> Void
    private let dnsPort: UInt16

    private let lock = NSLock()
    private var queuedFrames: [[UInt8]] = []
    private var stopped = false

    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1

    private var thread: Thread?

    private struct UDPFlowState {
        var socketFD: Int32
        var lastActivity: Date
        let isDNS: Bool
    }

    private struct OutstandingEcho: Hashable {
        let source: IPv4Address
        let identifier: UInt16
        let sequence: UInt16
    }

    private struct EchoRequest {
        let visibleAddress: IPv4Address
        let sentAt: Date
    }

    /// Creates a network bridge.
    ///
    /// - Parameters:
    ///   - onFrame: Called on the network thread when a frame should be delivered to the guest.
    ///   - dnsServers: IPv4 DNS servers in order. `nil` reads `/etc/resolv.conf`.
    public convenience init(onFrame: @escaping @Sendable ([UInt8]) -> Void, dnsServers: [IPv4Address]? = nil) throws {
        try self.init(onFrame: onFrame, dnsServers: dnsServers, dnsPort: 53)
    }

    /// Internal initialiser used by tests to redirect DNS to a non-standard port.
    init(onFrame: @escaping @Sendable ([UInt8]) -> Void, dnsServers: [IPv4Address]? = nil, dnsPort: UInt16) throws {
        self.onFrame = onFrame
        self.dnsPort = dnsPort

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.wakeReadFD = fds[0]
        self.wakeWriteFD = fds[1]
        Self.setNonBlocking(fd: self.wakeReadFD)
        Self.setNonBlocking(fd: self.wakeWriteFD)
        Self.setCloseOnExec(fd: self.wakeReadFD)
        Self.setCloseOnExec(fd: self.wakeWriteFD)

        let servers = dnsServers ?? Self.parseResolvConf(contents: (try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)) ?? "")
        let thread = Thread { [weak self] in
            self?.run(servers: servers)
        }
        thread.name = "SecantNetwork"
        thread.qualityOfService = .userInitiated
        self.thread = thread
        thread.start()
    }

    deinit {
        stop()
    }

    /// Enqueues a guest frame for processing. Safe to call from any thread.
    public func send(frame: [UInt8]) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        queuedFrames.append(frame)
        let writeFD = wakeWriteFD
        lock.unlock()

        if writeFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(writeFD, &byte, 1)
        }
    }

    /// Stops the network thread and closes all sockets. Idempotent.
    public func stop() {
        let threadToJoin: Thread?

        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let writeFD = wakeWriteFD
        threadToJoin = thread
        lock.unlock()

        if writeFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(writeFD, &byte, 1)
        }

        if let threadToJoin, !threadToJoin.isExecuting || !Thread.isMainThread || threadToJoin != Thread.current {
            // Join from other threads; avoid joining self.
            if threadToJoin != Thread.current {
                while !threadToJoin.isFinished {
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
        }

        lock.lock()
        thread = nil
        lock.unlock()
    }

    // MARK: - Thread loop

    private func run(servers: [IPv4Address]) {
        let core = NATCore(dnsServers: servers)
        var udpFlows: [UDPFlowKey: UDPFlowState] = [:]
        var fdToUDPKey: [Int32: UDPFlowKey] = [:]
        var icmpFD: Int32 = -1
        var outstandingEchoes: [OutstandingEcho: EchoRequest] = [:]

        icmpFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        if icmpFD >= 0 {
            Self.setNonBlocking(fd: icmpFD)
            Self.setCloseOnExec(fd: icmpFD)
        }

        core.onOutbound = { [weak self] outbound in
            guard let self else { return }
            self.handleOutbound(
                outbound,
                core: core,
                udpFlows: &udpFlows,
                fdToUDPKey: &fdToUDPKey,
                icmpFD: icmpFD,
                outstandingEchoes: &outstandingEchoes
            )
        }

        while true {
            let shouldStop = self.isStopped()
            if shouldStop {
                break
            }

            let frames = dequeueFrames()
            for frame in frames {
                let responses = core.handleGuestFrame(frame)
                for response in responses {
                    onFrame(response)
                }
            }

            reapExpiredFlows(udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
            reapExpiredEchoes(outstandingEchoes: &outstandingEchoes)

            var pollFDs: [pollfd] = []
            pollFDs.append(pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0))
            for fd in fdToUDPKey.keys.sorted() {
                pollFDs.append(pollfd(fd: fd, events: Int16(POLLIN), revents: 0))
            }
            if icmpFD >= 0 {
                pollFDs.append(pollfd(fd: icmpFD, events: Int16(POLLIN), revents: 0))
            }

            let pollResult = pollFDs.withUnsafeMutableBufferPointer { buffer -> Int32 in
                guard let base = buffer.baseAddress else { return 0 }
                return poll(base, nfds_t(buffer.count), 1000)
            }

            if pollResult < 0 {
                if errno == EINTR {
                    continue
                }
                continue
            }

            for pfd in pollFDs where (pfd.revents & Int16(POLLIN)) != 0 {
                if pfd.fd == wakeReadFD {
                    drainWakePipe()
                } else if pfd.fd == icmpFD {
                    readICMPEcho(fd: icmpFD, core: core, outstandingEchoes: &outstandingEchoes)
                } else if let key = fdToUDPKey[pfd.fd] {
                    readUDPFlow(fd: pfd.fd, key: key, core: core, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
                }
            }
        }

        for (_, state) in udpFlows {
            if state.socketFD >= 0 {
                close(state.socketFD)
            }
        }
        udpFlows.removeAll()
        fdToUDPKey.removeAll()

        if icmpFD >= 0 {
            close(icmpFD)
        }

        closeWakePipe()
    }

    private func isStopped() -> Bool {
        lock.lock()
        let value = stopped
        lock.unlock()
        return value
    }

    private func dequeueFrames() -> [[UInt8]] {
        lock.lock()
        let frames = queuedFrames
        queuedFrames.removeAll(keepingCapacity: true)
        lock.unlock()
        return frames
    }

    private func drainWakePipe() {
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            let count = Darwin.read(wakeReadFD, &buffer, buffer.count)
            if count > 0 {
                continue
            }
            break
        }
    }

    private func closeWakePipe() {
        lock.lock()
        let readFD = wakeReadFD
        let writeFD = wakeWriteFD
        wakeReadFD = -1
        wakeWriteFD = -1
        lock.unlock()

        if readFD >= 0 { close(readFD) }
        if writeFD >= 0 { close(writeFD) }
    }

    // MARK: - Outbound handling

    private func handleOutbound(
        _ outbound: NATOutbound,
        core: NATCore,
        udpFlows: inout [UDPFlowKey: UDPFlowState],
        fdToUDPKey: inout [Int32: UDPFlowKey],
        icmpFD: Int32,
        outstandingEchoes: inout [OutstandingEcho: EchoRequest]
    ) {
        switch outbound {
        case .udp(let key, let address, let port, let payload):
            handleOutboundUDP(key: key, address: address, port: port, payload: payload, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
        case .icmpEcho(let visibleAddress, let address, let identifier, let sequence, let data):
            handleOutboundICMPEcho(
                visibleAddress: visibleAddress,
                address: address,
                identifier: identifier,
                sequence: sequence,
                data: data,
                icmpFD: icmpFD,
                outstandingEchoes: &outstandingEchoes
            )
        }
    }

    private func handleOutboundUDP(
        key: UDPFlowKey,
        address: IPv4Address,
        port: UInt16,
        payload: [UInt8],
        udpFlows: inout [UDPFlowKey: UDPFlowState],
        fdToUDPKey: inout [Int32: UDPFlowKey]
    ) {
        let now = Date()
        let isDNS = key.visibleAddress == IPv4Address(10, 0, 2, 3) && key.visiblePort == 53

        if udpFlows[key] == nil {
            if udpFlows.count >= 512 {
                evictOldestIdleFlow(udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
            }
            // Tests point DNS at a local server on another port through `dnsPort`.
            guard let fd = createConnectedUDPSocket(address: address, port: isDNS ? dnsPort : port) else {
                return
            }
            udpFlows[key] = UDPFlowState(socketFD: fd, lastActivity: now, isDNS: isDNS)
            fdToUDPKey[fd] = key
        }

        guard var state = udpFlows[key] else { return }
        let fd = state.socketFD
        let sent = payload.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return Darwin.send(fd, base, rawBuffer.count, 0)
        }
        if sent < 0 {
            closeUDPFlow(key: key, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
            return
        }
        state.lastActivity = now
        udpFlows[key] = state
    }

    private func createConnectedUDPSocket(address: IPv4Address, port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        Self.setNonBlocking(fd: fd)
        Self.setCloseOnExec(fd: fd)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let bytes = address.bytes
        addr.sin_addr = in_addr(s_addr: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        addr.sin_addr.s_addr = addr.sin_addr.s_addr.bigEndian

        let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult < 0 {
            close(fd)
            return nil
        }
        return fd
    }

    private func readUDPFlow(
        fd: Int32,
        key: UDPFlowKey,
        core: NATCore,
        udpFlows: inout [UDPFlowKey: UDPFlowState],
        fdToUDPKey: inout [Int32: UDPFlowKey]
    ) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.recv(fd, &buffer, buffer.count, 0)
        if count <= 0 {
            closeUDPFlow(key: key, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
            return
        }
        if var state = udpFlows[key] {
            state.lastActivity = Date()
            udpFlows[key] = state
        }
        let payload = Array(buffer.prefix(count))
        if let frame = core.deliverUDP(key, payload: payload) {
            onFrame(frame)
        }
    }

    private func closeUDPFlow(key: UDPFlowKey, udpFlows: inout [UDPFlowKey: UDPFlowState], fdToUDPKey: inout [Int32: UDPFlowKey]) {
        guard let state = udpFlows.removeValue(forKey: key) else { return }
        fdToUDPKey.removeValue(forKey: state.socketFD)
        if state.socketFD >= 0 {
            close(state.socketFD)
        }
    }

    private func evictOldestIdleFlow(udpFlows: inout [UDPFlowKey: UDPFlowState], fdToUDPKey: inout [Int32: UDPFlowKey]) {
        guard let (oldestKey, _) = udpFlows.min(by: { $0.value.lastActivity < $1.value.lastActivity }) else {
            return
        }
        closeUDPFlow(key: oldestKey, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
    }

    private func reapExpiredFlows(udpFlows: inout [UDPFlowKey: UDPFlowState], fdToUDPKey: inout [Int32: UDPFlowKey]) {
        let now = Date()
        let expiredKeys = udpFlows.compactMap { key, state -> UDPFlowKey? in
            let timeout: TimeInterval = state.isDNS ? 15 : 60
            return now.timeIntervalSince(state.lastActivity) >= timeout ? key : nil
        }
        for key in expiredKeys {
            closeUDPFlow(key: key, udpFlows: &udpFlows, fdToUDPKey: &fdToUDPKey)
        }
    }

    // MARK: - ICMP echo

    private func handleOutboundICMPEcho(
        visibleAddress: IPv4Address,
        address: IPv4Address,
        identifier: UInt16,
        sequence: UInt16,
        data: [UInt8],
        icmpFD: Int32,
        outstandingEchoes: inout [OutstandingEcho: EchoRequest]
    ) {
        guard icmpFD >= 0 else { return }

        var packet = [UInt8](repeating: 0, count: 8 + data.count)
        packet[0] = 8 // type: echo request
        packet[1] = 0 // code
        packet[2] = 0
        packet[3] = 0
        packet[4] = UInt8((identifier >> 8) & 0xff)
        packet[5] = UInt8(identifier & 0xff)
        packet[6] = UInt8((sequence >> 8) & 0xff)
        packet[7] = UInt8(sequence & 0xff)
        if !data.isEmpty {
            packet.replaceSubrange(8..<(8 + data.count), with: data)
        }
        let checksum = internetChecksum(packet[...])
        packet[2] = UInt8((checksum >> 8) & 0xff)
        packet[3] = UInt8(checksum & 0xff)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        let bytes = address.bytes
        let hostOrder = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        addr.sin_addr = in_addr(s_addr: hostOrder.bigEndian)

        let sent = packet.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) { addrPtr -> Int in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.sendto(icmpFD, base, rawBuffer.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent >= 0 {
            let key = OutstandingEcho(source: address, identifier: identifier, sequence: sequence)
            outstandingEchoes[key] = EchoRequest(visibleAddress: visibleAddress, sentAt: Date())
        }
    }

    private func readICMPEcho(fd: Int32, core: NATCore, outstandingEchoes: inout [OutstandingEcho: EchoRequest]) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var addr = sockaddr_in()
        var addrLen: socklen_t = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &addr) { addrPtr -> Int in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &addrLen)
            }
        }
        guard count > 0 else { return }

        let packet = Array(buffer.prefix(count))
        guard packet.count >= 20 else { return }

        // macOS SOCK_DGRAM/IPPROTO_ICMP includes the IP header.
        let versionIHL = packet[0]
        let ihl = Int(versionIHL & 0x0f) * 4
        guard ihl >= 20, packet.count >= ihl + 8 else { return }

        let icmp = Array(packet[ihl...])
        let type = icmp[0]
        guard type == 0 else { return } // echo reply

        let identifier = (UInt16(icmp[4]) << 8) | UInt16(icmp[5])
        let sequence = (UInt16(icmp[6]) << 8) | UInt16(icmp[7])
        let data = Array(icmp.dropFirst(8))

        let sourceBytes = addr.sin_addr.s_addr.bigEndian
        let source = IPv4Address(
            UInt8((sourceBytes >> 24) & 0xff),
            UInt8((sourceBytes >> 16) & 0xff),
            UInt8((sourceBytes >> 8) & 0xff),
            UInt8(sourceBytes & 0xff)
        )

        let key = OutstandingEcho(source: source, identifier: identifier, sequence: sequence)
        guard let request = outstandingEchoes.removeValue(forKey: key) else { return }

        if let frame = core.deliverEchoReply(from: request.visibleAddress, identifier: identifier, sequence: sequence, data: data) {
            onFrame(frame)
        }
    }

    private func reapExpiredEchoes(outstandingEchoes: inout [OutstandingEcho: EchoRequest]) {
        let now = Date()
        outstandingEchoes = outstandingEchoes.filter { now.timeIntervalSince($0.value.sentAt) < 10 }
    }

    // MARK: - Utilities

    private static func setNonBlocking(fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func setCloseOnExec(fd: Int32) {
        let flags = fcntl(fd, F_GETFD, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    /// Parses IPv4 `nameserver` lines from a resolv.conf-style string.
    static func parseResolvConf(contents: String) -> [IPv4Address] {
        var servers: [IPv4Address] = []
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[0] == "nameserver" else { continue }
            let addressString = String(parts[1])
            if let address = parseIPv4(addressString) {
                servers.append(address)
            }
        }
        return servers
    }

    private static func parseIPv4(_ string: String) -> IPv4Address? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(4)
        for part in parts {
            guard let value = UInt8(part), String(value) == part else { return nil }
            bytes.append(value)
        }
        return IPv4Address(bytes[0], bytes[1], bytes[2], bytes[3])
    }
}
