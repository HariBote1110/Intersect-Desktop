// Tests for QEMUProcessLauncher: real child processes started through Foundation.

import Foundation
import Testing
@testable import IntersectQEMU

// MARK: - Helpers

/// Collects exit codes from any thread.
private final class ExitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [Int32] = []

    func append(_ status: Int32) {
        lock.lock()
        statuses.append(status)
        lock.unlock()
    }

    var values: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return statuses
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return statuses.count
    }
}

private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("QEMUProcessLauncherTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// Polls `condition` until it holds or `seconds` pass, then reports the last result.
private func waitUntil(_ seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return condition()
}

private func text(at url: URL) -> String {
    guard let data = try? Data(contentsOf: url) else { return "" }
    return String(decoding: data, as: UTF8.self)
}

private let shell = URL(fileURLWithPath: "/bin/sh")

// MARK: - Exit status

@Suite("QEMUProcessLauncher exit status")
struct QEMUProcessLauncherExitTests {

    @Test("a child's exit code is reported once")
    func reportsExitStatusOnce() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        let child = try FoundationProcessLauncher().launch(
            executable: shell,
            arguments: ["-c", "echo hi; exit 3"],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(child.processIdentifier > 0)
        #expect(waitUntil { recorder.count >= 1 }, "the child must report its exit")
        Thread.sleep(forTimeInterval: 0.2)
        #expect(recorder.values == [3], "onExit must be called exactly once with the exit code")
        #expect(!child.isRunning)
    }

    @Test("standard output is written to the log file")
    func writesStandardOutputToLog() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        _ = try FoundationProcessLauncher().launch(
            executable: shell,
            arguments: ["-c", "echo hi; exit 0"],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(waitUntil { recorder.count == 1 })
        let contents = text(at: log)
        #expect(contents.contains("hi"), "the log must hold the child's output, got \(contents)")
    }

    @Test("the log file is created when it does not exist")
    func createsMissingLogFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("nested/child.log")
        try FileManager.default.createDirectory(
            at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let recorder = ExitRecorder()

        _ = try FoundationProcessLauncher().launch(
            executable: shell,
            arguments: ["-c", "echo created; exit 0"],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(waitUntil { recorder.count == 1 })
        #expect(FileManager.default.fileExists(atPath: log.path))
        #expect(text(at: log).contains("created"))
    }

    @Test("standard input is /dev/null, so a reader exits at once")
    func connectsStandardInputToNullDevice() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        _ = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(waitUntil { recorder.count == 1 }, "cat must see end-of-file on /dev/null")
        #expect(recorder.values == [0])
    }
}

// MARK: - Working directory

@Suite("QEMUProcessLauncher working directory")
struct QEMUProcessLauncherWorkingDirectoryTests {

    @Test("the child runs in the requested working directory")
    func appliesWorkingDirectory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let workingDirectory = base.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        _ = try FoundationProcessLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/pwd"),
            arguments: [],
            workingDirectory: workingDirectory,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(waitUntil { recorder.count == 1 })
        // `pwd` reports the physical path, with /var spelled /private/var.
        let printed = text(at: log).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let physical = realpath(workingDirectory.path, nil) else {
            Issue.record("the working directory has no physical path")
            return
        }
        defer { free(physical) }
        let expected = String(cString: physical)
        #expect(printed == expected, "pwd printed \(printed), expected \(expected)")
    }
}

// MARK: - Signals

@Suite("QEMUProcessLauncher signals")
struct QEMUProcessLauncherSignalTests {

    @Test("kill reports 128 + 9")
    func killReportsSignalStatus() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        let child = try FoundationProcessLauncher().launch(
            executable: shell,
            arguments: ["-c", "sleep 30"],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(child.isRunning)
        child.kill()

        #expect(waitUntil { recorder.count == 1 }, "a killed child must report its exit")
        #expect(recorder.values == [137], "a SIGKILL exit is 128 + 9")
        #expect(!child.isRunning)
    }

    @Test("terminate reports the SIGTERM exit of a default shell")
    func terminateReportsSignalStatus() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let log = base.appendingPathComponent("child.log")
        let recorder = ExitRecorder()

        let child = try FoundationProcessLauncher().launch(
            executable: shell,
            arguments: ["-c", "sleep 30"],
            workingDirectory: base,
            logFile: log,
            onExit: { status in recorder.append(status) }
        )

        #expect(child.isRunning)
        child.terminate()

        #expect(waitUntil { recorder.count == 1 })
        #expect(recorder.values == [143], "a SIGTERM exit is 128 + 15")
    }
}

