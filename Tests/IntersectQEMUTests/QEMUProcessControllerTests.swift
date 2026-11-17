// Tests for QEMUProcessController: the start/stop sequence around two children
// and one QMP connection, using a fake launcher and a fake QMP session.

import Foundation
import Testing
import IntersectCore
@testable import IntersectQEMU

// MARK: - Socket helpers

private struct SocketFailure: Error {
    let operation: String
    let code: Int32
}

/// Binds and listens on `path`, so the controller can find the socket it waits for.
@discardableResult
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

// MARK: - Fake children

/// A stand-in for one launched process. It records what the controller asks of it
/// and can be made to exit on its own or when it is signalled.
private final class FakeChildProcess: QEMUChildProcess, @unchecked Sendable {
    private let lock = NSLock()
    private let identifier: Int32
    private let exitsOnTerminate: Bool
    private let exitsOnKill: Bool
    private var running = true
    private var exitHandler: (@Sendable (Int32) -> Void)?
    private var terminateCount = 0
    private var killCount = 0
    private var reportedStatus: Int32?

    init(identifier: Int32, exitsOnTerminate: Bool, exitsOnKill: Bool) {
        self.identifier = identifier
        self.exitsOnTerminate = exitsOnTerminate
        self.exitsOnKill = exitsOnKill
    }

    var processIdentifier: Int32 { identifier }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var terminations: Int {
        lock.lock()
        defer { lock.unlock() }
        return terminateCount
    }

    var kills: Int {
        lock.lock()
        defer { lock.unlock() }
        return killCount
    }

    func installExitHandler(_ handler: @escaping @Sendable (Int32) -> Void) {
        lock.lock()
        exitHandler = handler
        lock.unlock()
    }

    /// Ends the process as if it had exited by itself.
    func simulateExit(_ status: Int32) {
        finish(status)
    }

    func terminate() {
        lock.lock()
        terminateCount += 1
        let shouldExit = exitsOnTerminate
        lock.unlock()
        if shouldExit { finish(128 + 15) }
    }

    func kill() {
        lock.lock()
        killCount += 1
        let shouldExit = exitsOnKill
        lock.unlock()
        if shouldExit { finish(128 + 9) }
    }

    /// Reports the exit once, and only once, from outside the child's own lock.
    private func finish(_ status: Int32) {
        lock.lock()
        guard running, reportedStatus == nil else {
            lock.unlock()
            return
        }
        running = false
        reportedStatus = status
        let handler = exitHandler
        lock.unlock()
        handler?(status)
    }
}

// MARK: - Fake launcher

/// What a launch of one executable should do.
private struct FakeLaunchBehaviour: Sendable {
    /// Where to bind a listening socket, so the controller sees the socket appear.
    var bindSocketAt: URL?
    /// Report this exit status straight from `launch`, before it returns.
    var exitStatus: Int32?
    var exitsOnTerminate = true
    var exitsOnKill = true

    static let socketNeverAppears = FakeLaunchBehaviour()
    static func diesAtOnce(_ status: Int32) -> FakeLaunchBehaviour {
        FakeLaunchBehaviour(exitStatus: status)
    }
    static func socketAppears(_ path: URL) -> FakeLaunchBehaviour {
        FakeLaunchBehaviour(bindSocketAt: path)
    }
}

private struct FakeLaunchCall: Sendable {
    var executable: URL
    var arguments: [String]
    var workingDirectory: URL?
    var logFile: URL
}

