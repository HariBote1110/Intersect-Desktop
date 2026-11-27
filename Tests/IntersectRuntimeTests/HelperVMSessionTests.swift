// The app's side of a Secant VM run in a helper process (I4), with a fake process launcher.

import Foundation
import Testing
import IntersectRuntime

/// A helper process whose output the test writes by hand.
private final class FakeHelperProcess: SecantHelperProcessHandle, @unchecked Sendable {
    let handlers: SecantHelperProcessHandlers
    private let lock = NSLock()
    private var sent: [String] = []
    private var terminations = 0

    init(handlers: SecantHelperProcessHandlers) {
        self.handlers = handlers
    }

    var sentLines: [String] {
        lock.withLock { sent }
    }

    var terminateCount: Int {
        lock.withLock { terminations }
    }

    func send(line: String) {
        lock.withLock { sent.append(line) }
    }

    func terminate() {
        lock.withLock { terminations += 1 }
    }

    func emit(_ event: SecantHelperEvent) {
        handlers.onLine(SecantHelperWire.line(for: event))
    }

    func exit(_ status: Int32) {
        handlers.onExit(status)
    }
}

private struct FakeLaunchError: Error {}

private final class FakeHelperLauncher: SecantHelperProcessLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var failure: Error?
    private var launches: [(executable: URL, arguments: [String])] = []
    private var processes: [FakeHelperProcess] = []

    var launchFailure: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }

    var launchCount: Int {
        lock.withLock { launches.count }
    }

    var lastLaunch: (executable: URL, arguments: [String])? {
        lock.withLock { launches.last }
    }

    var process: FakeHelperProcess? {
        lock.withLock { processes.last }
    }

    func launch(
        executable: URL,
        arguments: [String],
        handlers: SecantHelperProcessHandlers
    ) throws -> any SecantHelperProcessHandle {
        if let error = launchFailure { throw error }
        let process = FakeHelperProcess(handlers: handlers)
        lock.withLock {
            launches.append((executable, arguments))
            processes.append(process)
        }
        return process
    }
}

/// Records the states a session reports, in order.
private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [VMSessionState] = []

    func append(_ state: VMSessionState) {
        lock.withLock { values.append(state) }
    }

    var states: [VMSessionState] {
        lock.withLock { values }
    }
}

