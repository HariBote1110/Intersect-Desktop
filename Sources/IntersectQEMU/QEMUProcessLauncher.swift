// Starts and signals the child processes the QEMU backend needs.

import Foundation

/// A QMP connection, as the controller sees it. `QMPClient` is the real one.
public protocol QMPSession: AnyObject {
    func connect() throws
    func execute(_ command: String, arguments: [String: QMPValue]?) throws -> QMPValue
    func close()
}

extension QMPClient: QMPSession {}

/// One child process, as the controller sees it.
public protocol QEMUChildProcess: AnyObject, Sendable {
    var processIdentifier: Int32 { get }
    var isRunning: Bool { get }
    func terminate()                 // SIGTERM
    func kill()                      // SIGKILL
}

/// Starts a child process. Tests replace this with a fake.
public protocol QEMUProcessLauncher: Sendable {
    /// Starts the process. Standard input is `/dev/null`; standard output and
    /// standard error are appended to `logFile`, which is created when missing.
    ///
    /// `onExit` is called exactly once, with the exit code. A process that ended on
    /// a signal reports 128 plus the signal number.
    func launch(executable: URL, arguments: [String], workingDirectory: URL?, logFile: URL,
                onExit: @escaping @Sendable (Int32) -> Void) throws -> QEMUChildProcess
}

/// The default launcher, built on `Foundation.Process`.
public struct FoundationProcessLauncher: QEMUProcessLauncher {

    public init() {}

    public func launch(
        executable: URL,
        arguments: [String],
        workingDirectory: URL?,
        logFile: URL,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> QEMUChildProcess {
        let log = try Self.openLogFile(at: logFile)

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = log
        process.standardError = log

        let child = FoundationChildProcess(process: process, log: log, onExit: onExit)
        process.terminationHandler = { finished in
            child.reportExit(status: FoundationChildProcess.status(of: finished))
        }

        do {
            try process.run()
        } catch {
            try? log.close()
            throw error
        }
        return child
    }

    /// Opens `url` for appending, creating it when it does not exist.
    private static func openLogFile(at url: URL) throws -> FileHandle {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: url.path) {
            guard fileManager.createFile(atPath: url.path, contents: nil) else {
                throw POSIXError(.EACCES)
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }
}

/// A `Process` wrapper that reports its exit exactly once and keeps the log open.
private final class FoundationChildProcess: QEMUChildProcess, @unchecked Sendable {

    private let lock = NSLock()
    private let process: Process
    private let log: FileHandle
    private let onExit: @Sendable (Int32) -> Void
    private var reported = false

    init(process: Process, log: FileHandle, onExit: @escaping @Sendable (Int32) -> Void) {
        self.process = process
        self.log = log
        self.onExit = onExit
    }

    var processIdentifier: Int32 {
        process.processIdentifier
    }

    var isRunning: Bool {
        process.isRunning
    }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
    }

    func kill() {
        // The child may die between this check and the signal below, and its
        // process identifier may then be reused: the window is very small on macOS
        // and is left as an accepted risk.
        guard process.isRunning else { return }
        Darwin.kill(process.processIdentifier, SIGKILL)
    }

    /// The exit code, or 128 plus the signal number when the process was signalled.
    static func status(of process: Process) -> Int32 {
        if process.terminationReason == .uncaughtSignal {
            return 128 + process.terminationStatus
        }
        return process.terminationStatus
    }

    /// Called from the process's termination handler, on a thread of its own.
    func reportExit(status: Int32) {
        lock.lock()
        guard !reported else {
            lock.unlock()
            return
        }
        reported = true
        lock.unlock()

        process.terminationHandler = nil
        try? log.synchronize()
        try? log.close()
        onExit(status)
    }
}
