import Foundation
import Testing
import IntersectCLI
import IntersectCore
import IntersectQEMU

// MARK: - Helpers

/// One `CommandRunner.run` result; the chunks stay as they were emitted.
private struct RunResult {
    var exitCode: Int32
    var standardOutputChunks: [String]
    var standardErrorChunks: [String]

    var standardOutput: String { standardOutputChunks.joined() }
    var standardError: String { standardErrorChunks.joined() }
}

/// A fresh temporary directory, removed by the test when it is done.
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("StartCommandTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// The runner handed to `StartCommand`; every call is counted so the tests can
/// see which path the command took.
private final class FakeRunner: VMRunner {
    var startError: Error?
    var finalState: QEMURunState = .exited(0)
    /// Runs inside `waitUntilFinished()`, where a real caller would be blocked.
    var duringWait: (() -> Void)?

    private(set) var startCallCount = 0
    private(set) var requestPowerOffCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var waitUntilFinishedCallCount = 0

    func start() throws {
        startCallCount += 1
        if let startError { throw startError }
    }

    func requestPowerOff() throws {
        requestPowerOffCallCount += 1
    }

    func stop() {
        stopCallCount += 1
    }

    func waitUntilFinished() -> QEMURunState {
        waitUntilFinishedCallCount += 1
        duringWait?()
        return finalState
    }
}

/// What the fake factory kept: the runner, the plan it was given, and the signal handler.
private final class Recorder {
    let runner = FakeRunner()
    var makeRunnerCount = 0
    var bundle: VMBundle?
    var plan: QEMULaunchPlan?
    var signalHandler: (() -> Void)?
}

/// A factory that never touches QEMU: the runner is the fake, the tool check asks
/// `fileExists`, and the signal handler is kept for the test to call.
///
/// `userID` defaults to a fresh random value so that tests running in parallel never
/// share `/tmp/intersect-<uid>` and clean up only their own directory.
private func makeFactory(
    recorder: Recorder,
    fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
    userID: UInt32 = UInt32.random(in: 10_000...60_000)
) -> VMRunnerFactory {
    VMRunnerFactory(
        makeRunner: { bundle, plan in
            recorder.makeRunnerCount += 1
            recorder.bundle = bundle
            if case .qemu(let qemuPlan) = plan {
                recorder.plan = qemuPlan
            }
            return recorder.runner
        },
        fileExists: fileExists,
        installSignalHandler: { handler in
            recorder.signalHandler = handler
        },
        userID: userID
    )
}

private func run(
    _ arguments: [String],
    environment: [String: String],
    factory: VMRunnerFactory
) -> RunResult {
    var output: [String] = []
    var errors: [String] = []
    let code = CommandRunner.run(
        arguments: arguments,
        environment: environment,
        standardOutput: { output.append($0) },
        standardError: { errors.append($0) },
        factory: factory
    )
    return RunResult(exitCode: code, standardOutputChunks: output, standardErrorChunks: errors)
}

/// Runs `intersect --root <root> start <arguments>` with an optional tool prefix.
private func runStart(
    root: URL,
    prefix: URL? = nil,
    arguments: [String],
    factory: VMRunnerFactory
) -> RunResult {
    var environment = ["HOME": root.path, "INTERSECT_ROOT": root.path]
    if let prefix {
        environment["INTERSECT_QEMU_PREFIX"] = prefix.path
    }
    return run(["--root", root.path, "start"] + arguments, environment: environment, factory: factory)
}

@discardableResult
private func makeVM(
    in root: URL,
    name: String = "win11",
    guest: GuestOS = .windowsARM,
    sharedFolders: [SharedFolderDefinition] = []
) throws -> VMBundle {
    let store = VMStore(rootDirectory: root)
    let definition = VMDefinition(
        name: name,
        guest: guest,
        cpuCount: 2,
        memoryMiB: 2048,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)],
        sharedFolders: sharedFolders
    )
    return try store.create(definition)
}

/// Writes a fake `INTERSECT_QEMU_PREFIX` tree; the firmware template holds real bytes
/// because the preparer copies it.
private func makeToolPrefix(in base: URL) throws -> URL {
    let fileManager = FileManager.default
    let prefix = base.appendingPathComponent("qemu-prefix", isDirectory: true)
    let binaryDirectory = prefix.appendingPathComponent("bin", isDirectory: true)
    let shareDirectory = prefix.appendingPathComponent("share/qemu", isDirectory: true)
    try fileManager.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: shareDirectory, withIntermediateDirectories: true)

    for executable in ["qemu-system-aarch64", "swtpm"] {
        let url = binaryDirectory.appendingPathComponent(executable)
        try Data().write(to: url)
    }
    try Data("code".utf8).write(to: shareDirectory.appendingPathComponent("edk2-aarch64-code.fd"))
    try Data(repeating: 0xab, count: 64)
        .write(to: shareDirectory.appendingPathComponent("edk2-arm-vars.fd"))
    return prefix
}

