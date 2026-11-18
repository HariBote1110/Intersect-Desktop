import Foundation
import Testing
import IntersectCore
import IntersectQEMU
@testable import IntersectRuntime

// MARK: - prepare

@Suite("VMLauncher.prepare")
struct VMLauncherPrepareTests {

    @Test("a Windows VM on qemu is prepared end to end")
    func success() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        let bundle = try makeVM(in: root)
        let userID = UInt32.random(in: 10_000...60_000)

        let store = VMStore(rootDirectory: root)
        let environment = makeFakeEnvironment(prefix: prefix, userID: userID)
        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11", graphics: .virtioGPU, clipboard: true),
            store: store,
            environment: environment
        )
        defer { removeSocketDirectory(of: preparation.plan) }

        #expect(preparation.bundle.definition.name == "win11")
        #expect(preparation.plan.qemuExecutable == prefix.appendingPathComponent("bin/qemu-system-aarch64"))
        #expect(preparation.plan.swtpmExecutable == prefix.appendingPathComponent("bin/swtpm"))
        #expect(preparation.plan.qemuArguments.contains("virtio-gpu-pci"))
        #expect(preparation.plan.qemuArguments.contains("qemu-vdagent,id=vdagent,clipboard=on"))
        #expect(preparation.plan.qemuArguments.contains("-S") == false)

        let socketDirectory = preparation.plan.qmpSocket.deletingLastPathComponent()
        #expect(socketDirectory.deletingLastPathComponent().path == "/tmp/intersect-\(userID)")
        let uuidText = try String(
            contentsOf: bundle.url.appendingPathComponent("qemu/uuid"),
            encoding: .utf8
        )
        #expect(socketDirectory.lastPathComponent == String(uuidText.prefix(8)))

        // The bundle's QEMU files were prepared.
        #expect(FileManager.default.fileExists(
            atPath: bundle.url.appendingPathComponent("qemu/efi-vars.fd").path
        ))
        #expect(preparation.warnings.isEmpty)
    }

    @Test("planner warnings are collected, not printed")
    func warnings() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(
            in: root,
            sharedFolders: [SharedFolderDefinition(tag: "share", hostPath: base.path)]
        )

        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11"),
            store: VMStore(rootDirectory: root),
            environment: makeFakeEnvironment(prefix: prefix, userID: UInt32.random(in: 10_000...60_000))
        )
        defer { removeSocketDirectory(of: preparation.plan) }

        #expect(preparation.warnings == [
            "shared folders are not supported by the QEMU backend yet; "
                + "use SMB via macOS File Sharing (\\\\10.0.2.2)"
        ])
    }

    @Test("the vz backend is unavailable")
    func vzBackend() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root, name: "tux", guest: .linuxARM, backend: .vz)

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "tux"),
                store: VMStore(rootDirectory: root),
                environment: makeFakeEnvironment(
                    prefix: prefix,
                    userID: UInt32.random(in: 10_000...60_000)
                )
            )
        }
        #expect(error == .unavailable("starting Linux guests is not implemented yet"))
    }

    @Test("the intersect backend is unavailable")
    func intersectBackend() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root, backend: .intersect)

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: makeFakeEnvironment(
                    prefix: prefix,
                    userID: UInt32.random(in: 10_000...60_000)
                )
            )
        }
        #expect(error == .unavailable("the Intersect VMM backend is not available yet"))
    }

    @Test("missing QEMU is unavailable and names the first missing path")
    func missingQEMU() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        try makeVM(in: root)

        let environment = VMLaunchEnvironment(
            environment: [:],
            fileExists: { _ in false },
            userID: UInt32.random(in: 10_000...60_000)
        )
        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: environment
            )
        }
        #expect(error == .unavailable(
            "QEMU is not installed (missing /opt/homebrew/bin/qemu-system-aarch64); "
                + "install it with: brew install qemu swtpm"
        ))
    }

    @Test("a missing VM keeps the store's error")
    func missingVM() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = try makeToolPrefix(in: base)

        let error = #expect(throws: VMStoreError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "nope"),
                store: VMStore(rootDirectory: root),
                environment: makeFakeEnvironment(
                    prefix: prefix,
                    userID: UInt32.random(in: 10_000...60_000)
                )
            )
        }
        #expect(error == .notFound("nope"))
    }

    @Test("a file where the socket directory belongs is failed")
    func socketDirectoryIsAFile() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)

        let userID = UInt32.random(in: 10_000...60_000)
        let parent = URL(fileURLWithPath: "/tmp/intersect-\(userID)")
        try Data().write(to: parent)
        defer { try? FileManager.default.removeItem(at: parent) }

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: makeFakeEnvironment(prefix: prefix, userID: userID)
            )
        }
        #expect(error == .failed("cannot use the socket directory \(parent.path)"))
    }
}

