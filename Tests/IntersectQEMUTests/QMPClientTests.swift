import Foundation
import Testing
import IntersectQEMU

// MARK: - Socket helpers

/// A short path directly under /tmp, well below the UNIX socket limit.
private func makeSocketPath() -> String {
    "/tmp/qmp-\(UUID().uuidString.prefix(8)).sock"
}

private struct SocketFailure: Error {
    let operation: String
    let code: Int32
}

private func openListeningSocket(path: String) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
        throw SocketFailure(operation: "socket", code: errno)
    }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

    let pathBytes = Array(path.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        Darwin.close(descriptor)
        throw SocketFailure(operation: "bind", code: ENAMETOOLONG)
    }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: pathBytes)
    }

    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
            bind(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0 else {
        let code = errno
        Darwin.close(descriptor)
        throw SocketFailure(operation: "bind", code: code)
    }

    guard listen(descriptor, 4) == 0 else {
        let code = errno
        Darwin.close(descriptor)
        throw SocketFailure(operation: "listen", code: code)
    }

    return descriptor
}

/// Stops a write to a closed peer from raising SIGPIPE in the test process.
private func disableSigPipe(fd: Int32) {
    var isOn: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &isOn, socklen_t(MemoryLayout<Int32>.size))
}

private func writeAll(fd: Int32, data: Data) -> Bool {
    let bytes = [UInt8](data)
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { raw -> Int in
            Darwin.write(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
        }
        if written > 0 {
            offset += written
        } else if written < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

// MARK: - Line buffering

private struct SocketLineReader {
    private var buffer = Data()

    mutating func readLine(fd: Int32) -> String? {
        while true {
            if let index = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<index]
                buffer.removeSubrange(buffer.startIndex...index)
                return String(decoding: lineData, as: UTF8.self)
            }

            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }
}

// MARK: - Fake QMP server

/// Records the request lines the fake server received, from any thread.
private final class RequestLog: @unchecked Sendable {
    private let condition = NSCondition()
    private var entries: [String] = []

    func append(_ line: String) {
        condition.lock()
        entries.append(line)
        condition.broadcast()
        condition.unlock()
    }

    var lines: [String] {
        condition.lock()
        defer { condition.unlock() }
        return entries
    }

    /// Waits until at least `count` lines have arrived, or `timeout` passes.
    func waitForCount(_ count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while entries.count < count {
            if !condition.wait(until: deadline) { break }
        }
        return entries.count >= count
    }
}

/// Counts accepted connections, from any thread.
private final class ConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private func jsonLine(_ object: Any) -> String? {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object),
          let text = String(data: data, encoding: .utf8) else {
        return nil
    }
    return text
}

private func jsonObject(_ line: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
}

/// One accepted connection in the fake server.
private struct FakeSession {
    let fd: Int32
    let log: RequestLog
    private var reader = SocketLineReader()

    init(fd: Int32, log: RequestLog) {
        self.fd = fd
        self.log = log
    }

    func send(_ line: String) {
        _ = writeAll(fd: fd, data: Data((line + "\n").utf8))
    }

    mutating func readRequest() -> [String: Any]? {
        guard let line = reader.readLine(fd: fd) else { return nil }
        log.append(line)
        return jsonObject(line)
    }

    func reply(to request: [String: Any], value: Any) {
        var payload: [String: Any] = ["return": value]
        if let identifier = request["id"] {
            payload["id"] = identifier
        }
        if let line = jsonLine(payload) {
            send(line)
        }
    }

    func replyError(to request: [String: Any], errorClass: String, description: String) {
        var payload: [String: Any] = ["error": ["class": errorClass, "desc": description]]
        if let identifier = request["id"] {
            payload["id"] = identifier
        }
        if let line = jsonLine(payload) {
            send(line)
        }
    }
}

/// Tells a fake server's accept loop to finish.
private final class StopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    func request() {
        lock.lock()
        requested = true
        lock.unlock()
    }

    var isRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }
}

/// A UNIX-socket QMP stand-in that runs on its own thread.
private final class FakeQMPServer: @unchecked Sendable {
    private let stopSignal: StopSignal
    private let thread: Thread

