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
    /// When true the exit is recorded but not reported until `deliverHeldExit()`.
    private let holdsExits: Bool
    private var running = true
    private var exitHandler: (@Sendable (Int32) -> Void)?
    private var terminateCount = 0
    private var killCount = 0
    private var reportedStatus: Int32?
    private var heldStatus: Int32?

    init(identifier: Int32, exitsOnTerminate: Bool, exitsOnKill: Bool, holdsExits: Bool = false) {
        self.identifier = identifier
        self.exitsOnTerminate = exitsOnTerminate
        self.exitsOnKill = exitsOnKill
        self.holdsExits = holdsExits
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

    /// Reports a held exit, as `Foundation.Process` would later from its own thread.
    func deliverHeldExit() {
        lock.lock()
        guard let status = heldStatus, reportedStatus == nil else {
            lock.unlock()
            return
        }
        reportedStatus = status
        let handler = exitHandler
        lock.unlock()
        handler?(status)
    }

    /// Reports the exit once, and only once, from outside the child's own lock.
    private func finish(_ status: Int32) {
        lock.lock()
        guard running, reportedStatus == nil else {
            lock.unlock()
            return
        }
        running = false
        if holdsExits {
            heldStatus = status
            lock.unlock()
            return
        }
        reportedStatus = status
        let handler = exitHandler
        lock.unlock()
        handler?(status)
    }
}

// MARK: - Fake launcher

/// What a launch of one executable should do.
private struct FakeLaunchBehaviour: @unchecked Sendable {
    /// Where to bind a listening socket, so the controller sees the socket appear.
    var bindSocketAt: URL?
    /// Report this exit status straight from `launch`, before it returns.
    var exitStatus: Int32?
    /// Runs on the launching thread once the child exists, before `launch` returns.
    var afterLaunch: (@Sendable () -> Void)?
    var exitsOnTerminate = true
    var exitsOnKill = true
    /// Record the exit but hold its notification until `deliverHeldExit()`.
    var holdsExits = false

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
    /// Behaviours handed out in order, per executable; the last one repeats.
    private var sequences: [String: [FakeLaunchBehaviour]]
    private var failures: [String: any Error]
    private var calls: [FakeLaunchCall] = []
    private var launchedChildren: [String: [FakeChildProcess]] = [:]
    private var boundSockets: [Int32] = []
    private var nextIdentifier: Int32 = 400

    init(failures: [String: any Error] = [:], behaviours: [String: FakeLaunchBehaviour] = [:]) {
        self.failures = failures
        self.sequences = behaviours.mapValues { [$0] }
    }

    init(failures: [String: any Error] = [:], sequences: [String: [FakeLaunchBehaviour]]) {
        self.failures = failures
        self.sequences = sequences
    }

    func launch(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        logFile: URL,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> QEMUChildProcess {
        lock.lock()
        let behaviour = Self.nextBehaviour(&sequences[executable.path])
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
            exitsOnKill: behaviour.exitsOnKill,
            holdsExits: behaviour.holdsExits
        )
        child.installExitHandler(onExit)

        lock.lock()
        launchedChildren[executable.path, default: []].append(child)
        lock.unlock()

        behaviour.afterLaunch?()

        if let socketPath = behaviour.bindSocketAt {
            let descriptor = try openListeningSocket(path: socketPath.path)
            record(socket: descriptor)
        }

        if let status = behaviour.exitStatus {
            child.simulateExit(status)
        }
        return child
    }

    /// Takes the next behaviour of the sequence, repeating the last one.
    private static func nextBehaviour(_ queue: inout [FakeLaunchBehaviour]?) -> FakeLaunchBehaviour {
        guard var remaining = queue, !remaining.isEmpty else { return FakeLaunchBehaviour() }
        let next = remaining.removeFirst()
        queue = remaining.isEmpty ? [next] : remaining
        return next
    }

    private func record(socket descriptor: Int32) {
        lock.lock()
        boundSockets.append(descriptor)
        lock.unlock()
    }