/// Removes the socket directory a test run created, plus its parent when it is empty.
private func removeSocketDirectory(of plan: QEMULaunchPlan?) {
    guard let plan else { return }
    let directory = plan.qmpSocket.deletingLastPathComponent()
    try? FileManager.default.removeItem(at: directory)
    try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
}

// MARK: - Usage

@Suite("StartCommand usage")
struct StartCommandUsageTests {

    private func usageRun(_ arguments: [String], base: URL) -> RunResult {
        let recorder = Recorder()
        return run(
            ["--root", base.path, "start"] + arguments,
            environment: ["HOME": base.path],
            factory: makeFactory(recorder: recorder)
        )
    }

    @Test("bad start arguments are usage errors")
    func badArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalid: [[String]] = [
            [],
            ["one", "two"],
            ["win11", "--unknown"],
            ["win11", "--install-media"],
            ["win11", "--graphics"],
            ["win11", "--graphics", "vga"],
            ["--install-media"]
        ]

        for arguments in invalid {
            let result = usageRun(arguments, base: base)
            #expect(result.exitCode == 64, "arguments: \(arguments)")
            #expect(result.standardError.hasPrefix("error: "), "arguments: \(arguments)")
        }
    }

    @Test("the usage text mentions start")
    func usageMentionsStart() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let result = run(
            ["help"],
            environment: ["HOME": base.path],
            factory: makeFactory(recorder: Recorder())
        )

        #expect(result.exitCode == 0)
        #expect(result.standardOutput.contains("start <name>"))
    }

    @Test("a name after -- is an operand even when it starts with a dash")
    func nameAfterDoubleDash() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root, name: "-odd")

        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["--", "-odd"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(result.standardOutput == "started -odd\n")
    }
}

// MARK: - A socket directory in the way

@Suite("StartCommand socket directory conflicts")
struct StartCommandSocketConflictTests {

    @Test("a file where the socket directory belongs exits 1")
    func socketDirectoryIsAFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let userID = UInt32.random(in: 10_000...60_000)
        let parent = URL(fileURLWithPath: "/tmp/intersect-\(userID)")
        try Data().write(to: parent)
        defer { try? FileManager.default.removeItem(at: parent) }

        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder, userID: userID)
        )

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: cannot use the socket directory \(parent.path)\n")
        #expect(result.standardOutput.isEmpty)
        #expect(recorder.makeRunnerCount == 0)
    }
}

@Suite("StartCommand VM checks")
struct StartCommandVMCheckTests {

    @Test("a missing VM reports the store error and exits 1")
    func missingVM() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = try makeToolPrefix(in: base)

        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["nope"],
            factory: makeFactory(recorder: recorder)
        )

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: no VM named 'nope'\n")
        #expect(result.standardOutput.isEmpty)
        #expect(recorder.makeRunnerCount == 0)
    }

    @Test("a Linux VM exits 69 without starting anything")
    func linuxVMIsNotImplemented() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root, name: "tux", guest: .linuxARM)

        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["tux"],
            factory: makeFactory(recorder: recorder)
        )

        #expect(result.exitCode == 69)
        #expect(result.standardError == "error: starting Linux guests is not implemented yet\n")
        #expect(result.standardOutput.isEmpty)
        #expect(recorder.makeRunnerCount == 0)
    }
}

// MARK: - Step 3: the tools

@Suite("StartCommand tool checks")
struct StartCommandToolCheckTests {

    @Test("missing Homebrew tools exit 69 and name the first missing path")
    func missingHomebrewTools() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        try makeVM(in: root)

        let recorder = Recorder()
        let result = runStart(
            root: root,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder, fileExists: { _ in false })
        )

        #expect(result.exitCode == 69)
        #expect(result.standardError ==
            "error: QEMU is not installed (missing /opt/homebrew/bin/qemu-system-aarch64); "
            + "install it with: brew install qemu swtpm\n")
        #expect(result.standardOutput.isEmpty)
        #expect(recorder.makeRunnerCount == 0)
    }

    @Test("a missing tool under INTERSECT_QEMU_PREFIX exits 69 and names its path")
    func missingPrefixedTool() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let missing = prefix.appendingPathComponent("bin/swtpm").path
        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder, fileExists: { $0 != missing })
        )

        #expect(result.exitCode == 69)
        #expect(result.standardError ==
            "error: QEMU is not installed (missing \(missing)); "
            + "install it with: brew install qemu swtpm\n")
        #expect(recorder.makeRunnerCount == 0)
    }

    @Test("the prefix's own share directory is searched for the firmware")
    func missingPrefixedFirmware() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let missing = prefix.appendingPathComponent("share/qemu/edk2-arm-vars.fd").path
        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder, fileExists: { $0 != missing })
        )

        #expect(result.exitCode == 69)
        #expect(result.standardError.contains("missing \(missing)"))
        #expect(recorder.makeRunnerCount == 0)
    }
}