    init(path: String, handler: @escaping @Sendable (Int32) -> Void) throws {
        try? FileManager.default.removeItem(atPath: path)
        let descriptor = try openListeningSocket(path: path)
        let signal = StopSignal()
        self.stopSignal = signal
        // The loop polls with a timeout instead of blocking in accept(): closing or shutting
        // down a listening socket does not reliably wake a blocked accept() on macOS, so a
        // stopped server's thread could go on serving a later test's connections. The thread
        // closes the listening socket itself, once it has stopped accepting.
        self.thread = Thread {
            while !signal.isRequested {
                var watched = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&watched, 1, 50) > 0 else { continue }
                let connection = accept(descriptor, nil, nil)
                if connection < 0 { continue }
                disableSigPipe(fd: connection)
                handler(connection)
                Darwin.close(connection)
            }
            Darwin.close(descriptor)
        }
        thread.start()
    }

    func stop() {
        stopSignal.request()
    }
}

// MARK: - connect

@Suite("QMPClient connect")
struct QMPClientConnectTests {

    @Test("connect reads the greeting and negotiates capabilities")
    func connectNegotiatesCapabilities() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(
                #"{"QMP": {"version": {"qemu": {"major": 9, "minor": 2, "micro": 0}, "package": "fake"}, "capabilities": ["oob"]}}"#
            )
            guard let request = session.readRequest() else { return }
            session.reply(to: request, value: [String: Any]())
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()

        let recorded = try #require(requests.lines.first.flatMap { jsonObject($0) })
        #expect(recorded["execute"] as? String == "qmp_capabilities")
        #expect(recorded["arguments"] == nil)
        #expect(recorded["id"] as? NSNumber != nil)
    }
}

// MARK: - execute

@Suite("QMPClient execute")
struct QMPClientExecuteTests {

    @Test("execute sends execute, arguments and a sequential id, and returns the matching reply")
    func executeSendsArgumentsAndIdentifier() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            session.reply(to: command, value: "done")
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()
        let result = try client.execute(
            "human-monitor-command",
            arguments: ["command-line": .string("info status")]
        )
        #expect(result == .string("done"))

        let lines = requests.lines
        #expect(lines.count == 2)
        let capabilities = try #require(jsonObject(lines[0]))
        let command = try #require(jsonObject(lines[1]))

        #expect(command["execute"] as? String == "human-monitor-command")
        let arguments = try #require(command["arguments"] as? [String: Any])
        #expect(arguments["command-line"] as? String == "info status")

        let capabilitiesID = try #require(capabilities["id"] as? NSNumber)
        let commandID = try #require(command["id"] as? NSNumber)
        #expect(commandID.intValue == capabilitiesID.intValue + 1)
    }

    @Test("a command without arguments omits the arguments member")
    func executeWithoutArgumentsOmitsThem() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            session.reply(to: command, value: ["running": true, "status": "running"])
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()
        let result = try client.execute("query-status")

        #expect(result == .object(["running": .bool(true), "status": .string("running")]))
        let command = try #require(requests.lines.last.flatMap { jsonObject($0) })
        #expect(command["execute"] as? String == "query-status")
        #expect(command["arguments"] == nil)
    }

    @Test("replies whose id does not match the request are ignored")
    func executeIgnoresOtherIdentifiers() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }

            var stale: [String: Any] = ["return": "stale"]
            if let identifier = command["id"] as? NSNumber {
                stale["id"] = NSNumber(value: identifier.intValue + 1000)
            }
            if let line = jsonLine(stale) {
                session.send(line)
            }
            session.reply(to: command, value: "fresh")
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()
        let result = try client.execute("query-status")

        #expect(result == .string("fresh"))
    }

    @Test("an error reply becomes commandFailed with the class and description")
    func executeReportsCommandFailed() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            session.replyError(
                to: command,
                errorClass: "GenericError",
                description: "Could not open '/nope'"
            )
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute(
                "human-monitor-command",
                arguments: ["command-line": .string("quit")]
            )
        } catch {
            thrown = error
        }

        #expect(
            (thrown as? QMPError)
                == .commandFailed(class: "GenericError", desc: "Could not open '/nope'")
        )
    }
}

// MARK: - events

@Suite("QMPClient events")
struct QMPClientEventTests {

    @Test("events arriving before a reply are queued until drainEvents")
    func eventsBeforeReplyAreDrained() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }

            session.send(
                #"{"event": "STOP", "data": {"reason": "guest-shutdown"}, "timestamp": {"seconds": 12, "microseconds": 34}}"#
            )
            session.send(#"{"event": "RESUME"}"#)
            session.reply(to: command, value: ["running": true])
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()
        #expect(client.drainEvents().isEmpty)

        let result = try client.execute("query-status")
        #expect(result == .object(["running": .bool(true)]))

        let events = client.drainEvents()
        #expect(events.count == 2)
        #expect(events.first?.name == "STOP")
        #expect(events.first?.data == QMPValue.object(["reason": .string("guest-shutdown")]))
        #expect(events.last?.name == "RESUME")
        #expect(events.last?.data == nil)

        #expect(client.drainEvents().isEmpty)
    }
}

