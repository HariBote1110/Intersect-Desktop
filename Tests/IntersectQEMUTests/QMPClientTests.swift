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
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ line: String) {
        lock.lock()
        entries.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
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

/// A UNIX-socket QMP stand-in that runs on its own thread.
private final class FakeQMPServer: @unchecked Sendable {
    private let listenFD: Int32
    private let thread: Thread

    init(path: String, handler: @escaping @Sendable (Int32) -> Void) throws {
        try? FileManager.default.removeItem(atPath: path)
        let descriptor = try openListeningSocket(path: path)
        self.listenFD = descriptor
        self.thread = Thread {
            while true {
                let connection = accept(descriptor, nil, nil)
                if connection < 0 { break }
                handler(connection)
                Darwin.close(connection)
            }
        }
        thread.start()
    }

    func stop() {
        Darwin.close(listenFD)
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