// MARK: - Steps 4 to 7: preparation, sockets, plan, start

@Suite("StartCommand preparation")
struct StartCommandPreparationTests {

    @Test("the bundle is prepared before the runner starts")
    func bundleIsPrepared() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        let bundle = try makeVM(in: root)

        let recorder = Recorder()
        let media = base.appendingPathComponent("setup.iso")
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11", "--install-media", media.path, "--graphics", "virtio-gpu", "--clipboard"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(result.standardOutput == "started win11\n")
        #expect(recorder.runner.startCallCount == 1)

        // Step 4: the files QEMU needs exist inside the bundle.
        let qemuDirectory = bundle.url.appendingPathComponent("qemu", isDirectory: true)
        let fileManager = FileManager.default
        let uuidText = try String(
            contentsOf: qemuDirectory.appendingPathComponent("uuid"),
            encoding: .utf8
        )
        let trimmed = uuidText.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(UUID(uuidString: trimmed) != nil)
        #expect(uuidText == trimmed.lowercased() + "\n")

        let variables = qemuDirectory.appendingPathComponent("efi-vars.fd")
        let template = prefix.appendingPathComponent("share/qemu/edk2-arm-vars.fd")
        #expect(try Data(contentsOf: variables) == (try Data(contentsOf: template)))
        #expect(fileManager.fileExists(atPath: qemuDirectory.appendingPathComponent("tpm").path))

        // Step 6: the options from the command line reach the plan.
        let plan = try #require(recorder.plan)
        #expect(plan.qemuArguments.contains("virtio-gpu-pci"))
        #expect(plan.qemuArguments.contains { $0.hasSuffix("file=\(media.path)") })
        #expect(plan.qemuArguments.contains("qemu-vdagent,id=vdagent,clipboard=on"))
        #expect(plan.qemuExecutable.path == prefix.appendingPathComponent("bin/qemu-system-aarch64").path)
        #expect(plan.swtpmExecutable.path == prefix.appendingPathComponent("bin/swtpm").path)
    }

    @Test("the socket directory is /tmp/intersect-<uid>/<first 8 characters of the UUID>")
    func socketDirectoryPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        let bundle = try makeVM(in: root)

        let userID = UInt32.random(in: 10_000...60_000)
        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder, userID: userID)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)

        let plan = try #require(recorder.plan)
        let directory = plan.qmpSocket.deletingLastPathComponent()
        let parent = directory.deletingLastPathComponent()

        #expect(parent.path == "/tmp/intersect-\(userID)")
        #expect(directory.path.hasPrefix("/tmp/intersect-\(userID)/"))

        let uuidText = try String(
            contentsOf: bundle.url.appendingPathComponent("qemu/uuid"),
            encoding: .utf8
        )
        let trimmed = uuidText.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(directory.lastPathComponent == String(trimmed.prefix(8)))

        // Both the parent and the child are private to the user.
        for url in [parent, directory] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
            #expect(permissions == 0o700, "\(url.path)")
            #expect((attributes[.type] as? FileAttributeType) == .typeDirectory, "\(url.path)")
        }
    }
}

// MARK: - Steps 6 and 7: output

@Suite("StartCommand output")
struct StartCommandOutputTests {

    @Test("each planner warning is printed once on standard error")
    func warningsArePrinted() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(
            in: root,
            sharedFolders: [SharedFolderDefinition(tag: "share", hostPath: base.path)]
        )

        let recorder = Recorder()
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(result.standardError ==
            "warning: shared folders are not supported by the QEMU backend yet; "
            + "use SMB via macOS File Sharing (\\\\10.0.2.2)\n")
        #expect(result.standardOutput == "started win11\n")
    }

    @Test("started <name> is printed once the runner has started")
    func startedIsPrinted() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root, name: "box")

        let recorder = Recorder()
        recorder.runner.duringWait = {
            // The runner was started before the wait, so this is the right moment to see it.
            #expect(recorder.runner.startCallCount == 1)
        }
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["box"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(result.standardOutput == "started box\n")
    }
}

// MARK: - Step 8: signals

@Suite("StartCommand signals")
struct StartCommandSignalTests {

