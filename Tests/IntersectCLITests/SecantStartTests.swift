// `intersect start` for a Secant VM: the runner's plan, the Ctrl-C text and the exit status.

import Foundation
import Testing
import IntersectCLI
import IntersectCore
import IntersectQEMU
import IntersectRuntime
import IntersectSecant

/// The runner handed to `StartCommand` for a Secant VM.
private final class SecantFakeRunner: VMRunner {
    var finalState: QEMURunState = .exited(0)
    /// Runs inside `waitUntilFinished()`, where a real caller would be blocked.
    var duringWait: (() -> Void)?
    private(set) var stopCount = 0
    private(set) var requestPowerOffCount = 0

    func start() throws {}

    func requestPowerOff() throws {
        requestPowerOffCount += 1
        throw VMLaunchError.unavailable("Secant has no power button yet; shut Windows down from inside, or stop the VM")
    }

    func stop() {
        stopCount += 1
    }

    func waitUntilFinished() -> QEMURunState {
        duringWait?()
        return finalState
    }
}

private final class SecantRecorder {
    let runner = SecantFakeRunner()
    var plan: VMLaunchPlan?
    var signalHandler: (() -> Void)?
}

private func secantFactory(_ recorder: SecantRecorder) -> VMRunnerFactory {
    VMRunnerFactory(
        makeRunner: { _, plan in
            recorder.plan = plan
            return recorder.runner
        },
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        installSignalHandler: { handler in recorder.signalHandler = handler },
        userID: UInt32.random(in: 10_000...60_000)
    )
}

/// A store root with one intersect VM, and a firmware image for it.
private struct SecantSetup {
    let base: URL
    let root: URL
    let firmware: URL
    let bundle: VMBundle

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecantStartTests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("root", isDirectory: true)
        let fw = base.appendingPathComponent("fw", isDirectory: true)
        try FileManager.default.createDirectory(at: fw, withIntermediateDirectories: true)
        firmware = fw.appendingPathComponent("SECANT_EFI.fd")
        try Data("firmware".utf8).write(to: firmware)
        bundle = try VMStore(rootDirectory: root).create(VMDefinition(
            name: "win11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        ))
    }

    var environment: [String: String] {
        ["INTERSECT_SECANT_FIRMWARE": firmware.path]
    }

    var arguments: [String] {
        ["--root", root.path, "start", "win11"]
    }
}

@Suite("intersect start for Secant")
struct SecantStartTests {

    @Test("a Secant VM is started with a Secant plan and announces itself")
    func startsWithSecantPlan() throws {
        let setup = try SecantSetup()
        defer { try? FileManager.default.removeItem(at: setup.base) }
        let recorder = SecantRecorder()

        var output: [String] = []
        var errors: [String] = []
        let code = CommandRunner.run(
            arguments: setup.arguments,
            environment: setup.environment,
            standardOutput: { output.append($0) },
            standardError: { errors.append($0) },
            factory: secantFactory(recorder)
        )

        #expect(code == 0)
        #expect(output.joined() == "started win11\n")
        #expect(errors.joined().contains("warning: Secant has no TPM"))
        guard case .secant = recorder.plan else {
            Issue.record("expected a Secant plan")
            return
        }
    }

    @Test("the first Ctrl-C says Secant has no power button, and the second stops the VM")
    func ctrlCText() throws {
        let setup = try SecantSetup()
        defer { try? FileManager.default.removeItem(at: setup.base) }
        let recorder = SecantRecorder()
        recorder.runner.duringWait = {
            recorder.signalHandler?()
            recorder.signalHandler?()
        }

        var errors: [String] = []
        let code = CommandRunner.run(
            arguments: setup.arguments,
            environment: setup.environment,
            standardOutput: { _ in },
            standardError: { errors.append($0) },
            factory: secantFactory(recorder)
        )

        #expect(code == 0)
        #expect(errors.contains(
            "Secant has no power button yet; press Ctrl-C again to stop the VM (Windows is not shut down cleanly)\n"
        ))
        #expect(!errors.joined().contains("requesting shutdown"))
        #expect(recorder.runner.requestPowerOffCount == 1)
        #expect(recorder.runner.stopCount == 1)
    }

    @Test("a non-zero exit names the Secant log")
    func nonZeroExit() throws {
        let setup = try SecantSetup()
        defer { try? FileManager.default.removeItem(at: setup.base) }
        let recorder = SecantRecorder()
        recorder.runner.finalState = .exited(3)

        var errors: [String] = []
        let code = CommandRunner.run(
            arguments: setup.arguments,
            environment: setup.environment,
            standardOutput: { _ in },
            standardError: { errors.append($0) },
            factory: secantFactory(recorder)
        )

        let log = setup.bundle.url.appendingPathComponent("secant/secant.log").path
        #expect(code == 1)
        #expect(errors.joined().contains("error: Secant exited with status 3; see \(log)\n"))
    }
}
