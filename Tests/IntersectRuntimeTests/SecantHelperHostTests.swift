// The helper process's side of the line protocol (I4), with a fake session.

import Foundation
import Testing
import IntersectRuntime

/// A session whose state the test advances by hand.
private final class FakeHelperSession: VMSession, @unchecked Sendable {
    let name = "win"
    private let lock = NSLock()
    private var current: VMSessionState = .stopped
    private var handler: (@Sendable (VMSessionState) -> Void)?
    private var powerOffs = 0
    private var stops = 0
    private var startFailure: String?

    var state: VMSessionState {
        lock.withLock { current }
    }

    var powerOffCount: Int {
        lock.withLock { powerOffs }
    }

    var stopCount: Int {
        lock.withLock { stops }
    }

    /// When set, `start` reports `.failed` with this message and throws.
    func failStart(with message: String) {
        lock.withLock { startFailure = message }
    }

    func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        lock.withLock { handler = onStateChange }
        if let message = lock.withLock({ startFailure }) {
            advance(to: .failed(message))
            throw VMLaunchError.failed(message)
        }
        advance(to: .starting)
    }

    func requestPowerOff() throws {
        lock.withLock { powerOffs += 1 }
        advance(to: .stopping)
    }

    func stop() {
        lock.withLock { stops += 1 }
        advance(to: .stopped)
    }

    func advance(to state: VMSessionState) {
        let notify: (@Sendable (VMSessionState) -> Void)? = lock.withLock {
            current = state
            return handler
        }
        notify?(state)
    }
}

/// Collects what the host writes and asks for.
private final class HostOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var exits: [Int32] = []
    private var displays = 0

    func emit(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    func exit(_ code: Int32) {
        lock.withLock { exits.append(code) }
    }

    func showDisplay() {
        lock.withLock { displays += 1 }
    }

    var events: [SecantHelperEvent] {
        lock.withLock { lines }.compactMap { SecantHelperWire.event(from: $0) }
    }

    var exitCodes: [Int32] {
        lock.withLock { exits }
    }

    var displayCount: Int {
        lock.withLock { displays }
    }
}

private func makeHost(
    session: FakeHelperSession,
    output: HostOutput,
    powerOffTimeout: TimeInterval = 0.05
) -> SecantHelperHost {
    SecantHelperHost(
        session: session,
        powerOffTimeout: powerOffTimeout,
        emit: { output.emit($0) },
        showDisplay: { output.showDisplay() },
        exit: { output.exit($0) }
    )
}

/// Polls for up to two seconds, letting timers on background queues run.
private func waitUntilTrue(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

@Suite("SecantHelperHost")
struct SecantHelperHostTests {

    @Test("start reports starting and then running, and does not exit")
    func reportsStates() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)

        host.start()
        session.advance(to: .running)

        #expect(output.events == [.state(.starting, code: nil), .state(.running, code: nil)])
        #expect(output.exitCodes.isEmpty)
    }

    @Test("a stopped VM flushes its state and exits with status zero")
    func stoppedExitsZero() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()
        session.advance(to: .running)

        session.advance(to: .stopped)

        #expect(output.events.last == .state(.stopped, code: nil))
        #expect(output.exitCodes == [0])
    }

    @Test("an exited VM reports its code and the helper exits with status zero")
    func exitedReportsCode() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        session.advance(to: .exited(4))

        #expect(output.events.last == .state(.exited, code: 4))
        #expect(output.exitCodes == [0])
    }

    @Test("a failed VM reports a failed event and the helper exits with status one")
    func failedExitsOne() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        session.advance(to: .failed("boom"))

        #expect(output.events.last == .failed("boom"))
        #expect(output.exitCodes == [1])
    }

    @Test("a start that throws reports its message once and exits with status one")
    func startFailure() {
        let session = FakeHelperSession()
        session.failStart(with: "no firmware")
        let output = HostOutput()
        let host = makeHost(session: session, output: output)

        host.start()

        #expect(output.events.filter { if case .failed = $0 { return true } else { return false } } == [.failed("no firmware")])
        #expect(output.exitCodes == [1])
    }

    @Test("the power-off command calls the session's power button")
    func powerOffCommand() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        host.receive(line: SecantHelperWire.line(for: .powerOff))

        #expect(session.powerOffCount == 1)
        #expect(output.exitCodes.isEmpty)
    }

    @Test("the stop command stops the session and exits once it has stopped")
    func stopCommand() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        host.receive(line: SecantHelperWire.line(for: .stop))

        #expect(session.stopCount == 1)
        #expect(output.exitCodes == [0])
    }

    @Test("the show-display command calls the display closure")
    func showDisplayCommand() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        host.receive(line: SecantHelperWire.line(for: .showDisplay))

        #expect(output.displayCount == 1)
        #expect(output.exitCodes.isEmpty)
    }

    @Test("unknown lines are ignored")
    func unknownLinesIgnored() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        host.receive(line: "garbage")
        host.receive(line: #"{"command":"explode"}"#)

        #expect(session.powerOffCount == 0)
        #expect(session.stopCount == 0)
        #expect(output.displayCount == 0)
        #expect(output.exitCodes.isEmpty)
    }

    @Test("end of input while running presses the power button, then stops the VM after the timeout")
    func endOfInputWhileRunning() async {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output, powerOffTimeout: 0.05)
        host.start()
        session.advance(to: .running)

        host.inputClosed()

        #expect(session.powerOffCount == 1)
        #expect(await waitUntilTrue { session.stopCount == 1 })
    }

    @Test("end of input while the guest is shutting down exits when it has stopped, without a stop")
    func endOfInputGuestStopsInTime() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output, powerOffTimeout: 0.05)
        host.start()
        session.advance(to: .running)
        host.inputClosed()

        session.advance(to: .stopped)
        Thread.sleep(forTimeInterval: 0.15)

        #expect(output.exitCodes == [0])
        #expect(session.stopCount == 0)
    }

    @Test("end of input while starting stops at once")
    func endOfInputWhileStarting() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)
        host.start()

        host.inputClosed()

        #expect(session.stopCount == 1)
        #expect(session.powerOffCount == 0)
    }

    @Test("end of input while the session is already stopped exits without touching it")
    func endOfInputWhileStopped() {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output)

        host.inputClosed()

        #expect(output.exitCodes == [0])
        #expect(session.stopCount == 0)
        #expect(session.powerOffCount == 0)
    }

    @Test("end of input while stopping does not press the button again but still stops after the timeout")
    func endOfInputWhileStopping() async {
        let session = FakeHelperSession()
        let output = HostOutput()
        let host = makeHost(session: session, output: output, powerOffTimeout: 0.05)
        host.start()
        session.advance(to: .stopping)

        host.inputClosed()

        #expect(session.powerOffCount == 0)
        #expect(await waitUntilTrue { session.stopCount == 1 })
    }
}