private final class FakeProcessLauncher: QEMUProcessLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var behaviours: [String: FakeLaunchBehaviour]
    private var failures: [String: any Error]
    private var calls: [FakeLaunchCall] = []
    private var launchedChildren: [String: [FakeChildProcess]] = [:]
    private var nextIdentifier: Int32 = 400

    init(failures: [String: any Error] = [:], behaviours: [String: FakeLaunchBehaviour] = [:]) {
        self.failures = failures
        self.behaviours = behaviours
    }

    func setBehaviour(_ behaviour: FakeLaunchBehaviour, for executable: URL) {
        lock.lock()
        behaviours[executable.path] = behaviour
        lock.unlock()
    }

    func launch(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        logFile: URL,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> QEMUChildProcess {
        lock.lock()
        let behaviour = behaviours[executable.path] ?? FakeLaunchBehaviour()
        let failure = failures[executable.path]
        calls.append(FakeLaunchCall(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            logFile: logFile
        ))
        let identifier = nextIdentifier
        nextIdentifier += 1
        lock.unlock()

        if let failure { throw failure }

        let child = FakeChildProcess(
            identifier: identifier,
            exitsOnTerminate: behaviour.exitsOnTerminate,
            exitsOnKill: behaviour.exitsOnKill
        )
        child.installExitHandler(onExit)

        if let socketPath = behaviour.bindSocketAt {
            try openListeningSocket(path: socketPath.path)
        }

        lock.lock()
        launchedChildren[executable.path, default: []].append(child)
        lock.unlock()

        if let status = behaviour.exitStatus {
            child.simulateExit(status)
        }
        return child
    }

    var recordedCalls: [FakeLaunchCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func calls(to executable: URL) -> [FakeLaunchCall] {
        recordedCalls.filter { $0.executable.path == executable.path }
    }

    func lastChild(for executable: URL) -> FakeChildProcess? {
        lock.lock()
        defer { lock.unlock() }
        return launchedChildren[executable.path]?.last
    }

    func children(for executable: URL) -> [FakeChildProcess] {
        lock.lock()
        defer { lock.unlock() }
        return launchedChildren[executable.path] ?? []
    }
}

// MARK: - Fake QMP

private struct FakeQMPCommand: Sendable {
    var name: String
    var arguments: [String: QMPValue]?
}

private final class FakeQMPSession: QMPSession, @unchecked Sendable {
    private let lock = NSLock()
    private var connectFailuresRemaining: Int
    private var connectCount = 0
    private var closeCount = 0
    private var commands: [FakeQMPCommand] = []
    private var executionError: (any Error)?
    private var connected = false

    init(connectFailures: Int = 0) {
        connectFailuresRemaining = connectFailures
    }

    func failExecution(with error: any Error) {
        lock.lock()
        executionError = error
        lock.unlock()
    }

    func connect() throws {
        lock.lock()
        connectCount += 1
        let shouldFail = connectFailuresRemaining > 0
        if shouldFail { connectFailuresRemaining -= 1 }
        if !shouldFail { connected = true }
        lock.unlock()
        if shouldFail { throw QMPError.connectionFailed(errno: ECONNREFUSED) }
    }

    func execute(_ command: String, arguments: [String: QMPValue]?) throws -> QMPValue {
        lock.lock()
        defer { lock.unlock() }
        if let executionError { throw executionError }
        commands.append(FakeQMPCommand(name: command, arguments: arguments))
        return .object([:])
    }

    func close() {
        lock.lock()
        closeCount += 1
        connected = false
        lock.unlock()
    }

    var connectionAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return connectCount
    }

    var closes: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCount
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    var commandNames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return commands.map(\.name)
    }

    var recordedCommands: [FakeQMPCommand] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}

// MARK: - Fixtures

private let swtpmPath = URL(fileURLWithPath: "/fake/bin/swtpm")
private let qemuPath = URL(fileURLWithPath: "/fake/bin/qemu-system-aarch64")

/// Records the states the controller reports, in order, from any thread.
private final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [QEMURunState] = []

    func append(_ state: QEMURunState) {
        lock.lock()
        states.append(state)
        lock.unlock()
    }

    var values: [QEMURunState] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }
}

private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("QEMUControllerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// A short, existing directory directly under /tmp: UNIX socket paths stay below
/// 104 bytes, and binding a socket needs its parent directory.
private func makeSocketDirectory() throws -> URL {
    let suffix = UUID().uuidString.prefix(8).lowercased()
    let url = URL(fileURLWithPath: "/tmp/iq-\(suffix)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeBundle(in base: URL, name: String = "win11") throws -> VMBundle {
    let url = base.appendingPathComponent("\(name).intersectvm", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url.appendingPathComponent("qemu", isDirectory: true),
        withIntermediateDirectories: true
    )
    let definition = VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: 4,
        memoryMiB: 4096,
        disks: [DiskDefinition(path: "disks/disk.img", sizeGiB: 1)]
    )
    return VMBundle(url: url, definition: definition)
}

private func makePlan(bundle: VMBundle, socketDirectory: URL, startPaused: Bool = true) -> QEMULaunchPlan {
    let qmpSocket = socketDirectory.appendingPathComponent("qmp.sock")
    let swtpmSocket = socketDirectory.appendingPathComponent("swtpm.sock")
    var qemuArguments = [
        "-name", "win11",
        "-chardev", "socket,id=qmp,path=\(qmpSocket.path),server=on,wait=off"
    ]
    if startPaused { qemuArguments.append("-S") }

    return QEMULaunchPlan(
        swtpmExecutable: swtpmPath,
        swtpmArguments: ["socket", "--tpm2", "--ctrl", "type=unixio,path=\(swtpmSocket.path),terminate"],
        qemuExecutable: qemuPath,
        qemuArguments: qemuArguments,
        qmpSocket: qmpSocket,
        swtpmSocket: swtpmSocket,
        swtpmWorkingDirectory: bundle.url.appendingPathComponent("qemu", isDirectory: true),
        warnings: []
    )
}

/// Polls `condition` until it holds or `seconds` pass.
private func waitUntil(_ seconds: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return condition()
}

private func pathKind(_ path: String) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
}

