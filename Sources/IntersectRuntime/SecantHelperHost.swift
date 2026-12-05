// The helper process's side of a Secant VM (I4): it runs one session, writes the
// protocol lines, obeys the app's commands, and exits when the VM is final.

import Foundation
import IntersectCore

/// Runs in the helper process. All closures may be called from any thread.
public final class SecantHelperHost: @unchecked Sendable {

    private let session: any VMSession
    private let powerOffTimeout: TimeInterval
    private let emit: @Sendable (String) -> Void
    private let showDisplay: @Sendable () -> Void
    private let exit: @Sendable (Int32) -> Void

    /// Guards the fields below.
    private let lock = NSLock()
    private var isFinished = false
    private var stopTimer: DispatchWorkItem?

    /// - Parameters:
    ///   - emit: receives one protocol line (without its newline) to write to stdout.
    ///   - showDisplay: brings the VM's window forward.
    ///   - exit: ends the process with the given status. Called once, after the last line.
    public init(
        session: any VMSession,
        powerOffTimeout: TimeInterval = SecantHelperEOFPolicy.powerOffTimeout,
        emit: @escaping @Sendable (String) -> Void,
        showDisplay: @escaping @Sendable () -> Void,
        exit: @escaping @Sendable (Int32) -> Void
    ) {
        self.session = session
        self.powerOffTimeout = powerOffTimeout
        self.emit = emit
        self.showDisplay = showDisplay
        self.exit = exit
    }

    /// Starts the session. Blocks while the VM is built and started, so call it off the main thread.
    public func start() {
        do {
            // Strong on purpose: the host lives as long as the helper process does.
            try session.start(onStateChange: { state in self.sessionChanged(state) })
        } catch {
            report(.failed(VMLaunchMessages.describe(error, name: session.name)), exitCode: 1)
        }
    }

    /// Handles one line from the app. Unknown lines are ignored.
    public func receive(line: String) {
        guard let command = SecantHelperWire.command(from: line) else { return }
        switch command {
        case .powerOff:
            do {
                try session.requestPowerOff()
            } catch {
                report(.warning(VMLaunchMessages.describe(error, name: session.name)), exitCode: nil)
            }
        case .stop:
            stopSession()
        case .showDisplay:
            showDisplay()
        }
    }

    /// The app's end of the pipe has closed: the app quit or died. Shut the VM down
    /// as far as its state allows, then exit.
    public func inputClosed() {
        switch SecantHelperEOFPolicy.action(for: session.state) {
        case .exitNow:
            exitQuietly(code: 0)
        case .stopNow:
            stopSession()
        case .powerOffThenStop:
            try? session.requestPowerOff()
            scheduleStop()
        case .waitThenStop:
            scheduleStop()
        }
    }

    // MARK: - Reporting

    private func sessionChanged(_ state: VMSessionState) {
        switch state {
        case .starting:
            report(.state(.starting, code: nil), exitCode: nil)
        case .running, .paused:
            report(.state(.running, code: nil), exitCode: nil)
        case .stopping:
            report(.state(.stopping, code: nil), exitCode: nil)
        case .stopped:
            report(.state(.stopped, code: nil), exitCode: 0)
        case .exited(let code):
            report(.state(.exited, code: code), exitCode: 0)
        case .failed(let message):
            report(.failed(message), exitCode: 1)
        }
    }

    /// Writes one line, and exits after it when `exitCode` is set. Once finished, nothing more is written.
    private func report(_ event: SecantHelperEvent, exitCode: Int32?) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        if exitCode != nil {
            isFinished = true
            stopTimer?.cancel()
            stopTimer = nil
        }
        lock.unlock()

        emit(SecantHelperWire.line(for: event))
        if let exitCode {
            exit(exitCode)
        }
    }

    /// Exits without writing anything, for a helper that has nothing left to report.
    private func exitQuietly(code: Int32) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        stopTimer?.cancel()
        stopTimer = nil
        lock.unlock()
        exit(code)
    }

    // MARK: - Stopping

    /// Stops the session. If the session does not report `stopped`, the helper reports it.
    private func stopSession() {
        session.stop()
        report(.state(.stopped, code: nil), exitCode: 0)
    }

    /// Stops the VM after `powerOffTimeout`, unless the helper finishes first.
    private func scheduleStop() {
        let timer = DispatchWorkItem {
            self.stopIfUnfinished()
        }
        lock.lock()
        stopTimer?.cancel()
        stopTimer = timer
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + powerOffTimeout, execute: timer)
    }

    private func stopIfUnfinished() {
        lock.lock()
        let finished = isFinished
        lock.unlock()
        if !finished {
            stopSession()
        }
    }
}

/// Builds the session for a helper process: the named Secant VM, prepared the same way as
/// `intersect start` prepares it. The helper does not run other backends.
public enum SecantHelperSessions {

    /// - Returns: the session (not started) and the warnings of its preparation.
    public static func make(
        name: String,
        rootURL: URL,
        installMedia: [URL],
        answerMedia: URL? = nil,
        environment: VMLaunchEnvironment,
        display: @escaping @Sendable (VMBundle) -> (any SecantSessionDisplay)?
    ) throws -> (session: any VMSession, warnings: [String]) {
        let store = VMStore(rootDirectory: rootURL)
        let bundle = try store.load(named: name)
        guard bundle.definition.backend == .intersect else {
            throw VMLaunchError.failed("'\(name)' is not a Secant VM")
        }
        var request = VMLaunchRequest(
            name: name,
            installMedia: installMedia,
            answerMedia: answerMedia,
            clipboard: true
        )
        if bundle.definition.virtioGPU3D == true {
            request.graphics = .virtioGPU
        }
        let preparation = try VMLauncher.prepare(request, store: store, environment: environment)
        guard case .secant(let plan) = preparation.plan else {
            throw VMLaunchError.failed("'\(name)' is not a Secant VM")
        }
        let session = SecantVMSession(
            bundle: preparation.bundle,
            plan: plan,
            display: display(preparation.bundle)
        )
        return (session, preparation.warnings)
    }
}
