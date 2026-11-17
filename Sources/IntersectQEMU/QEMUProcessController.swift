// Runs one VM: swtpm and qemu-system-aarch64 as children, driven through QMP.

import Foundation
import IntersectCore

// MARK: - States and errors

public enum QEMURunState: Equatable, Sendable {
    /// Never started, or stopped with `stop()`.
    case stopped
    /// Held by `-S`, or paused with `pause()`.
    case paused
    case running
    /// qemu ended on its own, including a guest power-off. The exit code.
    case exited(Int32)
}

public enum QEMUControllerError: Error, Equatable, Sendable {
    /// Another controller already uses the same bundle. The bundle's path.
    case alreadyRunning(String)
    /// Not possible in the current state. The operation name, such as "start".
    case invalidState(String)
    /// Something other than a socket is in the way of the socket path.
    case socketPathOccupied(String)
    /// The process could not be started. The executable's path.
    case launchFailed(String)
    /// The socket did not appear in time. The socket's path.
    case socketTimeout(String)
    /// A child ended while the controller was preparing. "swtpm" or "qemu".
    case childExited(name: String, status: Int32)
}

// MARK: - Controller

/// Owns the swtpm and qemu children of one bundle and the QMP connection to qemu.
public final class QEMUProcessController: @unchecked Sendable {

    /// How often the socket paths and the children are checked, in seconds.
    private static let pollInterval: TimeInterval = 0.05
    /// How long a child is given to leave after SIGTERM, in seconds.
    private static let terminateGrace: TimeInterval = 1
    /// How long `start()` waits between QMP connection attempts, in seconds.
    private static let connectionRetryDelay: TimeInterval = 0.1
    /// How many times a failed QMP connection is retried before giving up.
    private static let connectionRetryLimit = 3

    private enum ChildKind {
        case swtpm
        case qemu
    }

    private let bundle: VMBundle
    private let plan: QEMULaunchPlan
    private let launcher: QEMUProcessLauncher
    private let makeQMP: (URL) -> QMPSession
    private let socketTimeout: TimeInterval

    /// Guards the state, the children, the QMP session and the bundle lock.
    private let lock = NSLock()
    /// Keeps `onStateChange` calls in order without holding `lock`.
    private let notificationLock = NSRecursiveLock()

    private var currentState: QEMURunState = .stopped
    private var stateChangeHandler: (@Sendable (QEMURunState) -> Void)?
    private var qmp: QMPSession?
    private var swtpm: QEMUChildProcess?
    private var qemu: QEMUChildProcess?
    /// The descriptor holding `flock` on `qemu/run.lock`, or -1 when none is held.
    private var lockFileDescriptor: Int32 = -1
    private var swtpmExitStatus: Int32?
    private var qemuExitStatus: Int32?
    /// True from the beginning of `start()` until it returns or throws.
    private var isStarting = false
    /// True while `stop()` runs, so child exits are recorded rather than handled.
    private var isStopping = false
    /// True while a child exit is being turned into `.exited`.
    private var isShuttingDown = false

    public init(
        bundle: VMBundle,
        plan: QEMULaunchPlan,
        launcher: QEMUProcessLauncher = FoundationProcessLauncher(),
        makeQMP: @escaping (URL) -> QMPSession = { QMPClient(socketPath: $0) },
        socketTimeout: TimeInterval = 10
    ) {
        self.bundle = bundle
        self.plan = plan
        self.launcher = launcher
        self.makeQMP = makeQMP
        self.socketTimeout = socketTimeout
    }

    // MARK: - Public state

