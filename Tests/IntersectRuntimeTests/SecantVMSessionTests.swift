// Tests for SecantVMSession: the states of a Secant VM, with the machine replaced by a fake.

import Foundation
import Testing
import IntersectCore
import SecantMachine
@testable import IntersectRuntime

/// A machine stand-in. The VM ends when the test calls `guestShutDown` or the session calls `stop`.
final class FakeSecantMachine: SecantMachineControllable, @unchecked Sendable {
    private let condition = NSCondition()
    private var ended = false
    private var endCode: Int32 = 0
    private var sink: SecantLogSink?

    /// Thrown by `build` / `start`.
    var buildError: Error?
    var startError: Error?

    private(set) var buildCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func build(logSink: SecantLogSink) throws {
        condition.lock()
        buildCount += 1
        sink = logSink
        condition.unlock()
        if let buildError { throw buildError }
    }

    func start() throws {
        condition.lock()
        startCount += 1
        condition.unlock()
        if let startError { throw startError }
    }

    func stop() {
        condition.lock()
        stopCount += 1
        ended = true
        endCode = 0
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilStopped() -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        while !ended {
            condition.wait()
        }
        return endCode
    }

    /// Writes console output the way the machine's threads do.
    func emit(_ text: String) {
        condition.lock()
        let target = sink
        condition.unlock()
        target?.write(.standardOutput, text)
    }

    /// The guest shut itself down with `code`.
    func guestShutDown(_ code: Int32) {
        condition.lock()
        ended = true
        endCode = code
        condition.broadcast()
        condition.unlock()
    }
}

/// An error whose text is given directly.
private struct FakeFailure: Error, CustomStringConvertible {
    let description: String
}

private let powerOffText = "Secant has no power button yet; shut Windows down from inside, or stop the VM"

private struct Fixture {
    let session: SecantVMSession
    let machine: FakeSecantMachine
    let bundle: VMBundle
    let base: URL
    let recorder = StateRecorder()
}

private func makeFixture() throws -> Fixture {
    let base = try makeTemporaryBase()
    let bundle = try makeVM(in: base.appendingPathComponent("root", isDirectory: true), backend: .intersect)
    let machine = FakeSecantMachine()
    let session = SecantVMSession(bundle: bundle, machine: machine)
    return Fixture(session: session, machine: machine, bundle: bundle, base: base)
}

/// Polls until the session reaches `state`, for up to five seconds.
private func waitFor(_ session: SecantVMSession, _ state: VMSessionState) {
    for _ in 0..<500 {
        if session.state == state { return }
        Thread.sleep(forTimeInterval: 0.01)
    }
    Issue.record("the session did not reach \(state); it is \(session.state)")
}

@Suite("SecantVMSession states")
struct SecantVMSessionStateTests {

    @Test("a session starts stopped")
    func startsStopped() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        #expect(fixture.session.state == .stopped)
        #expect(fixture.session.name == "win11")
    }

    @Test("start goes starting, running, and then exited with the guest's code")
    func guestShutDownCleanly() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let recorder = fixture.recorder

        try fixture.session.start { recorder.record($0) }
        #expect(fixture.session.state == .running)
        fixture.machine.guestShutDown(0)
        waitFor(fixture.session, .exited(0))

        #expect(recorder.states == [.starting, .running, .exited(0)])
        #expect(fixture.machine.buildCount == 1)
        #expect(fixture.machine.startCount == 1)
    }

    @Test("a non-zero exit from the guest is reported as that status")
    func nonZeroExit() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        try fixture.session.start { _ in }
        fixture.machine.guestShutDown(3)
        waitFor(fixture.session, .exited(3))
    }

    @Test("a failed build is failed, its text is kept, and start throws it again")
    func buildFailure() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        fixture.machine.buildError = FakeFailure(description: "disk is missing")
        let recorder = fixture.recorder

        let error = #expect(throws: VMLaunchError.self) {
            try fixture.session.start { recorder.record($0) }
        }
        #expect(error == .failed("disk is missing"))
        #expect(fixture.session.state == .failed("disk is missing"))
        #expect(recorder.states == [.starting, .failed("disk is missing")])
        #expect(fixture.machine.startCount == 0)
    }

    @Test("a failed start is failed the same way")
    func startFailure() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        fixture.machine.startError = FakeFailure(description: "hypervisor refused")

        let error = #expect(throws: VMLaunchError.self) {
            try fixture.session.start { _ in }
        }
        #expect(error == .failed("hypervisor refused"))
        #expect(fixture.session.state == .failed("hypervisor refused"))
    }

    @Test("a second start does nothing")
    func secondStartIsIgnored() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        try fixture.session.start { _ in }
        try fixture.session.start { _ in }
        #expect(fixture.machine.buildCount == 1)
        fixture.machine.guestShutDown(0)
        waitFor(fixture.session, .exited(0))
    }

    @Test("requestPowerOff throws, says there is no power button, and keeps the state")
    func powerOffIsUnavailable() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try fixture.session.start { _ in }

        let error = #expect(throws: VMLaunchError.self) {
            try fixture.session.requestPowerOff()
        }
        #expect(error == .unavailable(powerOffText))
        #expect(fixture.session.state == .running)
        fixture.machine.guestShutDown(0)
        waitFor(fixture.session, .exited(0))
    }

    @Test("stop moves to stopped and is not overwritten by the later exit")
    func stopMovesToStopped() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let recorder = fixture.recorder
        try fixture.session.start { recorder.record($0) }

        fixture.session.stop()
        #expect(fixture.session.state == .stopped)
        #expect(fixture.machine.stopCount == 1)
        Thread.sleep(forTimeInterval: 0.1)
        #expect(fixture.session.state == .stopped)
        #expect(recorder.states.last == .stopped)
    }

    @Test("stop before start leaves the session stopped")
    func stopBeforeStart() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        fixture.session.stop()
        #expect(fixture.session.state == .stopped)
    }
}

@Suite("SecantVMSession log file")
struct SecantVMSessionLogTests {

    @Test("console output is appended to secant/secant.log, which is created at start")
    func logFile() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let logURL = fixture.bundle.url.appendingPathComponent("secant/secant.log")

        try fixture.session.start { _ in }
        fixture.machine.emit("hello\n")
        fixture.machine.emit("again\n")
        fixture.session.stop()

        #expect(try String(contentsOf: logURL, encoding: .utf8) == "hello\nagain\n")
    }

    @Test("the log file exists even when the build fails")
    func logFileAfterFailedBuild() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        fixture.machine.buildError = FakeFailure(description: "boom")
        let logURL = fixture.bundle.url.appendingPathComponent("secant/secant.log")

        _ = #expect(throws: VMLaunchError.self) {
            try fixture.session.start { _ in }
        }
        #expect(FileManager.default.fileExists(atPath: logURL.path))
    }
}
