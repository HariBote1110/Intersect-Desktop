// The seam between `intersect start` and the QEMU backend: a runner protocol, the
// factory that makes one, and the thin wrapper around `QEMUProcessController`.

import Dispatch
import Foundation
import IntersectCore
import IntersectQEMU

/// One running VM, as `intersect start` needs it.
public protocol VMRunner: AnyObject {
    func start() throws
    func requestPowerOff() throws
    func stop()
    /// Blocks until the VM has finished and reports the final state
    /// (`.exited(n)` or `.stopped`).
    func waitUntilFinished() -> QEMURunState
}

/// Everything `intersect start` uses to touch the outside world, so tests can
/// replace it with fakes and never start QEMU.
public struct VMRunnerFactory: @unchecked Sendable {
    /// Builds the runner for a prepared bundle and its launch plan.
    public var makeRunner: (VMBundle, QEMULaunchPlan) -> VMRunner
    /// Whether a tool or firmware file is installed; the default asks the file system.
    public var fileExists: (String) -> Bool
    /// Installs a handler for SIGINT and SIGTERM; it must be safe to call from
    /// another thread. The default keeps dispatch sources alive for the process.
    public var installSignalHandler: (@escaping () -> Void) -> Void
    /// Used for the socket directory's name, `/tmp/intersect-<uid>`.
    public var userID: UInt32

    public init(
        makeRunner: @escaping (VMBundle, QEMULaunchPlan) -> VMRunner,
        fileExists: @escaping (String) -> Bool,
        installSignalHandler: @escaping (@escaping () -> Void) -> Void,
        userID: UInt32
    ) {
        self.makeRunner = makeRunner
        self.fileExists = fileExists
        self.installSignalHandler = installSignalHandler
        self.userID = userID
    }

    /// The production set-up: real QEMU, the file system and the process's signals.
    public static let live = VMRunnerFactory(
        makeRunner: { bundle, plan in QEMUProcessRunner(bundle: bundle, plan: plan) },
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        installSignalHandler: { handler in SignalHandling.install(handler) },
        userID: getuid()
    )
}

// MARK: - The QEMU wrapper

/// Adapts `QEMUProcessController` to `VMRunner`: `waitUntilFinished()` waits on a
/// condition variable until the controller reports `.exited` or `.stopped`.
public final class QEMUProcessRunner: VMRunner {

    /// The last terminal state the controller reported.
    private final class Completion: @unchecked Sendable {
        private let condition = NSCondition()
        private var state: QEMURunState?

        func record(_ state: QEMURunState) {
            switch state {
            case .exited, .stopped:
                break
            case .paused, .running:
                return
            }

            condition.lock()
            if self.state == nil {
                self.state = state
            }
            condition.broadcast()
            condition.unlock()
        }

        func wait() -> QEMURunState {
            condition.lock()
            while state == nil {
                condition.wait()
            }
            let finished = state ?? .stopped
            condition.unlock()
            return finished
        }
    }

    private let controller: QEMUProcessController
    private let completion = Completion()

    public init(bundle: VMBundle, plan: QEMULaunchPlan) {
        let controller = QEMUProcessController(bundle: bundle, plan: plan)
        self.controller = controller
        controller.onStateChange = { [completion] state in
            completion.record(state)
        }
    }

    public func start() throws {
        try controller.start()
    }

    public func requestPowerOff() throws {
        try controller.requestPowerOff()
    }

    public func stop() {
        controller.stop()
    }

    public func waitUntilFinished() -> QEMURunState {
        // A state change that happened before the caller reached here would otherwise
        // never be announced again; `record` ignores anything but a final state.
        completion.record(controller.state)
        return completion.wait()
    }
}

// MARK: - Signals

/// Keeps the dispatch signal sources alive; without a reference the sources are
/// cancelled and the signals would be ignored.
private enum SignalHandling {
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [DispatchSourceSignal] = []

        func keep(_ source: DispatchSourceSignal) {
            lock.lock()
            sources.append(source)
            lock.unlock()
        }
    }

    private static let storage = Storage()
    private static let queue = DispatchQueue(label: "app.intersect.signals")

    /// Ignores the default actions of SIGINT and SIGTERM and calls `handler` instead.
    static func install(_ handler: @escaping () -> Void) {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler(handler: handler)
            source.resume()
            storage.keep(source)
        }
    }
}