    public var state: QEMURunState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// Called on every state change, from whichever thread made the change.
    public var onStateChange: (@Sendable (QEMURunState) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stateChangeHandler
        }
        set {
            lock.lock()
            stateChangeHandler = newValue
            lock.unlock()
        }
    }

    // MARK: - start()

    public func start() throws {
        // 1. State.
        lock.lock()
        let current = currentState
        let busy = isStarting || isStopping || isShuttingDown
        lock.unlock()

        guard !busy, Self.isTerminal(current) else {
            throw QEMUControllerError.invalidState("start")
        }

        lock.lock()
        isStarting = true
        swtpmExitStatus = nil
        qemuExitStatus = nil
        lock.unlock()

        defer {
            lock.lock()
            isStarting = false
            lock.unlock()
        }

        // 2. Bundle lock.
        let descriptor = try acquireBundleLock()
        lock.lock()
        lockFileDescriptor = descriptor
        lock.unlock()

        do {
            // 3. Sockets left behind by an earlier run.
            try clearSocket(at: plan.qmpSocket)
            try clearSocket(at: plan.swtpmSocket)

            // 4. swtpm.
            let swtpmChild = try launch(
                executable: plan.swtpmExecutable,
                arguments: plan.swtpmArguments,
                workingDirectory: plan.swtpmWorkingDirectory,
                logFile: bundle.url.appendingPathComponent("qemu/swtpm.log"),
                kind: .swtpm
            )

            // 5. Its socket.
            try waitForSocket(at: plan.swtpmSocket, name: "swtpm") { [weak self] in
                self?.exitStatus(of: .swtpm)
            }

            // 6. qemu.
            try launch(
                executable: plan.qemuExecutable,
                arguments: plan.qemuArguments,
                workingDirectory: nil,
                logFile: bundle.url.appendingPathComponent("qemu/qemu.log"),
                kind: .qemu
            )

            try waitForSocket(at: plan.qmpSocket, name: "qemu") { [weak self] in
                self?.exitStatus(of: .qemu)
            }

            // 7. QMP.
            let session = makeQMP(plan.qmpSocket)
            lock.lock()
            qmp = session
            lock.unlock()
            try connectWithRetries(session)

            // 8. The state the guest starts in.
            setState(plan.qemuArguments.contains("-S") ? .paused : .running)
        } catch {
            cleanUpAfterFailedStart()
            throw error
        }
    }

    // MARK: - Guest commands

    /// paused → running, through QMP `cont`.
    public func resume() throws {
        let session = try session(for: .paused, operation: "resume")
        _ = try session.execute("cont", arguments: nil)
        setState(.running)
    }

    /// running → paused, through QMP `stop`.
    public func pause() throws {
        let session = try session(for: .running, operation: "pause")
        _ = try session.execute("stop", arguments: nil)
        setState(.paused)
    }

    /// Asks the guest for an ACPI power button press, through QMP `system_powerdown`.
    public func requestPowerOff() throws {
        lock.lock()
        let current = currentState
        let session = qmp
        lock.unlock()

        switch current {
        case .running, .paused:
            break
        case .stopped, .exited:
            throw QEMUControllerError.invalidState("requestPowerOff")
        }

        guard let session else {
            throw QEMUControllerError.invalidState("requestPowerOff")
        }
        _ = try session.execute("system_powerdown", arguments: nil)
    }

    // MARK: - stop()

    /// Stops both children, whatever the state. Harmless when already stopped.
    public func stop(timeout: TimeInterval = 5) {
        lock.lock()
        let current = currentState
        if Self.isTerminal(current) || isStopping || isShuttingDown {
            lock.unlock()
            return
        }
        isStopping = true
        let session = qmp
        let qemuChild = qemu
        let swtpmChild = swtpm
        lock.unlock()

        // 2. Ask qemu to leave; a rejected or dropped command is ignored.
        if let session {
            _ = try? session.execute("quit", arguments: nil)
        }

        // 3. qemu: wait, then SIGTERM, then SIGKILL.
        if let qemuChild {
            shutDown(qemuChild, timeout: timeout)
        }

        // 4. swtpm: it usually goes on its own once qemu disconnects.
        if let swtpmChild, swtpmChild.isRunning {
            forceStop(swtpmChild)
        }

        // 5. The connection, the bundle lock and the state.
        session?.close()

        lock.lock()
        qmp = nil
        qemu = nil
        swtpm = nil
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()

        releaseBundleLock(descriptor)
        setState(.stopped)

        lock.lock()
        isStopping = false
        lock.unlock()
    }

    // MARK: - Starting helpers

    /// Opens `qemu/run.lock` and takes an exclusive, non-blocking `flock` on it.
    private func acquireBundleLock() throws -> Int32 {
        let path = bundle.url.appendingPathComponent("qemu/run.lock").path
        let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else {
            throw POSIXError(Self.posixCode(errno))
        }

        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw QEMUControllerError.alreadyRunning(bundle.url.path)
            }
            throw POSIXError(Self.posixCode(code))
        }

        return descriptor
    }

    private func releaseBundleLock(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    /// Removes a socket left by an earlier run, and refuses anything else at the path.
    private func clearSocket(at url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(Self.posixCode(errno))
        }

        guard (status.st_mode & S_IFMT) == S_IFSOCK else {
            throw QEMUControllerError.socketPathOccupied(url.path)
        }
        unlink(url.path)
    }

    /// Waits for a socket to appear, watching the child that should create it.
    private func waitForSocket(
        at url: URL,
        name: String,
        exitStatus: () -> Int32?
    ) throws {
        let deadline = Date().addingTimeInterval(socketTimeout)
        while true {
            if Self.isSocket(at: url) { return }
            if let status = exitStatus() {
                throw QEMUControllerError.childExited(name: name, status: status)
            }
            if Date() >= deadline {
                throw QEMUControllerError.socketTimeout(url.path)
            }
            Thread.sleep(forTimeInterval: Self.pollInterval)
        }
    }

    /// Connects, retrying a refused connection a few times.
    private func connectWithRetries(_ session: QMPSession) throws {
        var retries = 0
        while true {
            do {
                try session.connect()
                return
            } catch let error as QMPError {
                guard case .connectionFailed = error,
                      retries < Self.connectionRetryLimit else {
                    throw error
                }
                retries += 1
                Thread.sleep(forTimeInterval: Self.connectionRetryDelay)
            }
        }
    }

    /// Starts one child and remembers it. A launcher failure becomes `.launchFailed`.
    @discardableResult
    private func launch(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        logFile: URL,
        kind: ChildKind
    ) throws -> QEMUChildProcess {
        let child: QEMUChildProcess
        do {
            child = try launcher.launch(
                executable: executable,
                arguments: arguments,
                workingDirectory: workingDirectory,
                logFile: logFile,
                onExit: { [weak self] status in
                    self?.childExited(kind, status: status)
                }
            )
        } catch {
            throw QEMUControllerError.launchFailed(executable.path)
        }

        lock.lock()
        switch kind {
        case .swtpm: swtpm = child
        case .qemu: qemu = child
        }
        lock.unlock()
        return child
    }

    /// Undoes a partly finished `start()`: children, QMP, lock, state.
    private func cleanUpAfterFailedStart() {
        lock.lock()
        let session = qmp
        let qemuChild = qemu
        let swtpmChild = swtpm
        qmp = nil
        qemu = nil
        swtpm = nil
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()

        if let qemuChild { forceStop(qemuChild) }
        if let swtpmChild { forceStop(swtpmChild) }
        session?.close()
        releaseBundleLock(descriptor)
        setState(.stopped)
    }

    // MARK: - Stopping helpers

    /// SIGTERM, a second's grace, then SIGKILL.
    private func forceStop(_ child: QEMUChildProcess) {
        guard child.isRunning else { return }
        child.terminate()
        if waitForExit(child, timeout: Self.terminateGrace) { return }
        child.kill()
    }

    /// Waits for the child to leave within `timeout`, then `forceStop`s it.
    private func shutDown(_ child: QEMUChildProcess, timeout: TimeInterval) {
        if waitForExit(child, timeout: timeout) { return }
        forceStop(child)
    }

    private func waitForExit(_ child: QEMUChildProcess, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    // MARK: - Child exit

    /// Called by the launcher, on a thread of its own, once per child.
    private func childExited(_ kind: ChildKind, status: Int32) {
        lock.lock()
        switch kind {
        case .swtpm: swtpmExitStatus = status
        case .qemu: qemuExitStatus = status
        }

        // While starting or stopping the exit is only recorded: the caller of
        // `start()` / `stop()` decides what it means.
        let handledElsewhere = isStarting || isStopping || isShuttingDown
        guard !handledElsewhere, !Self.isTerminal(currentState) else {
            lock.unlock()
            return
        }
        isShuttingDown = true

        let session = qmp
        let qemuChild = qemu
        let swtpmChild = swtpm
        qmp = nil
        qemu = nil
        swtpm = nil
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()

        switch kind {
        case .qemu:
            // qemu's exit is final for the VM.
            session?.close()
            if let swtpmChild, swtpmChild.isRunning {
                swtpmChild.terminate()
            }
        case .swtpm:
            // swtpm is useless without its guest, so qemu is stopped as `stop()` does.
            if let session {
                _ = try? session.execute("quit", arguments: nil)
            }
            if let qemuChild {
                shutDown(qemuChild, timeout: 5)
            }
            session?.close()
        }

        releaseBundleLock(descriptor)
        setState(.exited(status))

        lock.lock()
        isShuttingDown = false
        lock.unlock()
    }

    private func exitStatus(of kind: ChildKind) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        switch kind {
        case .swtpm: return swtpmExitStatus
        case .qemu: return qemuExitStatus
        }
    }

    // MARK: - State

    private func setState(_ newState: QEMURunState) {
        lock.lock()
        let changed = currentState != newState
        currentState = newState
        let handler = stateChangeHandler
        lock.unlock()

        guard changed, let handler else { return }
        notificationLock.lock()
        handler(newState)
        notificationLock.unlock()
    }

    /// The QMP session, provided the controller is in the state the command needs.
    private func session(for required: QEMURunState, operation: String) throws -> QMPSession {
        lock.lock()
        let current = currentState
        let session = qmp
        lock.unlock()

        guard current == required, let session else {
            throw QEMUControllerError.invalidState(operation)
        }
        return session
    }

    // MARK: - Small utilities

    private static func isTerminal(_ state: QEMURunState) -> Bool {
        switch state {
        case .stopped, .exited: return true
        case .paused, .running: return false
        }
    }

    private static func isSocket(at url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return false }
        return (status.st_mode & S_IFMT) == S_IFSOCK
    }

    private static func posixCode(_ code: Int32) -> POSIXErrorCode {
        POSIXErrorCode(rawValue: code) ?? .EIO
    }
}