// MARK: - start()

@Suite("QEMUProcessController start")
struct QEMUProcessControllerStartTests {

    @Test("start launches swtpm then qemu and reaches .paused with -S")
    func startReachesPaused() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        #expect(controller.state == .stopped)
        try controller.start()

        #expect(controller.state == .paused)
        #expect(qmp.isConnected)
        #expect(qmp.connectionAttempts == 1)

        let calls = launcher.recordedCalls
        #expect(calls.count == 2)
        #expect(calls.first?.executable.path == swtpmPath.path)
        #expect(calls.first?.arguments == plan.swtpmArguments)
        #expect(calls.first?.workingDirectory?.path == plan.swtpmWorkingDirectory.path)
        #expect(calls.first?.logFile.path == bundle.url.appendingPathComponent("qemu/swtpm.log").path)
        #expect(calls.last?.executable.path == qemuPath.path)
        #expect(calls.last?.arguments == plan.qemuArguments)
        #expect(calls.last?.workingDirectory == nil)
        #expect(calls.last?.logFile.path == bundle.url.appendingPathComponent("qemu/qemu.log").path)

        controller.stop(timeout: 0.2)
    }

    @Test("start without -S reaches .running")
    func startReachesRunningWithoutPause() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets, startPaused: false)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()

        #expect(controller.state == .running)
        controller.stop(timeout: 0.2)
    }

    @Test("start twice throws invalidState(start)")
    func startTwiceIsInvalid() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()

        #expect(throws: QEMUControllerError.invalidState("start")) {
            try controller.start()
        }
        #expect(controller.state == .paused)
        controller.stop(timeout: 0.2)
    }

    @Test("a second controller on the same bundle throws alreadyRunning")
    func secondControllerIsRefused() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let first = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        let second = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try first.start()

        #expect(throws: QEMUControllerError.alreadyRunning(bundle.url.path)) {
            try second.start()
        }
        #expect(second.state == .stopped)
        #expect(first.state == .paused)

        first.stop(timeout: 0.2)
    }

    @Test("a regular file at the qmp socket path throws socketPathOccupied")
    func qmpSocketPathOccupied() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: true)
        try Data("not a socket".utf8).write(to: plan.qmpSocket)

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.socketPathOccupied(plan.qmpSocket.path)) {
            try controller.start()
        }
        #expect(launcher.recordedCalls.isEmpty, "nothing may be launched")
        #expect(controller.state == .stopped)
        #expect(pathKind(plan.qmpSocket.path) == .typeRegular, "the file must be left alone")
    }

    @Test("a regular file at the swtpm socket path throws socketPathOccupied")
    func swtpmSocketPathOccupied() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: true)
        try Data("in the way".utf8).write(to: plan.swtpmSocket)

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.socketPathOccupied(plan.swtpmSocket.path)) {
            try controller.start()
        }
        #expect(launcher.recordedCalls.isEmpty)
        #expect(pathKind(plan.swtpmSocket.path) == .typeRegular)
    }

    @Test("a symbolic link at the socket path is not followed and throws socketPathOccupied")
    func socketPathSymlinkOccupied() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: true)
        let missing = base.appendingPathComponent("no-such-socket")
        try FileManager.default.createSymbolicLink(at: plan.qmpSocket, withDestinationURL: missing)

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.socketPathOccupied(plan.qmpSocket.path)) {
            try controller.start()
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("a stale socket at the socket path is unlinked")
    func staleSocketIsRemoved() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        try FileManager.default.createDirectory(at: sockets, withIntermediateDirectories: true)

        // Bind, then close, leaving the socket file behind.
        let stale = try openListeningSocket(path: plan.swtpmSocket.path)
        Darwin.close(stale)
        #expect(pathKind(plan.swtpmSocket.path) == .typeSocket)

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()
        #expect(controller.state == .paused)
        controller.stop(timeout: 0.2)
    }

    @Test("a swtpm that never creates its socket throws socketTimeout and cleans up")
    func swtpmSocketTimeout() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketNeverAppears,
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        let started = Date()
        #expect(throws: QEMUControllerError.socketTimeout(plan.swtpmSocket.path)) {
            try controller.start()
        }
        #expect(Date().timeIntervalSince(started) >= 0.25, "the socket must be waited for")

        #expect(controller.state == .stopped)
        #expect(launcher.calls(to: swtpmPath).count == 1)
        #expect(launcher.calls(to: qemuPath).isEmpty, "qemu must not be launched")
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })
        #expect((launcher.lastChild(for: swtpmPath)?.terminations ?? 0) >= 1)

        // The bundle lock must be free again.
        let again = QEMUProcessController(
            bundle: bundle, plan: plan,
            launcher: FakeProcessLauncher(behaviours: [
                swtpmPath.path: .socketAppears(plan.swtpmSocket),
                qemuPath.path: .socketAppears(plan.qmpSocket)
            ]),
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        try again.start()
        #expect(again.state == .paused)
        again.stop(timeout: 0.2)
    }

    @Test("a qemu that never creates its socket throws socketTimeout and stops swtpm")
    func qemuSocketTimeout() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketNeverAppears
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.socketTimeout(plan.qmpSocket.path)) {
            try controller.start()
        }

        #expect(controller.state == .stopped)
        #expect(waitUntil { launcher.lastChild(for: qemuPath)?.isRunning == false })
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })
    }

    @Test("swtpm exiting while its socket is awaited throws childExited(swtpm)")
    func swtpmExitsDuringStart() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .diesAtOnce(4),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.childExited(name: "swtpm", status: 4)) {
            try controller.start()
        }

        #expect(controller.state == .stopped)
        #expect(launcher.calls(to: qemuPath).isEmpty, "qemu must not be launched")
    }

    @Test("qemu exiting while its socket is awaited throws childExited(qemu)")
    func qemuExitsDuringStart() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .diesAtOnce(1)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.childExited(name: "qemu", status: 1)) {
            try controller.start()
        }

        #expect(controller.state == .stopped)
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })
        #expect((launcher.lastChild(for: swtpmPath)?.terminations ?? 0) >= 1)
    }

    @Test("a launcher failure for swtpm throws launchFailed")
    func swtpmLaunchFailure() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(failures: [
            swtpmPath.path: SocketFailure(operation: "exec", code: ENOENT)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.launchFailed(swtpmPath.path)) {
            try controller.start()
        }

        #expect(controller.state == .stopped)
        #expect(launcher.calls(to: qemuPath).isEmpty)
    }

    @Test("a launcher failure for qemu throws launchFailed and stops swtpm")
    func qemuLaunchFailure() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(failures: [
            qemuPath.path: SocketFailure(operation: "exec", code: ENOENT)
        ], behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.launchFailed(qemuPath.path)) {
            try controller.start()
        }

        #expect(controller.state == .stopped)
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })
        #expect((launcher.lastChild(for: swtpmPath)?.terminations ?? 0) >= 1)
    }

    @Test("QMP is created with the qmp socket and retried after connectionFailed")
    func qmpConnectionIsRetried() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession(connectFailures: 2)
        let requestedPaths = PathRecorder()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { path in
                requestedPaths.append(path)
                return qmp
            },
            socketTimeout: 0.3
        )

        try controller.start()

        #expect(controller.state == .paused)
        #expect(qmp.connectionAttempts == 3, "two failures, then success")
        #expect(requestedPaths.values.map(\.path) == [plan.qmpSocket.path])
        controller.stop(timeout: 0.2)
    }

    @Test("QMP connection failing four times throws connectionFailed and cleans up")
    func qmpConnectionGivesUp() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession(connectFailures: 10)
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        #expect(throws: QMPError.connectionFailed(errno: ECONNREFUSED)) {
            try controller.start()
        }

        #expect(qmp.connectionAttempts == 4, "the first attempt plus three retries")
        #expect(qmp.closes >= 1)
        #expect(controller.state == .stopped)
        #expect(waitUntil { launcher.lastChild(for: qemuPath)?.isRunning == false })
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })

        let again = QEMUProcessController(
            bundle: bundle, plan: plan,
            launcher: FakeProcessLauncher(behaviours: [
                swtpmPath.path: .socketAppears(plan.swtpmSocket),
                qemuPath.path: .socketAppears(plan.qmpSocket)
            ]),
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        try again.start()
        again.stop(timeout: 0.2)
    }
}