/// Polls for up to two seconds, letting timers on background queues run.
private func waitUntilTrue(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

private func makeSession(
    launcher: FakeHelperLauncher,
    stopTimeout: TimeInterval = 30
) -> HelperVMSession {
    HelperVMSession(
        name: "win",
        executable: URL(fileURLWithPath: "/Applications/Intersect.app/Contents/MacOS/IntersectApp"),
        arguments: ["--secant-helper", "--root", "/tmp/VMs", "--name", "win"],
        launcher: launcher,
        stopTimeout: stopTimeout
    )
}

@Suite("HelperVMSession")
struct HelperVMSessionTests {

    @Test("start launches the executable with the helper arguments and reports starting")
    func startLaunches() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        let log = StateLog()

        try session.start { log.append($0) }

        #expect(launcher.launchCount == 1)
        #expect(launcher.lastLaunch?.executable.path == "/Applications/Intersect.app/Contents/MacOS/IntersectApp")
        #expect(launcher.lastLaunch?.arguments == ["--secant-helper", "--root", "/tmp/VMs", "--name", "win"])
        #expect(session.state == .starting)
        #expect(log.states == [.starting])
        #expect(session.name == "win")
    }

    @Test("state lines map to the session's states")
    func stateLinesMap() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        let log = StateLog()
        try session.start { log.append($0) }
        let process = try #require(launcher.process)

        process.emit(.state(.running, code: nil))
        process.emit(.state(.stopping, code: nil))
        process.emit(.state(.exited, code: 3))

        #expect(log.states == [.starting, .running, .stopping, .exited(3)])
        #expect(session.state == .exited(3))
    }

    @Test("an exited state without a code is exit status zero")
    func exitedWithoutCode() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        try session.start { _ in }
        let process = try #require(launcher.process)

        process.emit(.state(.exited, code: nil))

        #expect(session.state == .exited(0))
    }

    @Test("a stopped state is final, and the helper's exit afterwards is not a failure")
    func stoppedIsFinal() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        let log = StateLog()
        try session.start { log.append($0) }
        let process = try #require(launcher.process)

        process.emit(.state(.running, code: nil))
        process.emit(.state(.stopped, code: nil))
        process.exit(0)

        #expect(session.state == .stopped)
        #expect(log.states == [.starting, .running, .stopped])
    }

    @Test("a failed event becomes a failed state with its message")
    func failedEvent() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        try session.start { _ in }
        let process = try #require(launcher.process)

        process.emit(.failed("no firmware"))

        #expect(session.state == .failed("no firmware"))
    }

    @Test("warning events and garbage lines leave the state alone")
    func warningsAndGarbageIgnored() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        try session.start { _ in }
        let process = try #require(launcher.process)

        process.emit(.warning("a shared folder is missing"))
        process.handlers.onLine("not json at all")

        #expect(session.state == .starting)
    }

    @Test("requestPowerOff writes the power-off command and reports stopping")
    func powerOffCommand() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        try session.start { _ in }
        let process = try #require(launcher.process)
        process.emit(.state(.running, code: nil))

        try session.requestPowerOff()

        #expect(process.sentLines == [#"{"command":"powerOff"}"#])
        #expect(session.state == .stopping)
    }

    @Test("requestPowerOff before start throws and writes nothing")
    func powerOffBeforeStart() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)

        #expect(throws: VMLaunchError.self) {
            try session.requestPowerOff()
        }
        #expect(launcher.launchCount == 0)
    }

    @Test("showDisplay writes the show-display command")
    func showDisplayCommand() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        try session.start { _ in }
        let process = try #require(launcher.process)

        session.showDisplay()

        #expect(process.sentLines == [#"{"command":"showDisplay"}"#])
    }

    @Test("stop writes the stop command and waits for the helper, without terminating it at once")
    func stopWritesCommand() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher, stopTimeout: 0.05)
        try session.start { _ in }
        let process = try #require(launcher.process)

        session.stop()

        #expect(process.sentLines == [#"{"command":"stop"}"#])
        #expect(process.terminateCount == 0)
    }

    @Test("stop terminates the helper when it does not exit within the timeout")
    func stopTimeoutTerminates() async throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher, stopTimeout: 0.05)
        try session.start { _ in }
        let process = try #require(launcher.process)

        session.stop()

        #expect(await waitUntilTrue { process.terminateCount == 1 })
        process.exit(15)
        #expect(session.state == .stopped)
    }

    @Test("a helper that reports stopped in time is not terminated")
    func stopInTimeIsNotTerminated() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher, stopTimeout: 0.05)
        try session.start { _ in }
        let process = try #require(launcher.process)

        session.stop()
        process.emit(.state(.stopped, code: nil))
        process.exit(0)
        Thread.sleep(forTimeInterval: 0.15)

        #expect(process.terminateCount == 0)
        #expect(session.state == .stopped)
    }

    @Test("a helper that exits without a final state fails the session with its status")
    func unexpectedExitFails() throws {
        let launcher = FakeHelperLauncher()
        let session = makeSession(launcher: launcher)
        let log = StateLog()
        try session.start { log.append($0) }
        let process = try #require(launcher.process)
        process.emit(.state(.running, code: nil))

        process.exit(2)

        #expect(session.state == .failed("the helper process ended unexpectedly (status 2)"))
        #expect(log.states.last == .failed("the helper process ended unexpectedly (status 2)"))
    }

    @Test("a launch failure throws from start and leaves the session failed")
    func launchFailure() throws {
        let launcher = FakeHelperLauncher()
        launcher.launchFailure = FakeLaunchError()
        let session = makeSession(launcher: launcher)

        #expect(throws: VMLaunchError.self) {
            try session.start { _ in }
        }
        guard case .failed = session.state else {
            Issue.record("a launch failure must leave the session failed, not \(session.state)")
            return
        }
    }
}
