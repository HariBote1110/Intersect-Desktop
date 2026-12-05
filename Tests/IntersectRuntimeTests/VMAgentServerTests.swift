import Darwin
import Foundation
import Testing

@testable import IntersectRuntime

@Suite("VMAgentServer")
struct VMAgentServerTests {
    @Test("Accepts JSON-lines requests over a 0600 UNIX socket and cleans up on stop")
    func roundTripOverUnixSocket() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vm-agent-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = VMAgentServer.defaultSocketPath(for: dir)
        let pointerFile = dir.appendingPathComponent("agent-socket")

        let server = VMAgentServer(socketPath: socketPath, pointerFileURL: pointerFile) { request in
            switch request.action {
            case "info":
                return VMAgentResponse(ok: true, name: "TestVM", width: 1920, height: 1080)
            case "control":
                return VMAgentResponse(ok: true, executed: request.commands?.count ?? 0, ignored: [])
            default:
                return VMAgentResponse(ok: false, error: "unknown action")
            }
        }
        try server.start()

        // Pointer file carries the socket path, and socket permissions are owner-only (0600).
        let recorded = try String(contentsOf: pointerFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(recorded == socketPath)

        var st = stat()
        #expect(stat(socketPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Connect as a client and send an "info" request.
        let response = try sendUnixRequest(socketPath: socketPath, request: VMAgentRequest(action: "info"))
        #expect(response.ok == true)
        #expect(response.name == "TestVM")
        #expect(response.width == 1920)
        #expect(response.height == 1080)

        let controlResp = try sendUnixRequest(
            socketPath: socketPath,
            request: VMAgentRequest(action: "control", commands: ["key enter", "hold 10"])
        )
        #expect(controlResp.ok == true)
        #expect(controlResp.executed == 2)

        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketPath))
        #expect(!FileManager.default.fileExists(atPath: pointerFile.path))
    }

    private func sendUnixRequest(socketPath: String, request: VMAgentRequest) throws -> VMAgentResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        _ = payload.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if data.contains(0x0A) { break }
        }
        let line = data.firstIndex(of: 0x0A).map { Data(data[..<$0]) } ?? data
        return try JSONDecoder().decode(VMAgentResponse.self, from: line)
    }
}
