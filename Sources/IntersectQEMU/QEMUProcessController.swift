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
///
/// Call `stop()` before dropping the controller: `deinit` only closes the bundle
/// lock, so children left running would outlive the object.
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
    /// Keeps the exit closure's child reference alive without a retain cycle.
    private var swtpmSlot = ChildSlot()
    private var qemuSlot = ChildSlot()
    /// The descriptor holding `flock` on `qemu/run.lock`, or -1 when none is held.
    private var lockFileDescriptor: Int32 = -1
    private var swtpmExitStatus: Int32?
    private var qemuExitStatus: Int32?
    /// True from the beginning of `start()` until it returns or throws.
    private var isStarting = false
    /// The thread inside `start()`, so a `stop()` from its own notification does
    /// not wait for itself.
    private var startingThread: Thread?
    /// Set by `stop()` to make an in-flight `start()` give up.
    private var cancelRequested = false
    /// True while `stop()` runs, so child exits are recorded rather than handled.
    private var isStopping = false
    /// True while a child exit is being turned into `.exited`.
    private var isShuttingDown = false
    /// The thread handling a child exit, for the same reason as `startingThread`.
    private var shuttingDownThread: Thread?

    /// Holds the child an exit closure belongs to. The closure refers to this
    /// weakly, so a child and its own closure never keep each other alive. A fresh
    /// slot per launch is what separates this run's child from the last one's.
    private final class ChildSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: QEMUChildProcess?

        init(child: QEMUChildProcess? = nil) {
            stored = child
        }

        var child: QEMUChildProcess? {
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

    deinit {
        // The flock is released when the descriptor closes. The children are not
        // stopped here, so callers must always call `stop()`.
        lock.lock()
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()
        if descriptor >= 0 { close(descriptor) }
    }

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
        // 1. State, and the mark that this controller is starting. One section,
        // so two callers can never both pass the check.
        lock.lock()
        let current = currentState
        let busy = isStarting || isStopping || isShuttingDown
        guard !busy, Self.isTerminal(current) else {
            lock.unlock()
            throw QEMUControllerError.invalidState("start")
        }
        isStarting = true
        startingThread = Thread.current
        cancelRequested = false
        swtpmExitStatus = nil
        qemuExitStatus = nil
        lock.unlock()

        defer {
            // Only this `start()` clears its own mark.
            lock.lock()
            isStarting = false
            startingThread = nil
            cancelRequested = false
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
            try launch(
                executable: plan.swtpmExecutable,
                arguments: plan.swtpmArguments,
                workingDirectory: plan.swtpmWorkingDirectory,
                logFile: bundle.url.appendingPathComponent("qemu/swtpm.log"),
                kind: .swtpm
            )

            // 5. Its socket.
            try waitForSocket(at: plan.swtpmSocket, name: "swtpm", kind: .swtpm)

            // 6. qemu.
            try launch(
                executable: plan.qemuExecutable,
                arguments: plan.qemuArguments,
                workingDirectory: nil,
                logFile: bundle.url.appendingPathComponent("qemu/qemu.log"),
                kind: .qemu
            )

            try waitForSocket(at: plan.qmpSocket, name: "qemu", kind: .qemu)

            // 7. QMP.
            let session = makeQMP(plan.qmpSocket)
            lock.lock()
            qmp = session
            lock.unlock()
            try connectWithRetries(session)

            // 8. The state the guest starts in, unless `stop()` asked us to give up
            // while the last connection attempt was in flight.
            try throwIfCancelled()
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
        // The guest may have ended while the command was in flight: only a state
        // that is still `.paused` becomes `.running`.
        setState(.running, from: .paused)
    }

    /// running → paused, through QMP `stop`.
    public func pause() throws {
        let session = try session(for: .running, operation: "pause")
        _ = try session.execute("stop", arguments: nil)
        setState(.paused, from: .running)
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
        // A child-driven shutdown owns the children; wait for it to finish rather
        // than return while qemu may still be writing to the disk.
        if isShuttingDown {
            let ownThread = shuttingDownThread === Thread.current
            lock.unlock()
            if !ownThread { waitForShutdownToFinish() }
            return
        }
        // A start in flight is cancelled and awaited: its own clean-up puts the
        // controller back to `.stopped`.
        if isStarting {
            let ownThread = startingThread === Thread.current
            cancelRequested = true
            lock.unlock()
            if !ownThread { waitForStartToFinish() }
            return
        }
        let current = currentState
        if Self.isTerminal(current) || isStopping {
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
        releaseResources()

        lock.lock()
        isStopping = false
        lock.unlock()
    }

    /// Waits for an in-flight `start()` to return, which also cancels it.
    private func waitForStartToFinish() {
        poll(until: { [weak self] in
            guard let self else { return true }
            self.lock.lock()
            defer { self.lock.unlock() }
            return !self.isStarting
        })
    }

    /// Waits out a child-driven shutdown, which ends in a terminal state.
    private func waitForShutdownToFinish() {
        poll(until: { [weak self] in
            guard let self else { return true }
            self.lock.lock()
            defer { self.lock.unlock() }
            return !self.isShuttingDown
        })
    }

    /// Polls `condition` while it is false. No lock is held between checks.
    private func poll(until condition: () -> Bool) {
        while !condition() {
            Thread.sleep(forTimeInterval: 0.01)
        }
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
        guard unlink(url.path) == 0 else {
            throw QEMUControllerError.socketPathOccupied(url.path)
        }
    }

    /// Waits for a socket to appear, watching the child that should create it.
    /// The child's exit is checked before the socket: a child that binds and then
    /// dies at once leaves its socket behind, and must still be reported.
    private func waitForSocket(at url: URL, name: String, kind: ChildKind) throws {
        let deadline = Date().addingTimeInterval(socketTimeout)
        while true {
            try throwIfCancelled()
            if let status = exitStatus(of: kind) {
                throw QEMUControllerError.childExited(name: name, status: status)
            }
            if Self.isSocket(at: url) { return }
            if Date() >= deadline {
                throw QEMUControllerError.socketTimeout(url.path)
            }
            Thread.sleep(forTimeInterval: Self.pollInterval)
        }
    }

    /// Connects, retrying a refused connection a few times: the first attempt plus
    /// `connectionRetryLimit` retries. Each attempt re-checks for cancellation.
    private func connectWithRetries(_ session: QMPSession) throws {
        var retries = 0
        while true {
            try throwIfCancelled()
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

    /// Throws when `stop()` asked an in-flight `start()` to give up.
    private func throwIfCancelled() throws {
        lock.lock()
        let cancelled = cancelRequested
        lock.unlock()
        if cancelled { throw QEMUControllerError.invalidState("start") }
    }

    /// Starts one child and remembers it. A launcher failure becomes `.launchFailed`.
    private func launch(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        logFile: URL,
        kind: ChildKind
    ) throws {
        // A fresh slot per launch: an exit notification that refers to an older
        // slot is from a previous run and must be ignored.
        let slot = ChildSlot()
        lock.lock()
        switch kind {
        case .swtpm: swtpmSlot = slot
        case .qemu: qemuSlot = slot
        }
        lock.unlock()

        let child: QEMUChildProcess
        do {
            child = try launcher.launch(
                executable: executable,
                arguments: arguments,
                workingDirectory: workingDirectory,
                logFile: logFile,
                onExit: { [weak self, weak slot] status in
                    guard let slot else { return }
                    self?.childExited(kind, from: slot, status: status)
                }
            )
        } catch {
            throw QEMUControllerError.launchFailed(executable.path)
        }
        slot.child = child

        lock.lock()
        switch kind {
        case .swtpm: swtpm = child
        case .qemu: qemu = child
        }
        lock.unlock()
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
        swtpmSlot = ChildSlot()
        qemuSlot = ChildSlot()
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()

        if let qemuChild { forceStop(qemuChild) }
        if let swtpmChild { forceStop(swtpmChild) }
        session?.close()
        releaseBundleLock(descriptor)
        setState(.stopped)
    }

    /// Forgets the children, the connection and the bundle lock, then says `.stopped`.
    private func releaseResources() {
        lock.lock()
        qmp = nil
        qemu = nil
        swtpm = nil
        swtpmSlot = ChildSlot()
        qemuSlot = ChildSlot()
        let descriptor = lockFileDescriptor
        lockFileDescriptor = -1
        lock.unlock()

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

    /// Called by the launcher, on a thread of its own, once per child. `from` names
    /// the launch the notification belongs to: anything from an earlier run is
    /// discarded, so a late exit cannot be mistaken for this run's child.
    private func childExited(_ kind: ChildKind, from slot: ChildSlot, status: Int32) {
        lock.lock()
        let currentSlot = kind == .swtpm ? swtpmSlot : qemuSlot
        let current = kind == .swtpm ? swtpm : qemu
        // The notification must belong to the current launch, and to the child that
        // launch produced: an earlier run's notification is dropped. A child that
        // died inside `launch` has no stored child yet, so identity is checked only
        // when there is one.
        guard slot === currentSlot else {
            lock.unlock()
            return
        }
        if let current, let produced = slot.child, produced !== current {
            lock.unlock()
            return
        }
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
        shuttingDownThread = Thread.current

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
        lock.lock()
        swtpmSlot = ChildSlot()
        qemuSlot = ChildSlot()
        lock.unlock()

        setState(.exited(status))

        lock.lock()
        isShuttingDown = false
        shuttingDownThread = nil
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

    /// Replaces the state and notifies, in that order, under one lock, so the
    /// notifications arrive in the order of the state writes.
    private func setState(_ newState: QEMURunState, from expected: QEMURunState? = nil) {
        notificationLock.lock()
        defer { notificationLock.unlock() }

        lock.lock()
        if let expected, currentState != expected {
            lock.unlock()
            return
        }
        let changed = currentState != newState
        currentState = newState
        let handler = stateChangeHandler
        lock.unlock()

        guard changed, let handler else { return }
        handler(newState)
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
