// A Secant VM run in this process: the session the CLI and, later, the app drive.
// Mirrors QEMUVMSession's locking and notification order.

import Foundation
import IntersectCore
import IntersectSecant
import SecantMachine

/// The display an app attaches to a Secant machine. The session calls `attach` after the
/// machine is built and before it starts, and `detach` once the machine has stopped.
/// Both run on the session's background threads: an implementation must not wait for
/// the main thread.
public protocol SecantSessionDisplay: AnyObject, Sendable {
    func attach(_ machine: SecantMachine)
    func detach()
}

/// What `SecantVMSession` needs from a machine, so tests can supply a fake.
protocol SecantMachineControllable: AnyObject, Sendable {
    /// The machine object the display receives. It is valid before `build`.
    var machine: SecantMachine { get }
    /// Sets up the machine. Its console output goes to `logSink` from now on.
    func build(logSink: SecantLogSink) throws
    func start() throws
    /// Presses the virtual power button; the guest then shuts itself down.
    func requestPowerButton() throws
    func stop()
    /// Blocks until the machine has torn down, and returns its exit code.
    func waitUntilStopped() -> Int32
}

/// The real machine, adapted to `SecantMachineControllable`.
final class SecantMachineAdapter: SecantMachineControllable, @unchecked Sendable {
    let machine: SecantMachine

    init(configuration: SecantMachineConfiguration) {
        machine = SecantMachine(configuration: configuration)
    }

    func build(logSink: SecantLogSink) throws {
        machine.logSink = logSink
        try machine.build(diagnostics: SecantDiagnostics())
    }

    func start() throws { try machine.start() }
    func requestPowerButton() throws { try machine.requestPowerButton() }
    func stop() { machine.stop() }
    func waitUntilStopped() -> Int32 { machine.waitUntilStopped() }
}

/// Appends console output to one file. Writes come from several threads.
private final class SecantLogFile: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?

    /// Creates the file when it is missing and opens it for appending.
    init(url: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: url.path) {
            guard fileManager.createFile(atPath: url.path, contents: nil) else {
                throw VMLaunchError.failed("cannot create the log file \(url.path)")
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        _ = try handle.seekToEnd()
        self.handle = handle
    }

    func write(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.write(contentsOf: Data(text.utf8))
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
    }
}

/// One Secant VM. Thread-safe; state notifications may arrive on any thread.
public final class SecantVMSession: VMSession, @unchecked Sendable {

    private let bundle: VMBundle
    private let machine: any SecantMachineControllable
    private let display: (any SecantSessionDisplay)?

    /// Guards the fields below.
    private let lock = NSLock()
    /// Keeps the notifications in the order of the state writes.
    private let notificationLock = NSRecursiveLock()

    private var currentState: VMSessionState = .stopped
    private var stateChangeHandler: (@Sendable (VMSessionState) -> Void)?
    private var hasStarted = false
    private var stopRequested = false
    private var logFile: SecantLogFile?
    private var agentServer: VMAgentServer?
    /// True from `attach` until the matching `detach`, so `detach` runs once.
    private var isDisplayAttached = false

    public convenience init(bundle: VMBundle, plan: SecantLaunchPlan) {
        self.init(bundle: bundle, plan: plan, display: nil)
    }

    /// `display` receives the machine between build and start. Nil means no display.
    public convenience init(bundle: VMBundle, plan: SecantLaunchPlan, display: (any SecantSessionDisplay)?) {
        self.init(bundle: bundle, machine: SecantMachineAdapter(configuration: plan.configuration), display: display)
    }

    init(bundle: VMBundle, machine: any SecantMachineControllable, display: (any SecantSessionDisplay)? = nil) {
        self.bundle = bundle
        self.machine = machine
        self.display = display
    }

    public var name: String { bundle.definition.name }

    public var state: VMSessionState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// The path of the console log, `<bundle>/secant/secant.log`.
    public var logURL: URL {
        bundle.url.appendingPathComponent("secant/secant.log")
    }

    public func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        lock.lock()
        guard !hasStarted else {
            lock.unlock()
            return
        }
        hasStarted = true
        stateChangeHandler = onStateChange
        lock.unlock()

        setState(.starting)

        do {
            let log = try SecantLogFile(url: logURL)
            lock.lock()
            logFile = log
            lock.unlock()
            try machine.build(logSink: SecantLogSink { _, text in log.write(text) })
            attachDisplay()
            try machine.start()
            startAgentServer()
        } catch {
            stopAgentServer()
            detachDisplay()
            let message = describe(error)
            setState(.failed(message))
            throw VMLaunchError.failed(message)
        }