    /// Closes every listening socket the fake bound, so no descriptor outlives the test.
    func closeBoundSockets() {
        lock.lock()
        let descriptors = boundSockets
        boundSockets = []
        lock.unlock()
        for descriptor in descriptors { Darwin.close(descriptor) }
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

    /// No listening socket may outlive the test that bound it.
    deinit {
        closeBoundSockets()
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
    /// Runs on the calling thread inside `execute`, after the command is recorded.
    private var executionHook: (@Sendable (String) -> Void)?

    init(connectFailures: Int = 0) {
        connectFailuresRemaining = connectFailures
    }

    func failExecution(with error: any Error) {
        lock.lock()
        executionError = error
        lock.unlock()
    }

    /// Runs `hook` inside `execute` for `command`, so a test can make the child
    /// die while the command is in flight.
    func runOnExecution(of command: String, _ hook: @escaping @Sendable () -> Void) {
        lock.lock()
        executionHook = { name in if name == command { hook() } }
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
        let error = executionError
        var hook: (@Sendable (String) -> Void)?
        if error == nil {
            commands.append(FakeQMPCommand(name: command, arguments: arguments))
            hook = executionHook
        }
        lock.unlock()

        if let error { throw error }
        hook?(command)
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

// MARK: - Ordering helpers

/// A one-shot gate. Tests use it to put events in a fixed order without sleeping.
private final class Latch: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    func wait() {
        condition.lock()
        while !released { condition.wait() }
        condition.unlock()
    }

    /// Waits for the release, at most `seconds`.
    func wait(until seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        condition.lock()
        while !released {
            if Date() >= deadline {
                condition.unlock()
                return false
            }
            condition.wait(until: deadline)
        }
        condition.unlock()
        return true
    }
}

/// Runs a throwing body on a thread of its own and keeps the outcome.
private final class Background<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, any Error>?
    fileprivate var thread: Thread?

    func store(_ result: Result<T, any Error>) {
        lock.lock()
        stored = result
        lock.unlock()
    }

    var result: Result<T, any Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var isFinished: Bool { result != nil }

    /// Waits a bounded time for the body to finish.
    @discardableResult
    func waitUntilFinished(_ seconds: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isFinished { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return isFinished
    }
}

private func startInBackground<T: Sendable>(
    _ body: @escaping @Sendable () throws -> T
) -> Background<T> {
    let run = Background<T>()
    let thread = Thread { run.store(Result { try body() }) }
    run.thread = thread
    thread.start()
    return run
}

/// Holds a value a launch hook needs before the controller exists.
private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    var value: T? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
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

// MARK: - Rules added from the 2026-11-17 GLM 5.3 review

/// One bundle, one plan and one socket directory, torn down after each test.
private struct ControllerFixture {
    let base: URL
    let sockets: URL
    let bundle: VMBundle
    let plan: QEMULaunchPlan

    init(startPaused: Bool = true) throws {
        base = try makeBaseDirectory()
        sockets = try makeSocketDirectory()
        bundle = try makeBundle(in: base)
        plan = makePlan(bundle: bundle, socketDirectory: sockets, startPaused: startPaused)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(at: sockets)
    }
}

/// A controller wired to fakes, plus the launcher's bound sockets to close.
private func makeController(
    _ fixture: ControllerFixture,
    launcher: FakeProcessLauncher,
    qmp: @escaping @Sendable (URL) -> QMPSession,
    socketTimeout: TimeInterval = 0.3
) -> QEMUProcessController {
    QEMUProcessController(
        bundle: fixture.bundle, plan: fixture.plan, launcher: launcher,
        makeQMP: qmp, socketTimeout: socketTimeout
    )
}

@Suite("QEMUProcessController review rules")
struct QEMUProcessControllerReviewRuleTests {

    // Rule 1: a transition only happens from the state it expected.

    @Test("resume does not overwrite .exited when qemu dies during cont")
    func resumeKeepsExitState() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let qmp = FakeQMPSession()
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in qmp })
        try controller.start()
        #expect(controller.state == .paused)

        // qemu dies while the `cont` round-trip is in flight: the exit is handled
        // inside `execute`, before `resume()` looks at the state again.
        let qemu = launcher.lastChild(for: qemuPath)
        qmp.runOnExecution(of: "cont") { qemu?.simulateExit(0) }

        try controller.resume()

        #expect(controller.state == .exited(0), "the exit must not be overwritten by .running")
    }

