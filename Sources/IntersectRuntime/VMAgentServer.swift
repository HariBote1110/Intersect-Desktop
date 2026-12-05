import Darwin
import Foundation
import SecantMachine

/// JSON-lines request received over a VM's local automation UNIX socket.
public struct VMAgentRequest: Codable, Equatable, Sendable {
    public var action: String
    public var path: String?
    public var commands: [String]?
    public var lines: Int?

    public init(action: String, path: String? = nil, commands: [String]? = nil, lines: Int? = nil) {
        self.action = action
        self.path = path
        self.commands = commands
        self.lines = lines
    }
}

/// JSON-lines response returned over a VM's local automation UNIX socket.
public struct VMAgentResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var name: String?
    public var width: Int?
    public var height: Int?
    public var path: String?
    public var logPath: String?
    public var socketPath: String?
    public var executed: Int?
    public var ignored: [String]?
    public var logs: String?

    public init(
        ok: Bool,
        error: String? = nil,
        name: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        path: String? = nil,
        logPath: String? = nil,
        socketPath: String? = nil,
        executed: Int? = nil,
        ignored: [String]? = nil,
        logs: String? = nil
    ) {
        self.ok = ok
        self.error = error
        self.name = name
        self.width = width
        self.height = height
        self.path = path
        self.logPath = logPath
        self.socketPath = socketPath
        self.executed = executed
        self.ignored = ignored
        self.logs = logs
    }
}

/// Local UNIX domain socket server (`0600`) that lets AI agents (Claude, Gemini, scripts)
/// inspect and drive a running VM via JSON-lines requests.
public final class VMAgentServer: @unchecked Sendable {
    public typealias Handler = @Sendable (VMAgentRequest) -> VMAgentResponse

    public let socketPath: String
    private let pointerFileURL: URL?
    private let handler: Handler
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var stopped = false
    private let queue = DispatchQueue(label: "intersect.vm.agent.server", qos: .userInitiated)

    /// Computes a short, deterministic `/tmp/intersect-agent-<hash>.sock` path that always
    /// fits inside macOS's 104-byte `sun_path` limit.
    public static func defaultSocketPath(for bundleURL: URL) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in bundleURL.standardizedFileURL.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "/tmp/intersect-agent-%016llx.sock", hash)
    }

    public init(socketPath: String, pointerFileURL: URL? = nil, handler: @escaping Handler) {
        self.socketPath = socketPath
        self.pointerFileURL = pointerFileURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// Starts listening on `socketPath` (owner-only `0600`) and writes `socketPath` to
    /// `pointerFileURL` when provided so clients can discover it from the VM bundle.
    public func start() throws {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() {
                raw[i] = b
            }
            raw[pathBytes.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        chmod(socketPath, 0o600)

        guard listen(fd, 8) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        lock.lock()
        listenFD = fd
        stopped = false
        lock.unlock()

        if let pointerFileURL {
            try? FileManager.default.createDirectory(
                at: pointerFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? Data((socketPath + "\n").utf8).write(to: pointerFileURL, options: .atomic)
        }

        queue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    public func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let fd = listenFD
        listenFD = -1
        lock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        unlink(socketPath)
        if let pointerFileURL {
            try? FileManager.default.removeItem(at: pointerFileURL)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                if isStopped || errno == EBADF || errno == EINVAL {
                    break
                }
                continue
            }
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            buffer.append(chunk, count: count)
            if buffer.contains(0x0A) || buffer.count > 1_048_576 {
                break
            }
        }

        let lineData: Data
        if let nl = buffer.firstIndex(of: 0x0A) {
            lineData = Data(buffer[..<nl])
        } else {
            lineData = buffer
        }

        let response: VMAgentResponse
        do {
            let request = try JSONDecoder().decode(VMAgentRequest.self, from: lineData)
            response = handler(request)
        } catch {
            response = VMAgentResponse(ok: false, error: "invalid JSON request: \(error)")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var out = try? encoder.encode(response) else { return }
        out.append(0x0A)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < out.count {
                let n = write(fd, base.advanced(by: written), out.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}