/// Records URLs handed to `makeQMP`, from any thread.
private final class PathRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        paths.append(url)
        lock.unlock()
    }

    var values: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

// MARK: - Children exiting after start

@Suite("QEMUProcessController child exit")
struct QEMUProcessControllerChildExitTests {

    @Test("qemu exiting after start reports .exited and stops swtpm")
    func qemuExitAfterStart() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        #expect(controller.state == .paused)

        launcher.lastChild(for: qemuPath)?.simulateExit(0)

        #expect(waitUntil { controller.state == .exited(0) })
        #expect(waitUntil { qmp.closes >= 1 }, "the QMP connection must be closed")
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })

        // The lock is released with the qemu exit.
        let again = QEMUProcessController(
            bundle: bundle, plan: plan,
            launcher: FakeProcessLauncher(behaviours: [
                swtpmPath.path: .socketAppears(plan.swtpmSocket),
                qemuPath.path: .socketAppears(plan.qmpSocket)
            ]),
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        try again.start()
        again.stop(timeout: 0.2)
    }

    @Test("swtpm exiting first stops qemu and reports .exited with the swtpm status")
    func swtpmExitAfterStart() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()

        launcher.lastChild(for: swtpmPath)?.simulateExit(7)

        #expect(waitUntil { controller.state == .exited(7) })
        #expect(qmp.commandNames.contains("quit"), "qemu is stopped through QMP")
        #expect(waitUntil { launcher.lastChild(for: qemuPath)?.isRunning == false })
        #expect(waitUntil { qmp.closes >= 1 })
    }

    @Test("a child exit after stop does not override .stopped")
    func lateExitIsIgnored() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()
        let qemu = launcher.lastChild(for: qemuPath)
        let swtpm = launcher.lastChild(for: swtpmPath)
        controller.stop(timeout: 0.2)
        #expect(controller.state == .stopped)

        qemu?.simulateExit(9)
        swtpm?.simulateExit(9)
        Thread.sleep(forTimeInterval: 0.2)

        #expect(controller.state == .stopped, "an exit during or after stop keeps .stopped")
    }
}

