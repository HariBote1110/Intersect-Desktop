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
    /// The peer closed the connection, or the call ran past its deadline.
    case disconnected
}

// MARK: - Client

/// A blocking QMP (JSON, one object per line) client over a UNIX socket.
///
/// The receiver buffers incoming bytes and hands them out line by line. Events
/// that arrive while a command is in flight are queued and can be collected
/// later with `drainEvents()`.
public final class QMPClient: @unchecked Sendable {

    /// The longest line the client accepts before it gives up on the peer.
    private static let maximumLineLength = 1 << 20

    private let socketPath: URL
    /// How long one `connect()` or `execute()` call may take in total, in seconds.
    private let timeout: TimeInterval

    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var receiveBuffer = Data()
    private var pendingEvents: [QMPEvent] = []
    private var nextIdentifier = 1

    public init(socketPath: URL, timeout: TimeInterval = 10) {
        self.socketPath = socketPath
        self.timeout = timeout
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

        let deadline = makeDeadline()
        let handle = try openSocket(deadline: deadline)
        descriptor = handle
        receiveBuffer.removeAll(keepingCapacity: true)

        do {
            let greeting = try readLine(deadline: deadline)
            try parseGreeting(greeting)

            let identifier = takeIdentifier()
            try write(makeRequest(command: "qmp_capabilities", arguments: nil, identifier: identifier), deadline: deadline)

            let reply = try waitForReply(identifier: identifier, deadline: deadline)
            guard case .object = reply else {
                throw QMPError.protocolViolation("return value of qmp_capabilities must be an object")
            }
        } catch {
            closeLocked()
            throw error
        }
    }

    /// Sends one command and returns its `return` value, queueing any events that
    /// arrive in the meantime.
    ///
    /// The connection is kept when the command is rejected (`.commandFailed`) and
    /// closed when the transport or the protocol is at fault, so that `connect()`
    /// can start again from a clean state.
    public func execute(_ command: String, arguments: [String: QMPValue]? = nil) throws -> QMPValue {
        lock.lock()
        defer { lock.unlock() }

        guard descriptor >= 0 else { throw QMPError.disconnected }

        if let arguments, let reason = QMPClient.nonFiniteReason(in: .object(arguments)) {
            throw QMPError.protocolViolation(reason)
        }

        let deadline = makeDeadline()
        let identifier = takeIdentifier()
        let request = makeRequest(command: command, arguments: arguments, identifier: identifier)

        do {
            try write(request, deadline: deadline)
            return try waitForReply(identifier: identifier, deadline: deadline)
        } catch let error as QMPError {
            switch error {
            case .disconnected, .protocolViolation:
                closeLocked()
            case .commandFailed, .connectionFailed:
                break
            }
            throw error
        }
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

        closeLocked()
    }

    private func closeLocked() {
        guard descriptor >= 0 else { return }
        Darwin.shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
        descriptor = -1
        receiveBuffer.removeAll()
    }

    // MARK: Deadlines

    /// The instant by which the current call must have finished, in nanoseconds.
    private func makeDeadline() -> Int64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let span = UInt64(max(0, timeout) * 1_000_000_000)
        guard now < UInt64(Int64.max) - span else { return Int64.max }
        return Int64(now) + Int64(span)
    }

    /// The seconds left before `deadline`, or `nil` when it has passed.
    private func remaining(until deadline: Int64) -> TimeInterval? {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        let left = deadline - now
        guard left > 0 else { return nil }
        return Double(left) / 1_000_000_000
    }

    /// Asks the kernel to give up on a single read or write once the call's
    /// remaining time is spent. The deadline check in the loops is what actually
    /// ends a peer that keeps trickling bytes.
    private func applySocketTimeouts(_ handle: Int32, remaining: TimeInterval) {
        let microseconds = max(1, Int32(min(remaining * 1_000_000, Double(Int32.max))))
        var value = timeval(tv_sec: Int(microseconds / 1_000_000), tv_usec: microseconds % 1_000_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &value, size)
        _ = setsockopt(handle, SOL_SOCKET, SO_SNDTIMEO, &value, size)
    }

    // MARK: Socket plumbing

    private func openSocket(deadline: Int64) throws -> Int32 {
        let handle = socket(AF_UNIX, SOCK_STREAM, 0)
        guard handle >= 0 else {
            throw QMPError.connectionFailed(errno: errno)
        }

        applySocketTimeouts(handle, remaining: remaining(until: deadline) ?? 0)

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

    private func write(_ line: String, deadline: Int64) throws {
        let bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            guard let left = remaining(until: deadline) else { throw QMPError.disconnected }
            applySocketTimeouts(descriptor, remaining: left)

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

    /// Reads one newline-terminated line, waiting for more bytes as needed. The
    /// line may not grow past `maximumLineLength`.
    private func readLine(deadline: Int64) throws -> String {
        while true {
            if let end = receiveBuffer.firstIndex(of: 0x0A) {
                let lineData = receiveBuffer[receiveBuffer.startIndex..<end]
                receiveBuffer.removeSubrange(receiveBuffer.startIndex...end)
                guard lineData.count <= Self.maximumLineLength else {
                    throw QMPError.protocolViolation("line longer than \(Self.maximumLineLength) bytes")
                }
                return String(decoding: lineData, as: UTF8.self)
            }

            guard receiveBuffer.count <= Self.maximumLineLength else {
                throw QMPError.protocolViolation("line longer than \(Self.maximumLineLength) bytes")
            }

            guard let left = remaining(until: deadline) else { throw QMPError.disconnected }
            applySocketTimeouts(descriptor, remaining: left)

            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 {
                receiveBuffer.append(contentsOf: chunk[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                // A closed peer, a timeout and a hard error all mean the call cannot
                // finish; the loop above reports the deadline precisely.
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
    /// and discarding replies to other identifiers along the way.
    ///
    /// An `error` without an identifier belongs to the current request: QEMU does
    /// not attach an identifier to errors it raises while parsing a request.
    private func waitForReply(identifier: Int, deadline: Int64) throws -> QMPValue {
        while true {
            let line = try readLine(deadline: deadline)
            let value = try QMPClient.decode(line)

            guard case .object(let object) = value else {
                throw QMPError.protocolViolation("expected a JSON object, got \(line)")
            }

            if let event = try makeEvent(from: object) {
                pendingEvents.append(event)
                continue
            }

            let hasIdentifier = object["id"] != nil
            let isMine = matches(identifier: identifier, object: object)

            if let error = object["error"] {
                if hasIdentifier && !isMine { continue }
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
            if hasIdentifier && !isMine { continue }
            guard isMine else {
                throw QMPError.protocolViolation("return value without a matching id: \(line)")
            }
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

    // MARK: Validation

    /// Explains why a value cannot be written as JSON, or returns `nil` when it can.
    private static func nonFiniteReason(in value: QMPValue) -> String? {
        switch value {
        case .number(let number):
            return number.isFinite ? nil : "non-finite number"
        case .array(let elements):
            return elements.lazy.compactMap { nonFiniteReason(in: $0) }.first
        case .object(let members):
            return members.values.lazy.compactMap { nonFiniteReason(in: $0) }.first
        case .null, .bool, .string:
            return nil
        }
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