    @Test("the first signal asks the guest to power off; the second forces a stop")
    func twoSignals() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let recorder = Recorder()
        recorder.runner.finalState = .exited(0)
        recorder.runner.duringWait = {
            recorder.signalHandler?()
            #expect(recorder.runner.requestPowerOffCallCount == 1)
            #expect(recorder.runner.stopCallCount == 0)
            recorder.signalHandler?()
            #expect(recorder.runner.stopCallCount == 1)
        }

        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(recorder.runner.requestPowerOffCallCount == 1)
        #expect(recorder.runner.stopCallCount == 1)
        #expect(result.standardError == "requesting shutdown; press Ctrl-C again to force\n")
        #expect(result.standardOutput == "started win11\n")
    }

    @Test("a forced stop exits 0 even when QEMU's own status is not 0")
    func forcedStopExitsZero() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let recorder = Recorder()
        recorder.runner.finalState = .exited(1)
        recorder.runner.duringWait = {
            recorder.signalHandler?()
            recorder.signalHandler?()
        }

        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(recorder.runner.stopCallCount == 1)
        #expect(!result.standardError.contains("QEMU exited with status"))
    }
}

// MARK: - Step 9: exit codes

@Suite("StartCommand exit codes")
struct StartCommandExitCodeTests {

    @Test("QEMU exits 0: the command exits 0")
    func exitedZero() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let recorder = Recorder()
        recorder.runner.finalState = .exited(0)
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 0)
        #expect(result.standardError.isEmpty)
    }

    @Test("QEMU exits non-zero: the command exits 1 and points at qemu.log")
    func exitedNonZero() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        let bundle = try makeVM(in: root)

        let recorder = Recorder()
        recorder.runner.finalState = .exited(3)
        let result = runStart(
            root: root,
            prefix: prefix,
            arguments: ["win11"],
            factory: makeFactory(recorder: recorder)
        )
        defer { removeSocketDirectory(of: recorder.plan) }

        #expect(result.exitCode == 1)
        #expect(result.standardError ==
            "error: QEMU exited with status 3; see \(bundle.url.path)/qemu/qemu.log\n")
    }
}

// MARK: - Step 9: start errors

@Suite("StartCommand start errors")
struct StartCommandStartErrorTests {

    @Test("each start error is explained and exits 1")
    func startErrors() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let prefix = try makeToolPrefix(in: base)

        let cases: [(Error, (VMBundle) -> String)] = [
            (QEMUBackendError.notPrepared("qemu/efi-vars.fd"),
             { _ in "error: the bundle is missing qemu/efi-vars.fd\n" }),
            (QEMUBackendError.corruptUUID,
             { _ in "error: the bundle's qemu/uuid is corrupt\n" }),
            (QEMUBackendError.invalidBundleItem("qemu/tpm"),
             { _ in "error: the bundle item qemu/tpm has the wrong type\n" }),
            (QEMUBackendError.socketPathTooLong("/tmp/qmp.sock"),
             { _ in "error: cannot use the socket path /tmp/qmp.sock\n" }),
            (QEMUBackendError.unsupportedPathCharacter("/tmp/a,b"),
             { _ in "error: cannot use the socket path /tmp/a,b\n" }),
            (QEMUControllerError.alreadyRunning("/somewhere/win11.intersectvm"),
             { _ in "error: 'win11' is already running\n" }),
            (QEMUControllerError.socketTimeout("/tmp/qmp.sock"),
             { bundle in "error: QEMU did not open /tmp/qmp.sock in time; see "
                + "\(bundle.url.path)/qemu/qemu.log\n" }),
            (QEMUControllerError.childExited(name: "qemu", status: 7),
             { bundle in "error: qemu exited with status 7 during start-up; see "
                + "\(bundle.url.path)/qemu/qemu.log\n" }),
            (NSError(domain: "StartCommandTests", code: 1,
                     userInfo: [NSLocalizedDescriptionKey: "something broke"]),
             { _ in "error: something broke\n" })
        ]

        for (index, (error, expected)) in cases.enumerated() {
            let root = base.appendingPathComponent("root-\(index)", isDirectory: true)
            let bundle = try makeVM(in: root)

            let recorder = Recorder()
            recorder.runner.startError = error
            let result = runStart(
                root: root,
                prefix: prefix,
                arguments: ["win11"],
                factory: makeFactory(recorder: recorder)
            )
            defer { removeSocketDirectory(of: recorder.plan) }

            #expect(result.exitCode == 1, "case \(index): \(error)")
            #expect(result.standardOutput.isEmpty, "case \(index): \(error)")
            #expect(result.standardError == expected(bundle), "case \(index): \(error)")
            #expect(recorder.runner.waitUntilFinishedCallCount == 0, "case \(index): \(error)")
        }
    }
}