// MARK: - stop()

@Suite("QEMUProcessController stop")
struct QEMUProcessControllerStopTests {

    @Test("stop sends quit, terminates both children, closes QMP and reaches .stopped")
    func stopSequence() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        controller.stop(timeout: 0.2)

        #expect(controller.state == .stopped)
        #expect(qmp.commandNames.contains("quit"))
        #expect(qmp.closes >= 1)
        #expect(launcher.lastChild(for: qemuPath)?.isRunning == false)
        #expect(launcher.lastChild(for: swtpmPath)?.isRunning == false)
        #expect((launcher.lastChild(for: swtpmPath)?.terminations ?? 0) >= 1)
    }

    @Test("stop on a controller that never started does nothing")
    func stopOnStoppedIsHarmless() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        controller.stop(timeout: 0.2)

        #expect(controller.state == .stopped)
        #expect(launcher.recordedCalls.isEmpty)
    }

    @Test("stop on an exited controller does nothing")
    func stopAfterExitIsHarmless() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()
        launcher.lastChild(for: qemuPath)?.simulateExit(0)
        #expect(waitUntil { controller.state == .exited(0) })

        controller.stop(timeout: 0.2)
        #expect(controller.state == .exited(0), "stop must not rewrite .exited")
    }

    @Test("a qemu that ignores quit and terminate is killed after the timeout")
    func stopKillsAStubbornQEMU() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        var stubborn = FakeLaunchBehaviour.socketAppears(plan.qmpSocket)
        stubborn.exitsOnTerminate = false
        stubborn.exitsOnKill = true
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: stubborn
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()
        controller.stop(timeout: 0.15)

        #expect(controller.state == .stopped)
        #expect((launcher.lastChild(for: qemuPath)?.terminations ?? 0) >= 1)
        #expect((launcher.lastChild(for: qemuPath)?.kills ?? 0) >= 1)
        #expect(launcher.lastChild(for: qemuPath)?.isRunning == false)
    }

    @Test("start works again after stop")
    func startAfterStop() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )

        try controller.start()
        controller.stop(timeout: 0.2)
        try controller.start()

        #expect(controller.state == .paused)
        #expect(launcher.calls(to: swtpmPath).count == 2)
        #expect(launcher.calls(to: qemuPath).count == 2)

        controller.stop(timeout: 0.2)
    }
}