// MARK: - transport failures

@Suite("QMPClient transport failures")
struct QMPClientTransportTests {

    @Test("a server that closes the connection surfaces as disconnected")
    func closedConnectionIsDisconnected() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            // Read the command and close without replying.
            _ = session.readRequest()
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute("query-status")
        } catch {
            thrown = error
        }

        #expect((thrown as? QMPError) == .disconnected)
    }

    @Test("connecting with no server at the path reports connectionFailed")
    func missingServerIsConnectionFailed() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        var thrown: (any Error)?
        do {
            try client.connect()
        } catch {
            thrown = error
        }

        #expect((thrown as? QMPError) == .connectionFailed(errno: ENOENT))
    }
}

// MARK: - deadlines

@Suite("QMPClient deadlines")
struct QMPClientDeadlineTests {

    @Test("a server that never answers makes connect fail with disconnected near the timeout")
    func silentServerTimesOut() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        // Accept the connection and stay silent, so the greeting never arrives.
        let server = try FakeQMPServer(path: path) { connection in
            while true {
                var byte: UInt8 = 0
                let count = Darwin.read(connection, &byte, 1)
                if count <= 0 && !(count < 0 && errno == EINTR) { break }
            }
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 0.5)
        defer { client.close() }

        let started = Date()
        var thrown: (any Error)?
        do {
            try client.connect()
        } catch {
            thrown = error
        }
        let elapsed = Date().timeIntervalSince(started)

        #expect((thrown as? QMPError) == .disconnected)
        #expect(elapsed >= 0.4)
        #expect(elapsed < 3.0)
    }

    @Test("a server trickling harmless bytes still ends the whole call near the timeout")
    func tricklingServerStillTimesOut() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        // One byte every 20 ms, far shorter than the timeout, but never a newline.
        let server = try FakeQMPServer(path: path) { connection in
            for _ in 0..<400 {
                var byte = UInt8(ascii: " ")
                let written = Darwin.write(connection, &byte, 1)
                if written <= 0 { return }
                usleep(20_000)
            }
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 0.5)
        defer { client.close() }

        let started = Date()
        var thrown: (any Error)?
        do {
            try client.connect()
        } catch {
            thrown = error
        }
        let elapsed = Date().timeIntervalSince(started)

        #expect((thrown as? QMPError) == .disconnected)
        #expect(elapsed >= 0.4)
        #expect(elapsed < 3.0)
    }
}

// MARK: - line limit

@Suite("QMPClient line limit")
struct QMPClientLineLimitTests {

    @Test("a line longer than 1 MiB without a newline violates the protocol")
    func oversizedLineIsProtocolViolation() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            _ = command

            // 1 MiB plus a little, with no newline anywhere.
            let junk = Data(repeating: UInt8(ascii: "x"), count: 1_048_640)
            guard writeAll(fd: connection, data: junk) else { return }

            // Keep the connection open so a timeout cannot be mistaken for the answer.
            var byte: UInt8 = 0
            while true {
                let count = Darwin.read(connection, &byte, 1)
                if count <= 0 && !(count < 0 && errno == EINTR) { break }
            }
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute("query-status")
        } catch {
            thrown = error
        }

        guard case .protocolViolation = (thrown as? QMPError) else {
            Issue.record("expected a protocol violation, got \(String(describing: thrown))")
            return
        }
    }
}

// MARK: - reply matching

@Suite("QMPClient reply matching")
struct QMPClientReplyMatchingTests {

    @Test("an error reply for another id is skipped and the matching return is used")
    func strayErrorIsDiscarded() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }

            var stray: [String: Any] = ["error": ["class": "GenericError", "desc": "stale"]]
            if let identifier = command["id"] as? NSNumber {
                stray["id"] = NSNumber(value: identifier.intValue + 1000)
            }
            if let line = jsonLine(stray) {
                session.send(line)
            }
            session.reply(to: command, value: "fresh")
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
        defer { client.close() }

        try client.connect()
        let result = try client.execute("query-status")

        #expect(result == .string("fresh"))
    }

    @Test("an error reply without an id fails the current command")
    func errorWithoutIdentifierFails() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            _ = command
            session.send(#"{"error": {"class": "GenericError", "desc": "parse error"}}"#)
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute("query-status")
        } catch {
            thrown = error
        }

        #expect((thrown as? QMPError) == .commandFailed(class: "GenericError", desc: "parse error"))
    }
}

