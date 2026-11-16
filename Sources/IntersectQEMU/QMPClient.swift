import Foundation

// MARK: - Values

/// A JSON value exchanged with the QMP endpoint.
public indirect enum QMPValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([QMPValue])
    case object([String: QMPValue])
}

/// An asynchronous QMP event, such as `STOP` or `RESUME`.
public struct QMPEvent: Equatable, Sendable {
    public var name: String
    public var data: QMPValue?

    public init(name: String, data: QMPValue? = nil) {
        self.name = name
        self.data = data
    }
}

public enum QMPError: Error, Equatable, Sendable {
    /// The socket could not be created or the endpoint refused the connection.
    case connectionFailed(errno: Int32)
    /// A line was not the JSON shape QMP promises.
    case protocolViolation(String)
    case commandFailed(class: String, desc: String)
    /// The peer closed the connection, or a read timed out.
    case disconnected
}

// MARK: - Client

/// A blocking QMP (JSON, one object per line) client over a UNIX socket.
///
/// The receiver buffers incoming bytes and hands them out line by line. Events
/// that arrive while a command is in flight are queued and can be collected
/// later with `drainEvents()`.
public final class QMPClient: @unchecked Sendable {

    /// How long `connect()` and `execute()` may wait for the peer, in seconds.
    private static let timeout: TimeInterval = 10

    private let socketPath: URL

    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var receiveBuffer = Data()
    private var pendingEvents: [QMPEvent] = []
    private var nextIdentifier = 1

    public init(socketPath: URL) {
        self.socketPath = socketPath
    }

    deinit {
        close()
    }

    // MARK: Connection

    /// Connects, reads the greeting, then negotiates capabilities and waits for
    /// the acknowledgement of `qmp_capabilities`.
    public func connect() throws {
        lock.lock()
        defer { lock.unlock() }

        guard descriptor < 0 else { return }

        let handle = try openSocket()
        descriptor = handle
        receiveBuffer.removeAll(keepingCapacity: true)

        do {
            let greeting = try readLine()
            try parseGreeting(greeting)

            let identifier = takeIdentifier()
            try write(makeRequest(command: "qmp_capabilities", arguments: nil, identifier: identifier))

            let reply = try waitForReply(identifier: identifier)
            guard case .object = reply else {
                throw QMPError.protocolViolation("return value of qmp_capabilities must be an object")
            }
        } catch {
            Darwin.close(handle)
            descriptor = -1
            throw error
        }
    }

    /// Sends one command and returns its `return` value, queueing any events that
    /// arrive in the meantime.
    public func execute(_ command: String, arguments: [String: QMPValue]? = nil) throws -> QMPValue {
        lock.lock()
        defer { lock.unlock() }

        guard descriptor >= 0 else { throw QMPError.disconnected }

        let identifier = takeIdentifier()
        let request = makeRequest(command: command, arguments: arguments, identifier: identifier)
        try write(request)

        return try waitForReply(identifier: identifier)
    }

    /// Returns the events collected since the last call, oldest first.
    public func drainEvents() -> [QMPEvent] {
        lock.lock()
        defer { lock.unlock() }

        let drained = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        return drained
    }

    /// Closes the socket. Calling this more than once is harmless.
    public func close() {
        lock.lock()
        defer { lock.unlock() }

        guard descriptor >= 0 else { return }
        Darwin.shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
        descriptor = -1
        receiveBuffer.removeAll()
    }

    // MARK: Socket plumbing