// MARK: - resume / pause / requestPowerOff

@Suite("QEMUProcessController QMP commands")
struct QEMUProcessControllerCommandTests {

    @Test("resume sends cont and moves paused to running")
    func resumeSendsCont() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        #expect(controller.state == .paused)

        try controller.resume()

        #expect(controller.state == .running)
        #expect(qmp.commandNames == ["cont"])
        #expect(qmp.recordedCommands.first?.arguments == nil)
        controller.stop(timeout: 0.2)
    }

    @Test("pause sends stop and moves running to paused")
    func pauseSendsStop() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets, startPaused: false)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        #expect(controller.state == .running)

        try controller.pause()

        #expect(controller.state == .paused)
        #expect(qmp.commandNames == ["stop"])
        controller.stop(timeout: 0.2)
    }

    @Test("requestPowerOff sends system_powerdown from running and paused")
    func requestPowerOffSendsPowerdown() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        try controller.requestPowerOff()
        #expect(qmp.commandNames == ["system_powerdown"])

        try controller.resume()
        try controller.requestPowerOff()
        #expect(qmp.commandNames == ["system_powerdown", "cont", "system_powerdown"])
        #expect(controller.state == .running)

        controller.stop(timeout: 0.2)
    }

    @Test("commands outside their state throw invalidState")
    func commandsCheckTheState() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        #expect(throws: QEMUControllerError.invalidState("resume")) { try controller.resume() }
        #expect(throws: QEMUControllerError.invalidState("pause")) { try controller.pause() }
        #expect(throws: QEMUControllerError.invalidState("requestPowerOff")) {
            try controller.requestPowerOff()
        }

        try controller.start()
        #expect(throws: QEMUControllerError.invalidState("pause")) { try controller.pause() }
        try controller.resume()
        #expect(throws: QEMUControllerError.invalidState("resume")) { try controller.resume() }

        #expect(qmp.commandNames == ["cont"], "the refused commands must not be sent")
        controller.stop(timeout: 0.2)
    }

    @Test("a QMP command failure is passed on and the state is kept")
    func commandFailureIsPassedOn() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        qmp.failExecution(with: QMPError.commandFailed(class: "GenericError", desc: "no"))

        #expect(throws: QMPError.commandFailed(class: "GenericError", desc: "no")) {
            try controller.resume()
        }
        #expect(controller.state == .paused, "a rejected command leaves the state alone")
        controller.stop(timeout: 0.2)
    }

    @Test("stop ignores a failing quit")
    func stopIgnoresQuitFailure() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let qmp = FakeQMPSession()
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in qmp }, socketTimeout: 0.3
        )

        try controller.start()
        qmp.failExecution(with: QMPError.disconnected)

        controller.stop(timeout: 0.2)

        #expect(controller.state == .stopped)
        #expect(launcher.lastChild(for: qemuPath)?.isRunning == false)
    }
}

// MARK: - onStateChange

@Suite("QEMUProcessController onStateChange")
struct QEMUProcessControllerStateChangeTests {

    @Test("state changes are reported in order")
    func reportsStatesInOrder() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        let recorder = StateRecorder()
        controller.onStateChange = { state in recorder.append(state) }

        try controller.start()
        try controller.resume()
        try controller.pause()
        controller.stop(timeout: 0.2)

        #expect(recorder.values == [.paused, .running, .paused, .stopped])
    }

    @Test("a qemu exit is reported once")
    func reportsExitOnce() throws {
        let base = try makeBaseDirectory()
        let sockets = try makeSocketDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: sockets)
        }

        let bundle = try makeBundle(in: base)
        let plan = makePlan(bundle: bundle, socketDirectory: sockets)
        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(plan.swtpmSocket),
            qemuPath.path: .socketAppears(plan.qmpSocket)
        ])
        let controller = QEMUProcessController(
            bundle: bundle, plan: plan, launcher: launcher,
            makeQMP: { _ in FakeQMPSession() }, socketTimeout: 0.3
        )
        let recorder = StateRecorder()
        controller.onStateChange = { state in recorder.append(state) }

        try controller.start()
        launcher.lastChild(for: qemuPath)?.simulateExit(0)
        #expect(waitUntil { controller.state == .exited(0) })
        Thread.sleep(forTimeInterval: 0.2)

        #expect(recorder.values == [.paused, .exited(0)])
    }
}