        setState(.running)
        watchForExit()
    }

    /// Asks the guest to shut down by pressing the virtual power button. Windows answers
    /// with its own shutdown; the session stays `.stopping` until the machine powers off.
    public func requestPowerOff() throws {
        do {
            try machine.requestPowerButton()
        } catch {
            throw VMLaunchError.failed((error as? CustomStringConvertible)?.description ?? error.localizedDescription)
        }
        setState(.stopping)
    }

    /// Stops the machine and waits for its teardown. Stopping a VM that never started is a no-op.
    public func stop() {
        lock.lock()
        stopRequested = true
        lock.unlock()

        stopAgentServer()
        machine.stop()
        _ = machine.waitUntilStopped()
        detachDisplay()
        setState(.stopped)
    }

    // MARK: - Exit

    /// Waits on a background thread for the machine to end by itself.
    private func watchForExit() {
        let machine = self.machine
        let thread = Thread { [weak self] in
            let code = machine.waitUntilStopped()
            self?.machineEnded(code)
        }
        thread.start()
    }

    /// Records the machine's own end. A stop requested by `stop()` keeps its `.stopped` state.
    private func machineEnded(_ code: Int32) {
        stopAgentServer()
        detachDisplay()
        lock.lock()
        let log = logFile
        logFile = nil
        let stopped = stopRequested
        lock.unlock()

        log?.close()
        guard !stopped else { return }
        setState(.exited(code))
    }

    // MARK: - AI Agent Automation Server

    private func startAgentServer() {
        guard machine is SecantMachineAdapter else { return }
        let liveMachine = machine.machine
        let socketPath = VMAgentServer.defaultSocketPath(for: bundle.url)
        let pointerFile = bundle.url.appendingPathComponent("secant/agent-socket")
        let vmName = bundle.definition.name
        let logPath = logURL.path

        let server = VMAgentServer(socketPath: socketPath, pointerFileURL: pointerFile) { request in
            switch request.action {
            case "info":
                let size = liveMachine.currentDisplaySize()
                return VMAgentResponse(
                    ok: true,
                    name: vmName,
                    width: size.width,
                    height: size.height,
                    logPath: logPath,
                    socketPath: socketPath
                )

            case "screenshot":
                let destPath = request.path ?? "/tmp/intersect-screen.png"
                do {
                    let size = try liveMachine.captureScreenshot(to: URL(fileURLWithPath: destPath))
                    return VMAgentResponse(
                        ok: true,
                        width: size.width,
                        height: size.height,
                        path: destPath
                    )
                } catch {
                    return VMAgentResponse(ok: false, error: String(describing: error))
                }

            case "control":
                do {
                    let result = try liveMachine.executeControlCommands(request.commands ?? [])
                    return VMAgentResponse(
                        ok: true,
                        executed: result.executed,
                        ignored: result.ignored
                    )
                } catch {
                    return VMAgentResponse(ok: false, error: String(describing: error))
                }

            case "logs":
                let maxLines = max(1, min(request.lines ?? 80, 1000))
                if let text = try? String(contentsOfFile: logPath, encoding: .utf8) {
                    let tail = text.split(separator: "\n", omittingEmptySubsequences: false)
                        .suffix(maxLines)
                        .joined(separator: "\n")
                    return VMAgentResponse(ok: true, logs: tail)
                }
                return VMAgentResponse(ok: false, error: "could not read log file \(logPath)")

            default:
                return VMAgentResponse(ok: false, error: "unknown action: \(request.action)")
            }
        }

        if (try? server.start()) != nil {
            lock.lock()
            agentServer = server
            lock.unlock()
        }
    }

    private func stopAgentServer() {
        lock.lock()
        let server = agentServer
        agentServer = nil
        lock.unlock()
        server?.stop()
    }

    // MARK: - Display

    /// Hands the built machine to the display. Called before the machine starts.
    private func attachDisplay() {
        guard let display else { return }
        lock.lock()
        isDisplayAttached = true
        lock.unlock()
        display.attach(machine.machine)
    }

    /// Releases the display once. Safe to call when nothing is attached.
    private func detachDisplay() {
        lock.lock()
        let wasAttached = isDisplayAttached
        isDisplayAttached = false
        lock.unlock()
        guard wasAttached, let display else { return }
        display.detach()
    }

    // MARK: - State

    /// The message for an error thrown while starting.
    private func describe(_ error: Error) -> String {
        (error as? CustomStringConvertible)?.description ?? error.localizedDescription
    }

    /// Replaces the state and notifies, in that order, under one lock, so the
    /// notifications arrive in the order of the state writes.
    private func setState(_ newState: VMSessionState) {
        notificationLock.lock()
        defer { notificationLock.unlock() }

        lock.lock()
        let changed = currentState != newState
        currentState = newState
        let handler = stateChangeHandler
        lock.unlock()

        guard changed, let handler else { return }
        handler(newState)
    }
}