// MARK: - Messages

@Suite("VMLaunchMessages.describe")
struct VMLaunchMessagesTests {

    private func bundle() -> VMBundle {
        VMBundle(
            url: URL(fileURLWithPath: "/tmp/box.intersectvm", isDirectory: true),
            definition: VMDefinition(
                name: "box",
                guest: .windowsARM,
                cpuCount: 2,
                memoryMiB: 2048,
                disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
            )
        )
    }

    @Test("QEMU backend errors are worded as the CLI words them")
    func backendErrors() {
        #expect(VMLaunchMessages.describe(QEMUBackendError.notPrepared("qemu/efi-vars.fd"), name: "box")
            == "the bundle is missing qemu/efi-vars.fd")
        #expect(VMLaunchMessages.describe(QEMUBackendError.corruptUUID, name: "box")
            == "the bundle's qemu/uuid is corrupt")
        #expect(VMLaunchMessages.describe(QEMUBackendError.invalidBundleItem("qemu/tpm"), name: "box")
            == "the bundle item qemu/tpm has the wrong type")
        #expect(VMLaunchMessages.describe(QEMUBackendError.socketPathTooLong("/tmp/qmp.sock"), name: "box")
            == "cannot use the socket path /tmp/qmp.sock")
        #expect(VMLaunchMessages.describe(QEMUBackendError.unsupportedPathCharacter("/tmp/a,b"), name: "box")
            == "cannot use the socket path /tmp/a,b")
        #expect(VMLaunchMessages.describe(
            QEMUBackendError.unsupportedGuest("linux-arm"),
            name: "box"
        ) == "the QEMU backend cannot run a linux-arm guest")
    }

    @Test("controller errors use the VM's name and the bundle's log paths")
    func controllerErrors() {
        let bundle = bundle()
        let log = bundle.url.appendingPathComponent("qemu/qemu.log").path
        #expect(VMLaunchMessages.describe(QEMUControllerError.alreadyRunning(bundle.url.path), name: "box")
            == "'box' is already running")
        #expect(VMLaunchMessages.describe(
            QEMUControllerError.socketTimeout("/tmp/qmp.sock"),
            name: "box",
            bundle: bundle
        ) == "QEMU did not open /tmp/qmp.sock in time; see \(log)")
        #expect(VMLaunchMessages.describe(
            QEMUControllerError.childExited(name: "qemu", status: 7),
            name: "box",
            bundle: bundle
        ) == "qemu exited with status 7 during start-up; see "
            + bundle.url.appendingPathComponent("qemu/qemu.log").path)
        #expect(VMLaunchMessages.describe(QEMUControllerError.invalidState("start"), name: "box")
            == errorDescriptionOfInvalidState)
    }

    private var errorDescriptionOfInvalidState: String {
        // The same phrase `localizedDescription` gives the enum's case; written out so
        // the test does not depend on the enum's own rendering.
        "cannot start the VM in its current state"
    }

    @Test("anything else falls back to its own description")
    func otherErrors() {
        let error = NSError(
            domain: "VMLaunchMessagesTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "something broke"]
        )
        #expect(VMLaunchMessages.describe(error, name: "box") == "something broke")
    }
}

// MARK: - Default root

@Suite("defaultStoreRootURL")
struct DefaultStoreRootURLTests {

    @Test("INTERSECT_ROOT wins over HOME")
    func intersectRoot() {
        let url = defaultStoreRootURL(environment: [
            "INTERSECT_ROOT": "/tmp/vms",
            "HOME": "/Users/example"
        ])
        #expect(url.path == "/tmp/vms")
    }

    @Test("an empty INTERSECT_ROOT is ignored")
    func emptyIntersectRoot() {
        let url = defaultStoreRootURL(environment: [
            "INTERSECT_ROOT": "",
            "HOME": "/Users/example"
        ])
        #expect(url.path == "/Users/example/Library/Application Support/Intersect/VMs")
    }