    @Test("pause does not overwrite .exited when qemu dies during stop")
    func pauseKeepsExitState() throws {
        let fixture = try ControllerFixture(startPaused: false)
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let qmp = FakeQMPSession()
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in qmp })
        try controller.start()
        #expect(controller.state == .running)

        let qemu = launcher.lastChild(for: qemuPath)
        qmp.runOnExecution(of: "stop") { qemu?.simulateExit(3) }

        try controller.pause()

        #expect(controller.state == .exited(3), "the exit must not be overwritten by .paused")
    }

    // Rule 2: an exit notification carries which child it belongs to.

    @Test("an exit notification from a previous start is discarded")
    func previousChildExitIsDiscarded() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        // The first qemu records its exit but its notification is held until the
        // next start has brought up fresh children.
        var firstRun = FakeLaunchBehaviour.socketAppears(fixture.plan.qmpSocket)
        firstRun.holdsExits = true
        var secondRun = FakeLaunchBehaviour.socketAppears(fixture.plan.qmpSocket)
        secondRun.exitsOnTerminate = false
        secondRun.exitsOnKill = false

        let launcher = FakeProcessLauncher(sequences: [
            swtpmPath.path: [.socketAppears(fixture.plan.swtpmSocket)],
            qemuPath.path: [firstRun, secondRun]
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        try controller.start()
        let staleQEMU = launcher.lastChild(for: qemuPath)
        controller.stop(timeout: 0.2)
        #expect(controller.state == .stopped)

        try controller.start()
        #expect(controller.state == .paused)
        #expect(launcher.children(for: qemuPath).count == 2)

        // The old child's notification arrives now, after the new start completed.
        staleQEMU?.deliverHeldExit()

        #expect(controller.state == .paused, "the old exit must not touch the new run")

        controller.stop(timeout: 0.2)
    }

    @Test("an exit held across stop and a new start does not poison the new run")
    func heldExitDoesNotPoisonTheNextStart() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        // The first qemu is stubborn: stop() has to kill it, and its exit report is
        // held back. Its status (137) would look like a crash of the new qemu.
        var stubborn = FakeLaunchBehaviour.socketAppears(fixture.plan.qmpSocket)
        stubborn.exitsOnTerminate = false
        stubborn.exitsOnKill = true
        stubborn.holdsExits = true
        var secondRun = FakeLaunchBehaviour.socketAppears(fixture.plan.qmpSocket)
        secondRun.exitsOnTerminate = false
        secondRun.exitsOnKill = false

        // The stale notification arrives while the next start is preparing.
        let staleQEMU = Box<FakeChildProcess>()
        let notifyStale = Latch()
        var secondSwtpm = FakeLaunchBehaviour.socketAppears(fixture.plan.swtpmSocket)
        secondSwtpm.afterLaunch = {
            staleQEMU.value?.deliverHeldExit()
            notifyStale.release()
        }

        let launcher = FakeProcessLauncher(sequences: [
            swtpmPath.path: [.socketAppears(fixture.plan.swtpmSocket), secondSwtpm],
            qemuPath.path: [stubborn, secondRun]
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        try controller.start()
        staleQEMU.value = launcher.lastChild(for: qemuPath)
        controller.stop(timeout: 0.15)
        #expect(controller.state == .stopped)

        try controller.start()

        #expect(notifyStale.wait(until: 1), "the stale notification was delivered")
        #expect(controller.state == .paused, "the old qemu's 137 must not fail the new start")
        controller.stop(timeout: 0.2)
    }

    // Rule 3: the check and the "starting" mark share one critical section.

    @Test("a second start while one is starting throws invalidState(start)")
    func concurrentStartIsRefused() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let gate = Latch()
        let reachedLaunch = Latch()
        // swtpm never binds, so the first start stays inside its wait loop while the
        // gate is shut; the second start is tried in that window.
        var slowSwtpm = FakeLaunchBehaviour.socketNeverAppears
        slowSwtpm.afterLaunch = {
            reachedLaunch.release()
            gate.wait()
        }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: slowSwtpm,
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        let first = startInBackground { try controller.start() }
        reachedLaunch.wait()

        #expect(throws: QEMUControllerError.invalidState("start")) {
            try controller.start()
        }
        #expect(controller.state == .stopped, "the refused start must not mark the controller")
        #expect(first.isFinished == false, "the first start is still running")

        gate.release()
        #expect(first.waitUntilFinished())
        #expect(launcher.calls(to: swtpmPath).count == 1, "swtpm is launched once only")
    }

    // Rule 4: stop() during start() cancels the start.

    @Test("stop during start cancels the start and leaves .stopped")
    func stopCancelsStart() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let waiting = Latch()
        // swtpm is launched but never binds, so start() sits in the socket wait.
        var slowSwtpm = FakeLaunchBehaviour.socketNeverAppears
        slowSwtpm.afterLaunch = { waiting.release() }

        let launcher = FakeProcessLauncher(sequences: [
            swtpmPath.path: [slowSwtpm, .socketAppears(fixture.plan.swtpmSocket)],
            qemuPath.path: [.socketAppears(fixture.plan.qmpSocket)]
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        let start = startInBackground { try controller.start() }
        waiting.wait()

        let stopping = startInBackground { controller.stop(timeout: 0.2) }
        #expect(stopping.waitUntilFinished())

        #expect(controller.state == .stopped)
        #expect(start.waitUntilFinished())

        switch start.result {
        case .failure(let error as QEMUControllerError):
            #expect(error == .invalidState("start"), "a cancelled start reports itself, not a timeout")
        case .failure(let error):
            Issue.record("unexpected error \(error)")
        case .success:
            Issue.record("the cancelled start must throw")
        case nil:
            Issue.record("the start never finished")
        }

        #expect(launcher.calls(to: qemuPath).isEmpty, "qemu must not be launched")
        #expect(waitUntil { launcher.lastChild(for: swtpmPath)?.isRunning == false })

        // The bundle lock is free again.
        try controller.start()
        #expect(controller.state == .paused)
        controller.stop(timeout: 0.2)
    }

    // Rule 5: stop() waits for a child-driven shutdown to finish.

    @Test("stop during a swtpm-driven shutdown waits for it to finish")
    func stopWaitsForShutdown() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let qmp = FakeQMPSession()
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in qmp })
        try controller.start()

        // The swtpm-exit handler is pinned inside its `quit` round-trip, so the
        // shutdown stays in flight while stop() is called. qemu dies as soon as the
        // handler is let go, which keeps the test short and the order fixed.
        let shutdownStarted = Latch()
        let allowShutdown = Latch()
        let qemu = launcher.lastChild(for: qemuPath)
        qmp.runOnExecution(of: "quit") {
            shutdownStarted.release()
            allowShutdown.wait()
            qemu?.simulateExit(0)
        }

        let exiting = startInBackground { launcher.lastChild(for: swtpmPath)?.simulateExit(7) }
        #expect(shutdownStarted.wait(until: 2), "the shutdown handler must be running")

        let stopping = startInBackground { controller.stop(timeout: 0.05) }
        Thread.sleep(forTimeInterval: 0.2)

        #expect(stopping.isFinished == false, "stop must wait for the shutdown, not return early")

        allowShutdown.release()
        #expect(stopping.waitUntilFinished())
        #expect(exiting.waitUntilFinished())

        #expect(controller.state == .exited(7), "stop must return with the shutdown finished")
        #expect(qemu?.isRunning == false, "qemu must be gone when stop returns")
    }

    // Rule 6: deinit closes the lock descriptor.

    @Test("deinit releases the bundle lock")
    func deinitReleasesBundleLock() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }

        var controller: QEMUProcessController? = makeController(
            fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })
        try controller?.start()
        #expect(controller?.state == .paused)

        // Dropped without stop(): the flock must still be released.
        controller = nil

        let second = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })
        do {
            try second.start()
        } catch QEMUControllerError.alreadyRunning {
            Issue.record("deinit left the bundle lock held")
        }
        #expect(second.state == .paused, "a new controller may use the bundle after deinit")
        second.stop(timeout: 0.2)
    }

    // Rule 7: onStateChange order matches the state order.

    @Test("state notifications keep the order of the state writes")
    func notificationsFollowStateOrder() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let qmp = FakeQMPSession()
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in qmp })
        let recorder = StateRecorder()
        controller.onStateChange = { state in
            // A slow observer widens the window for an out-of-order notification.
            Thread.sleep(forTimeInterval: 0.05)
            recorder.append(state)
        }

        try controller.start()
        let qemu = launcher.lastChild(for: qemuPath)

        // The exit transition and a resume race; whichever goes first, the reported
        // order must be a prefix of the real one and end on the real final state.
        qmp.runOnExecution(of: "cont") { qemu?.simulateExit(0) }
        try? controller.resume()

        #expect(waitUntil { controller.state == .exited(0) })
        #expect(recorder.values.last == .exited(0), "the last notification must match the state")
        #expect(recorder.values == [.paused, .exited(0)])
    }

    // unlink failure.
    @Test("a socket that cannot be unlinked throws socketPathOccupied")
    func unlinkFailureIsReported() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }
        // A read-only directory holding a socket: unlink fails with EACCES.
        try FileManager.default.createDirectory(at: fixture.sockets, withIntermediateDirectories: true)
        let stale = try openListeningSocket(path: fixture.plan.qmpSocket.path)
        Darwin.close(stale)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: fixture.sockets.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: fixture.sockets.path)
        }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        #expect(throws: QEMUControllerError.socketPathOccupied(fixture.plan.qmpSocket.path)) {
            try controller.start()
        }
        #expect(launcher.recordedCalls.isEmpty, "nothing may be launched")
        #expect(controller.state == .stopped)
        #expect(pathKind(fixture.plan.qmpSocket.path) == .typeSocket, "the socket stays")
    }

    // A child that dies right after binding.

    @Test("a child that binds and dies at once reports childExited, not socketTimeout")
    func childDyingAfterBindIsReported() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        // swtpm binds its socket and then dies: the socket it left behind must not
        // hide the exit.
        var dyingSwtpm = FakeLaunchBehaviour.socketAppears(fixture.plan.swtpmSocket)
        dyingSwtpm.exitStatus = 9

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: dyingSwtpm,
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in FakeQMPSession() })

        #expect(throws: QEMUControllerError.childExited(name: "swtpm", status: 9)) {
            try controller.start()
        }
        #expect(launcher.calls(to: qemuPath).isEmpty)
        #expect(controller.state == .stopped)
    }

    // QMP retry count: the first attempt plus three retries.

    @Test("QMP connect gets exactly four attempts before giving up")
    func qmpConnectGetsFourAttempts() throws {
        let fixture = try ControllerFixture()
        defer { fixture.cleanUp() }

        let launcher = FakeProcessLauncher(behaviours: [
            swtpmPath.path: .socketAppears(fixture.plan.swtpmSocket),
            qemuPath.path: .socketAppears(fixture.plan.qmpSocket)
        ])
        defer { launcher.closeBoundSockets() }
        let qmp = FakeQMPSession(connectFailures: 3)
        let controller = makeController(fixture, launcher: launcher, qmp: { _ in qmp })

        // Three failures then a success: the fourth attempt is the last one allowed.
        try controller.start()

        #expect(qmp.connectionAttempts == 4, "the first attempt plus three retries")
        #expect(controller.state == .paused)
        controller.stop(timeout: 0.2)
    }
}