    private func openSocket() throws -> Int32 {
        let handle = socket(AF_UNIX, SOCK_STREAM, 0)
        guard handle >= 0 else {
            throw QMPError.connectionFailed(errno: errno)
        }

        var timeout = timeval(
            tv_sec: Int(Self.timeout),
            tv_usec: Int32((Self.timeout - Double(Int(Self.timeout))) * 1_000_000)
        )
        _ = setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var isOn: Int32 = 1
        _ = setsockopt(handle, SOL_SOCKET, SO_NOSIGPIPE, &isOn, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let pathBytes = Array(socketPath.path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(handle)
            throw QMPError.connectionFailed(errno: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Foundation.connect(handle, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(handle)
            throw QMPError.connectionFailed(errno: code)
        }

        return handle
    }

    private func takeIdentifier() -> Int {
        let identifier = nextIdentifier
        nextIdentifier += 1
        return identifier
    }

    private func write(_ line: String) throws {
        let bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { raw -> Int in
                Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw QMPError.disconnected
            }
        }
    }

    /// Reads one newline-terminated line, waiting for more bytes as needed.
    private func readLine() throws -> String {
        while true {
            if let end = receiveBuffer.firstIndex(of: 0x0A) {
                let lineData = receiveBuffer[receiveBuffer.startIndex..<end]
                receiveBuffer.removeSubrange(receiveBuffer.startIndex...end)
                return String(decoding: lineData, as: UTF8.self)
            }

            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 {
                receiveBuffer.append(contentsOf: chunk[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                throw QMPError.disconnected
            }
        }
    }

    // MARK: Protocol

    private func makeRequest(command: String, arguments: [String: QMPValue]?, identifier: Int) -> String {
        var members: [(String, String)] = [("execute", QMPClient.encode(.string(command)))]
        if let arguments {
            members.append(("arguments", QMPClient.encode(.object(arguments))))
        }
        members.append(("id", String(identifier)))
        let body = members.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",")
        return "{\(body)}"
    }

    private func parseGreeting(_ line: String) throws {
        let value = try QMPClient.decode(line)
        guard case .object(let object) = value, object["QMP"] != nil else {
            throw QMPError.protocolViolation("expected a greeting object with a QMP member, got \(line)")
        }
    }

    /// Reads lines until the reply carrying `identifier` arrives, queueing events
    /// and skipping replies to other identifiers along the way.
    private func waitForReply(identifier: Int) throws -> QMPValue {
        while true {
            let line = try readLine()
            let value = try QMPClient.decode(line)

            guard case .object(let object) = value else {
                throw QMPError.protocolViolation("expected a JSON object, got \(line)")
            }

            if let event = try makeEvent(from: object) {
                pendingEvents.append(event)
                continue
            }

            if let error = object["error"] {
                guard case .object(let body) = error,
                      case .string(let errorClass)? = body["class"],
                      case .string(let description)? = body["desc"] else {
                    throw QMPError.protocolViolation("malformed error object: \(line)")
                }
                throw QMPError.commandFailed(class: errorClass, desc: description)
            }

            guard let returned = object["return"] else {
                throw QMPError.protocolViolation("expected return or event, got \(line)")
            }
            guard matches(identifier: identifier, object: object) else { continue }
            return returned
        }
    }

    private func matches(identifier: Int, object: [String: QMPValue]) -> Bool {
        guard case .number(let value)? = object["id"] else { return false }
        return value == Double(identifier)
    }

    private func makeEvent(from object: [String: QMPValue]) throws -> QMPEvent? {
        guard let name = object["event"] else { return nil }
        guard case .string(let eventName) = name else {
            throw QMPError.protocolViolation("event name must be a string")
        }
        return QMPEvent(name: eventName, data: object["data"])
    }

    // MARK: JSON

    private static func encode(_ value: QMPValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .number(let number):
            if number.isFinite, number == number.rounded(), abs(number) < 9e15 {
                return String(Int64(number))
            }
            return String(number)
        case .string(let text):
            return encodeString(text)
        case .array(let elements):
            return "[" + elements.map { encode($0) }.joined(separator: ",") + "]"
        case .object(let members):
            let body = members.keys.sorted().map { key in
                "\(encodeString(key)):\(encode(members[key]!))"
            }
            return "{" + body.joined(separator: ",") + "}"
        }
    }

    private static func encodeString(_ text: String) -> String {
        var escaped = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            case "\u{08}": escaped += "\\b"
            case "\u{0C}": escaped += "\\f"
            default:
                if scalar.value < 0x20 {
                    escaped += String(format: "\\u%04x", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped + "\""
    }

    private static func decode(_ line: String) throws -> QMPValue {
        guard let data = line.data(using: .utf8) else {
            throw QMPError.protocolViolation("line is not valid UTF-8")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw QMPError.protocolViolation("line is not JSON: \(line)")
        }
        return convert(parsed)
    }

    private static func convert(_ value: Any) -> QMPValue {
        switch value {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        case let text as String:
            return .string(text)
        case let elements as [Any]:
            return .array(elements.map { convert($0) })
        case let members as [String: Any]:
            return .object(members.mapValues { convert($0) })
        default:
            return .null
        }
    }
}