    @Test("HOME is used when INTERSECT_ROOT is absent")
    func home() {
        let url = defaultStoreRootURL(environment: ["HOME": "/Users/example"])
        #expect(url.path == "/Users/example/Library/Application Support/Intersect/VMs")
    }

    @Test("without HOME the real home directory is used")
    func realHome() {
        let url = defaultStoreRootURL(environment: [:])
        #expect(url.path == NSHomeDirectory() + "/Library/Application Support/Intersect/VMs")
    }
}

// MARK: - Session states

@Suite("QEMUVMSession states")
struct QEMUVMSessionStateTests {

    /// A session over a fake controller, plus the paths the test must remove.
    private struct Fixture {
        let session: QEMUVMSession
        let base: URL
        let plan: QEMULaunchPlan

        func cleanUp() {
            removeSocketDirectory(of: plan)
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func makeSession(controller: FakeController) throws -> Fixture {
        let base = try makeTemporaryBase()
        let root = base.appendingPathComponent("root", isDirectory: true)
        let prefix = try makeToolPrefix(in: base)
        try makeVM(in: root)
        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11"),
            store: VMStore(rootDirectory: root),
            environment: makeFakeEnvironment(
                prefix: prefix,
                userID: UInt32.random(in: 10_000...60_000)
            )
        )
        let session = QEMUVMSession(preparation: preparation, controller: controller)
        return Fixture(session: session, base: base, plan: preparation.plan)
    }

    @Test("a session starts stopped")
    func startsStopped() throws {
        let fixture = try makeSession(controller: FakeController())
        defer { fixture.cleanUp() }
        let session = fixture.session
        #expect(session.state == .stopped)
        #expect(session.name == "win11")
    }

    @Test("start moves stopped to starting to running")
    func startMovesToRunning() throws {
        let controller = FakeController()
        let fixture = try makeSession(controller: controller)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let recorder = StateRecorder()

        try session.start { recorder.record($0) }

        #expect(session.state == .running)
        #expect(recorder.states == [.starting, .running])
        #expect(controller.startCallCount == 1)
    }

    @Test("a second start does nothing")
    func secondStartIsIgnored() throws {
        let controller = FakeController()
        let fixture = try makeSession(controller: controller)
        defer { fixture.cleanUp() }
        let session = fixture.session
        try session.start { _ in }

        try session.start { _ in }
        #expect(controller.startCallCount == 1)
        #expect(session.state == .running)
    }

    @Test("requestPowerOff moves to stopping, and QEMU exiting reports exited")
    func powerOffThenExit() throws {
        let controller = FakeController()
        let fixture = try makeSession(controller: controller)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let recorder = StateRecorder()
        try session.start { recorder.record($0) }

        try session.requestPowerOff()
        #expect(session.state == .stopping)

        controller.exit(0)
        #expect(session.state == .exited(0))
        #expect(recorder.states == [.starting, .running, .stopping, .exited(0)])
    }

    @Test("stop moves to stopped even after QEMU's own exit")
    func stopMovesToStopped() throws {
        let controller = FakeController()
        let fixture = try makeSession(controller: controller)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let recorder = StateRecorder()
        try session.start { recorder.record($0) }

        controller.exit(3)
        #expect(session.state == .exited(3))

        session.stop()
        #expect(session.state == .stopped)
        #expect(recorder.states == [.starting, .running, .exited(3), .stopped])
    }

    @Test("a failed start becomes failed with the CLI's wording, and throws again")
    func failedStart() throws {
        let controller = FakeController()
        controller.startError = QEMUControllerError.alreadyRunning("/tmp/box.intersectvm")
        let fixture = try makeSession(controller: controller)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let recorder = StateRecorder()

        let error = #expect(throws: QEMUControllerError.self) {
            try session.start { recorder.record($0) }
        }
        #expect(error == .alreadyRunning("/tmp/box.intersectvm"))
        #expect(session.state == .failed("'win11' is already running"))
        #expect(recorder.states == [.starting, .failed("'win11' is already running")])
    }

    @Test("QEMU's states map to the session's")
    func mapping() {
        #expect(QEMUVMSession.sessionState(for: .stopped) == .stopped)
        #expect(QEMUVMSession.sessionState(for: .paused) == .paused)
        #expect(QEMUVMSession.sessionState(for: .running) == .running)
        #expect(QEMUVMSession.sessionState(for: .exited(0)) == .exited(0))
    }
}
