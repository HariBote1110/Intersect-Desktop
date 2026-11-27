// The app's side of a Secant VM that runs in a helper process (I4).

import Foundation

/// Starts a helper process and gives the app its output lines and its exit.
public protocol SecantHelperProcessLauncher: Sendable {
    /// Starts `executable` with `arguments`. `handlers` receive the lines the process
    /// writes to its standard output, and its exit status. Throws when it cannot start.
    func launch(
        executable: URL,
        arguments: [String],
        handlers: SecantHelperProcessHandlers
    ) throws -> any SecantHelperProcessHandle
}

/// Callbacks from a helper process. They may run on any thread.
public struct SecantHelperProcessHandlers: Sendable {
    public let onLine: @Sendable (String) -> Void
    public let onExit: @Sendable (Int32) -> Void

    public init(onLine: @escaping @Sendable (String) -> Void, onExit: @escaping @Sendable (Int32) -> Void) {
        self.onLine = onLine
        self.onExit = onExit
    }
}

/// The app's handle on a running helper process.
public protocol SecantHelperProcessHandle: AnyObject, Sendable {
    /// Writes one protocol line (without its newline) to the helper's standard input.
    func send(line: String)
    /// Kills the helper process if it is still running.
    func terminate()
}

/// A Secant VM session the app can drive through a helper process.
public protocol SecantHelperSession: VMSession {
    /// Brings the VM's display window forward, or reopens it.
    func showDisplay()
}

/// One Secant VM run by a helper process. The helper's final state is authoritative: a
/// helper that exits without one has failed.
public final class HelperVMSession: SecantHelperSession, @unchecked Sendable {

    public let name: String
    private let executable: URL
    private let arguments: [String]
    private let launcher: any SecantHelperProcessLauncher
    /// How long a stop waits for the helper before the process is terminated.
    private let stopTimeout: TimeInterval

    /// Guards the fields below.
    private let lock = NSLock()
    /// Keeps the notifications in the order of the state writes.
    private let notificationLock = NSRecursiveLock()

    private var currentState: VMSessionState = .stopped
    private var stateChangeHandler: (@Sendable (VMSessionState) -> Void)?
    private var hasStarted = false
    private var process: (any SecantHelperProcessHandle)?
    /// True once a final state arrived or the process ended.
    private var isFinished = false
    private var stopRequested = false
    private var terminationTimer: DispatchWorkItem?