// MARK: - recovery

@Suite("QMPClient recovery")
struct QMPClientRecoveryTests {

    @Test("after a disconnection, connect reattaches and the next execute succeeds")
    func reconnectsAfterDisconnection() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let connections = ConnectionCounter()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }

            if connections.next() == 1 {
                // Drop the first connection without answering.
                return
            }
            session.reply(to: command, value: "second")
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute("query-status")
        } catch {
            thrown = error
        }
        #expect((thrown as? QMPError) == .disconnected)

        try client.connect()
        let result = try client.execute("query-status")
        #expect(result == .string("second"))
    }

    @Test("after commandFailed the connection stays usable")
    func connectionSurvivesCommandFailure() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let failing = session.readRequest() else { return }
            session.replyError(to: failing, errorClass: "GenericError", description: "no such device")
            guard let command = session.readRequest() else { return }
            session.reply(to: command, value: "still here")
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
        defer { client.close() }

        try client.connect()

        var thrown: (any Error)?
        do {
            _ = try client.execute("device_del", arguments: ["id": .string("nope")])
        } catch {
            thrown = error
        }
        #expect((thrown as? QMPError) == .commandFailed(class: "GenericError", desc: "no such device"))

        let result = try client.execute("query-status")
        #expect(result == .string("still here"))
    }
}

// MARK: - non-finite arguments

@Suite("QMPClient non-finite arguments")
struct QMPClientNonFiniteArgumentTests {

    @Test("NaN and infinity arguments are rejected without sending anything")
    func nonFiniteNumbersAreRejected() throws {
        for value in [Double.nan, Double.infinity, -Double.infinity] {
            let path = makeSocketPath()
            defer { try? FileManager.default.removeItem(atPath: path) }

            let requests = RequestLog()
            let server = try FakeQMPServer(path: path) { connection in
                var session = FakeSession(fd: connection, log: requests)
                session.send(#"{"QMP": {}}"#)
                guard let capabilities = session.readRequest() else { return }
                session.reply(to: capabilities, value: [String: Any]())
                guard let command = session.readRequest() else { return }
                session.reply(to: command, value: true)
            }
            defer { server.stop() }

            let client = QMPClient(socketPath: URL(fileURLWithPath: path), timeout: 5)
            defer { client.close() }

            try client.connect()

            var thrown: (any Error)?
            do {
                _ = try client.execute("set-value", arguments: ["value": .number(value)])
            } catch {
                thrown = error
            }

            #expect((thrown as? QMPError) == .protocolViolation("non-finite number"))
            // Only the capabilities negotiation reached the server. The server logs each
            // request before it replies, but wait (bounded) for its log rather than assume.
            #expect(requests.waitForCount(1, timeout: 30))
            #expect(requests.lines.count == 1)
        }
    }
}

// MARK: - QMPValue JSON round trip

@Suite("QMPValue JSON round trip")
struct QMPValueRoundTripTests {

    @Test("nested values, numbers, null, booleans and escaped strings survive the round trip")
    func valuesRoundTripThroughArgumentsAndReply() throws {
        let path = makeSocketPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let requests = RequestLog()
        let server = try FakeQMPServer(path: path) { connection in
            var session = FakeSession(fd: connection, log: requests)
            session.send(#"{"QMP": {}}"#)
            guard let capabilities = session.readRequest() else { return }
            session.reply(to: capabilities, value: [String: Any]())
            guard let command = session.readRequest() else { return }
            // Echo the arguments back, so the client decodes its own encoding.
            session.reply(to: command, value: command["arguments"] ?? [String: Any]())
        }
        defer { server.stop() }

        let client = QMPClient(socketPath: URL(fileURLWithPath: path))
        defer { client.close() }

        let value = QMPValue.object([
            "null": .null,
            "bool": .bool(true),
            "false": .bool(false),
            "number": .number(3.5),
            "integer": .number(42),
            "negative": .number(-0.25),
            "string": .string("quote \" backslash \\ tab \t newline \n 日本語 🌏"),
            "empty": .string(""),
            "array": .array([.null, .bool(false), .string("a,b"), .object([:])]),
            "nested": .object([
                "deep": .array([.number(1), .object(["key": .string("value")])])
            ])
        ])

        try client.connect()
        let result = try client.execute("echo", arguments: ["value": value])

        #expect(result == .object(["value": value]))
    }
}