    public init(
        name: String,
        executable: URL,
        arguments: [String],
        launcher: any SecantHelperProcessLauncher,
        stopTimeout: TimeInterval = 30
    ) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.launcher = launcher
        self.stopTimeout = stopTimeout
    }

    public var state: VMSessionState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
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

        let handlers = SecantHelperProcessHandlers(
            onLine: { [weak self] line in self?.receive(line: line) },
            onExit: { [weak self] status in self?.processEnded(status: status) }
        )
        do {
            let handle = try launcher.launch(executable: executable, arguments: arguments, handlers: handlers)
            lock.lock()
            process = handle
            lock.unlock()
        } catch {
            let message = "cannot start the helper process: \(VMLaunchMessages.describe(error, name: name))"
            lock.lock()
            isFinished = true
            lock.unlock()
            setState(.failed(message))
            throw VMLaunchError.failed(message)
        }
    }

    /// Presses the VM's power button through the helper. The state becomes `.stopping`.
    public func requestPowerOff() throws {
        lock.lock()
        let handle = isFinished ? nil : process
        lock.unlock()
        guard let handle else {
            throw VMLaunchError.failed("'\(name)' is not running")
        }
        handle.send(line: SecantHelperWire.line(for: .powerOff))
        setState(.stopping)
    }

    /// Asks the helper to stop the VM. If the helper is still running after `stopTimeout`,
    /// its process is terminated. Stopping a VM that never started does nothing.
    public func stop() {
        lock.lock()
        stopRequested = true
        let handle = isFinished ? nil : process
        guard let handle else {
            lock.unlock()
            return
        }
        terminationTimer?.cancel()
        // Strong on purpose: the timer must still run if the caller drops the session.
        // It is released when the helper's final state or exit cancels or clears it.
        let timer = DispatchWorkItem {
            self.terminateIfStillRunning(handle)
        }
        terminationTimer = timer
        lock.unlock()

        handle.send(line: SecantHelperWire.line(for: .stop))
        DispatchQueue.global().asyncAfter(deadline: .now() + stopTimeout, execute: timer)
    }

    public func showDisplay() {
        lock.lock()
        let handle = isFinished ? nil : process
        lock.unlock()
        handle?.send(line: SecantHelperWire.line(for: .showDisplay))
    }

    // MARK: - Helper output

    private func receive(line: String) {
        guard let event = SecantHelperWire.event(from: line) else { return }
        switch event {
        case .state(let state, let code):
            record(Self.sessionState(for: state, code: code), isFinal: Self.isFinal(state))
        case .failed(let message):
            record(.failed(message), isFinal: true)
        case .warning:
            // Warnings from the helper's preparation are not shown yet.
            return
        }
    }

    /// Maps a helper state to a session state. `paused` is never sent, so `exited`
    /// without a code is status zero.
    static func sessionState(for state: SecantHelperState, code: Int32?) -> VMSessionState {
        switch state {
        case .starting: return .starting
        case .running: return .running
        case .stopping: return .stopping
        case .stopped: return .stopped
        case .exited: return .exited(code ?? 0)
        }
    }

    private static func isFinal(_ state: SecantHelperState) -> Bool {
        switch state {
        case .stopped, .exited: return true
        case .starting, .running, .stopping: return false
        }
    }

    /// Applies a state from the helper, unless a final state already arrived.
    private func record(_ state: VMSessionState, isFinal: Bool) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        if isFinal {
            isFinished = true
            terminationTimer?.cancel()
            terminationTimer = nil
        }
        lock.unlock()
        setState(state)
    }

    /// The helper process has ended. Without a final state it has failed, unless the app asked it to stop.
    private func processEnded(status: Int32) {
        lock.lock()
        process = nil
        terminationTimer?.cancel()
        terminationTimer = nil
        let wasFinished = isFinished
        isFinished = true
        let stopped = stopRequested
        lock.unlock()

        guard !wasFinished else { return }
        setState(stopped ? .stopped : .failed("the helper process ended unexpectedly (status \(status))"))
    }

    private func terminateIfStillRunning(_ handle: any SecantHelperProcessHandle) {
        lock.lock()
        let current = process
        lock.unlock()
        guard let current, (current as AnyObject) === (handle as AnyObject) else { return }
        handle.terminate()
    }

    // MARK: - State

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

// MARK: - Foundation process

/// Starts helper processes with `Process`, one pipe each way.
public struct FoundationSecantHelperProcessLauncher: SecantHelperProcessLauncher {

    public init() {}

    public func launch(
        executable: URL,
        arguments: [String],
        handlers: SecantHelperProcessHandlers
    ) throws -> any SecantHelperProcessHandle {
        // A helper that has exited closes its end of the input pipe. A write to it must
        // fail as an error, not end the app with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output

        let splitter = LockedLineBuffer()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in splitter.append(data) {
                handlers.onLine(line)
            }
        }
        process.terminationHandler = { finished in
            // Deliver what is left in the pipe before reporting the exit, so the helper's
            // last state line is not lost.
            output.fileHandleForReading.readabilityHandler = nil
            let rest = output.fileHandleForReading.readDataToEndOfFile()
            for line in splitter.append(rest) + splitter.flush() {
                handlers.onLine(line)
            }
            handlers.onExit(finished.terminationStatus)
        }

        try process.run()
        return FoundationHelperProcessHandle(process: process, input: input.fileHandleForWriting)
    }
}

/// The split buffer, shared by the pipe's reader and the termination callback.
private final class LockedLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = SecantHelperLineBuffer()

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return buffer.append(data)
    }

    func flush() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return buffer.flush()
    }
}

private final class FoundationHelperProcessHandle: SecantHelperProcessHandle, @unchecked Sendable {
    private let process: Process
    private let input: FileHandle

    init(process: Process, input: FileHandle) {
        self.process = process
        self.input = input
    }

    func send(line: String) {
        // A helper that has already exited makes this throw; the exit is reported elsewhere.
        try? input.write(contentsOf: Data((line + "\n").utf8))
    }

    func terminate() {
        if process.isRunning {
            process.terminate()
        }
    }
}
