import Foundation
import Testing
import IntersectCore
import IntersectRuntime
@testable import IntersectAppModel

// MARK: - Helpers

private func makeTemporaryRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("IntersectAppModelTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeDefinition(
    name: String,
    guest: GuestOS = .windowsARM,
    backend: VMBackend? = nil,
    cpuCount: Int = 4,
    memoryMiB: Int = 4096,
    diskGiB: Int = 8
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: guest,
        backend: backend,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: diskGiB)]
    )
}

/// A session whose state the test advances by hand.
final class FakeSession: VMSession, @unchecked Sendable {
    let name: String

    private let lock = NSLock()
    private var currentState: VMSessionState = .stopped
    private var handler: (@Sendable (VMSessionState) -> Void)?
    private var startedOffMainThread = false
    private var startCalls = 0
    private var powerOffCalls = 0
    private var stopCalls = 0

    init(name: String) {
        self.name = name
    }

    var state: VMSessionState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCalls
    }

    var powerOffCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return powerOffCalls
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCalls
    }

    var wasStartedOffMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return startedOffMainThread
    }

    func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        lock.lock()
        handler = onStateChange
        startCalls += 1
        startedOffMainThread = !Thread.isMainThread
        // A state set before the handler was attached is delivered now.
        let next: VMSessionState = currentState == .stopped ? .starting : currentState
        currentState = next
        lock.unlock()
        handler?(next)
    }

    func requestPowerOff() throws {
        lock.lock()
        powerOffCalls += 1
        lock.unlock()
        advance(to: .stopping)
    }

    func stop() {
        lock.lock()
        stopCalls += 1
        lock.unlock()
        advance(to: .stopped)
    }

    /// Moves the session to `state` and notifies the current handler.
    func advance(to state: VMSessionState) {
        lock.lock()
        currentState = state
        let notify = handler
        lock.unlock()
        notify?(state)
    }
}

/// Shared state handed to the fake factory's `@Sendable` closure.
final class SessionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [FakeSession] = []
    private var requestStorage: [VMLaunchRequest] = []
    private var warningStorage: [String] = []

    func record(_ session: FakeSession, request: VMLaunchRequest) {
        lock.lock()
        storage.append(session)
        requestStorage.append(request)
        lock.unlock()
    }

    var warnings: [String] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return warningStorage
        }
        set {
            lock.lock()
            warningStorage = newValue
            lock.unlock()
        }
    }

    var sessions: [FakeSession] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var requests: [VMLaunchRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestStorage
    }

    var latest: FakeSession? {
        sessions.last
    }
}

private func makeFactory(_ recorder: SessionRecorder) -> VMSessionFactory {
    VMSessionFactory { request, _ in
        let session = FakeSession(name: request.name)
        recorder.record(session, request: request)
        return (session, recorder.warnings)
    }
}

private let defaultLimits = VMDraftLimits(
    cpu: 1...8,
    memoryMiB: 1024...16384,
    diskGiB: 16...2048
)

/// Polls `condition` for up to 5 seconds while letting detached work and main-actor hops run.
/// A condition still false at the limit is recorded as a failure at the call site.
@MainActor
private func waitUntil(
    _ condition: @MainActor () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Bool {
    for _ in 0..<2500 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    if condition() { return true }
    Issue.record("the condition was still false after 5 seconds", sourceLocation: sourceLocation)
    return false
}

// MARK: - LibraryModel refresh

@Suite("LibraryModel refresh")
@MainActor
struct LibraryRefreshTests {

    @Test("refresh lists the store's VMs by name and reports broken bundles")
    func refreshListsByName() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "zulu", diskGiB: 8))
        _ = try store.create(makeDefinition(name: "alpha", diskGiB: 8))
        _ = try store.create(makeDefinition(name: "mike", guest: .linuxARM, backend: .vz))

        // A bundle directory without vm.json.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("broken.intersectvm", isDirectory: true),
            withIntermediateDirectories: true
        )

        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        #expect(model.items.map(\.name) == ["alpha", "mike", "zulu"])
        #expect(model.items.map(\.state) == [.stopped, .stopped, .stopped])
        #expect(model.items.map(\.canStart) == [true, false, true])
        #expect(model.items.map(\.diskSizeGiB) == [8, 8, 8])
        #expect(model.brokenBundles.map(\.lastPathComponent) == ["broken.intersectvm"])
        #expect(model.presentedError == nil)
    }

    @Test("refresh keeps the selection when the VM is still there")
    func refreshKeepsSelection() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "keep"))
        _ = try store.create(makeDefinition(name: "other"))

        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()
        model.selection = "keep"
        model.refresh()

        #expect(model.selection == "keep")
    }

    @Test("refresh on an empty store leaves both lists empty")
    func refreshOnMissingRoot() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root.appendingPathComponent("nothing", isDirectory: true))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        #expect(model.items.isEmpty)
        #expect(model.brokenBundles.isEmpty)
    }
}

// MARK: - LibraryModel create and delete

@Suite("LibraryModel create and delete")
@MainActor
struct LibraryCreateDeleteTests {

    @Test("create adds the VM to the items and selects it")
    func createSelectsTheNewVM() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: [])
        let id = try model.create(draft)

        #expect(id == "Windows 11")
        #expect(model.selection == "Windows 11")
        #expect(model.items.map(\.name) == ["Windows 11"])
        #expect(model.items.first?.cpuCount == 4)
        #expect(model.items.first?.memoryMiB == 4096)
        #expect(model.items.first?.diskSizeGiB == 64)
        #expect(model.items.first?.canStart == true)
        #expect(try store.load(named: "Windows 11").definition.guest == .windowsARM)
    }

    @Test("create reports duplicate names from the store")
    func createRejectsDuplicates() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: [])
        _ = try model.create(draft)

        #expect(throws: VMStoreError.alreadyExists("Windows 11")) {
            _ = try model.create(draft)
        }
    }

    @Test("delete removes a stopped VM and refreshes the list")
    func deleteRemovesStoppedVM() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "gone"))
        _ = try store.create(makeDefinition(name: "kept"))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        model.delete("gone", permanently: true)

        #expect(model.items.map(\.name) == ["kept"])
        #expect(model.presentedError == nil)
    }

    @Test("delete leaves a running VM alone and presents an error")
    func deleteRefusesRunningVM() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "busy"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("busy", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        recorder.latest?.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })

        model.delete("busy", permanently: true)

        #expect(model.items.map(\.name) == ["busy"])
        #expect(model.presentedError == "'busy' is already running.")
        #expect(try store.load(named: "busy").definition.name == "busy")
    }

    @Test("delete can remove a broken bundle by its name")
    func deleteRemovesBrokenBundle() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        let broken = root.appendingPathComponent("broken.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)

        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()
        #expect(model.brokenBundles.map(\.lastPathComponent) == ["broken.intersectvm"])

        model.delete("broken", permanently: true)

        #expect(model.brokenBundles.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: broken.path))
    }

    @Test("delete never removes a bundle that resolves outside the store root")
    func deleteRefusesBundleOutsideRoot() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: outside) }

        // A directory reachable from the root through a symlink, but living outside it.
        let stolen = outside.appendingPathComponent("Stolen.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: stolen, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: stolen.appendingPathComponent("payload.txt"))

        // The colon makes the store reject the name, so delete falls through to the
        // broken-bundle path.
        let link = root.appendingPathComponent("Stolen:x.intersectvm", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: stolen)

        let store = VMStore(rootDirectory: root)
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()
        #expect(model.brokenBundles.map(\.lastPathComponent) == ["Stolen:x.intersectvm"])

        model.delete("Stolen:x", permanently: true)

        #expect(model.presentedError != nil)
        #expect(FileManager.default.fileExists(atPath: stolen.appendingPathComponent("payload.txt").path))
        #expect(FileManager.default.fileExists(atPath: link.path))
    }
}

// MARK: - LibraryModel start and stop

@Suite("LibraryModel start and stop")
@MainActor
struct LibraryStartStopTests {

    @Test("a non-QEMU backend cannot start and says so")
    func nonQEMUBackendCannotStart() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "linux", guest: .linuxARM, backend: .vz))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("linux")

        #expect(model.items.first?.canStart == false)
        #expect(model.presentedError == "Apple Virtualization is not available yet.")
        #expect(recorder.sessions.isEmpty)
    }

    @Test("a Secant VM can be started from the model")
    func secantVMCanStart() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win", backend: .intersect))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()
        #expect(model.items.first?.canStart == true)

        model.start("win", allowBlankDisk: true)
        #expect(model.presentedError == nil)
        #expect(await waitUntil { recorder.sessions.count == 1 })
    }

    @Test("showDisplay asks the presenter for that VM")
    func showDisplayCallsPresenter() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win", backend: .intersect))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        var shown: [String] = []
        model.displayPresenter = { shown.append($0) }
        model.showDisplay("win")
        #expect(shown == ["win"])
    }

    @Test("start runs the session off the main thread and reflects its state")
    func startReflectsState() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win"))
        let recorder = SessionRecorder()
        recorder.warnings = ["firmware is missing"]
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("win", allowBlankDisk: true)
        #expect(await waitUntil { model.lastWarnings == ["firmware is missing"] })
        #expect(await waitUntil { model.hasRunningVMs })
        #expect(await waitUntil { recorder.latest != nil })

        let session = try #require(recorder.latest)
        #expect(await waitUntil { session.startCount == 1 })
        #expect(session.wasStartedOffMainThread)
        #expect(await waitUntil { model.items.first?.state == .starting })
        #expect(model.items.first?.canStart == false)

        session.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })
        #expect(model.items.first?.canStart == false)

        session.advance(to: .stopping)
        #expect(await waitUntil { model.items.first?.state == .stopping })
        #expect(model.hasRunningVMs)
    }

    @Test("starting a running VM does nothing and presents an error")
    func startRefusesRunningVM() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "twice"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("twice", allowBlankDisk: true)
        #expect(await waitUntil { recorder.sessions.count == 1 })
        recorder.latest?.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })

        model.start("twice", allowBlankDisk: true)
        #expect(model.presentedError == "'twice' is already running.")
        #expect(await waitUntil { recorder.sessions.count == 1 })
    }

    @Test("a failed start is presented as an error and lets the VM be started again")
    func failedStartReleasesSession() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "broken"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("broken", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        recorder.latest?.advance(to: .failed("qemu: could not start"))

        #expect(await waitUntil { model.presentedError == "qemu: could not start" })
        #expect(model.items.first?.state == .failed("qemu: could not start"))
        #expect(model.items.first?.canStart == true)
        #expect(model.hasRunningVMs == false)
    }

    @Test("an exited VM releases its session and can start again")
    func exitedSessionCanStartAgain() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "again"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("again", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        recorder.latest?.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })

        recorder.latest?.advance(to: .exited(0))
        #expect(await waitUntil { model.items.first?.state == .exited(0) })
        #expect(model.items.first?.canStart == true)
        #expect(model.hasRunningVMs == false)

        model.start("again", allowBlankDisk: true)
        #expect(await waitUntil { recorder.sessions.count == 2 })
        #expect(model.items.first?.state == .starting)
    }

    @Test("start passes the install media in the launch request")
    func startPassesInstallMedia() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "iso"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        let media = URL(fileURLWithPath: "/tmp/installer.iso")
        model.start("iso", installMedia: [media])

        #expect(await waitUntil { !recorder.requests.isEmpty })
        #expect(recorder.requests.first?.name == "iso")
        #expect(recorder.requests.first?.installMedia == [media])
    }

    @Test("requestPowerOff and forceStop reach the session")
    func powerOffAndForceStop() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "ctl"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("ctl", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        let session = try #require(recorder.latest)
        session.advance(to: .running)

        model.requestPowerOff("ctl")
        #expect(session.powerOffCount == 1)
        #expect(await waitUntil { model.items.first?.state == .stopping })

        model.forceStop("ctl")
        #expect(session.stopCount == 1)
        #expect(await waitUntil { model.items.first?.state == .stopped })
        #expect(model.hasRunningVMs == false)
    }

    @Test("requestPowerOffAll asks every session to shut down")
    func powerOffAll() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "one"))
        _ = try store.create(makeDefinition(name: "two"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("one", allowBlankDisk: true)
        model.start("two", allowBlankDisk: true)
        #expect(await waitUntil { recorder.sessions.count == 2 })
        for session in recorder.sessions { session.advance(to: .running) }
        #expect(await waitUntil { model.items.allSatisfy { $0.state == .running } })

        model.requestPowerOffAll()

        #expect(recorder.sessions.map(\.powerOffCount) == [1, 1])
    }

    @Test("a stopped session is released")
    func stoppedSessionIsReleased() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "hold"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("hold", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        recorder.latest?.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })

        model.forceStop("hold")

        #expect(await waitUntil { model.items.first?.state == .stopped })
        #expect(!model.hasRunningVMs)
        #expect(model.items.first?.state == .stopped)
        #expect(model.items.first?.canStart == true)
    }
}

// MARK: - VMBackend display names

@Suite("VMBackend displayName")
struct BackendDisplayNameTests {

    @Test("each backend has its screen name")
    func displayNames() {
        #expect(VMBackend.qemu.displayName == "QEMU")
        #expect(VMBackend.vz.displayName == "Apple Virtualization")
        #expect(VMBackend.intersect.displayName == "Secant Engine")
    }
}

// MARK: - VMDraftLimits

@Suite("VMDraftLimits host")
struct DraftLimitsTests {

    @Test("limits follow the processor count and physical memory")
    func limitsFromCounts() {
        let gib = 1024 * 1024 * 1024

        let eightCore = VMDraftLimits.limits(processorCount: 8, physicalMemoryBytes: 16 * UInt64(gib))
        #expect(eightCore.cpu == 1...8)
        #expect(eightCore.memoryMiB == 1024...12288)
        #expect(eightCore.diskGiB == 16...2048)

        let fourCore = VMDraftLimits.limits(processorCount: 4, physicalMemoryBytes: 6 * UInt64(gib))
        #expect(fourCore.cpu == 1...4)
        #expect(fourCore.memoryMiB == 1024...4096)

        let twoCore = VMDraftLimits.limits(processorCount: 2, physicalMemoryBytes: 1 * UInt64(gib))
        #expect(twoCore.cpu == 1...2)
        #expect(twoCore.memoryMiB == 1024...1024)

        let noCores = VMDraftLimits.limits(processorCount: 0, physicalMemoryBytes: 0)
        #expect(noCores.cpu == 1...1)
        #expect(noCores.memoryMiB == 1024...1024)
    }

    @Test("host limits use the same rules on the real machine")
    func hostLimits() {
        let limits = VMDraftLimits.host()
        let info = ProcessInfo.processInfo

        #expect(limits.cpu.lowerBound == 1)
        #expect(limits.cpu.upperBound >= 1)
        #expect(limits.cpu.upperBound <= max(1, info.processorCount))
        #expect(limits.memoryMiB.lowerBound == 1024)
        #expect(limits.memoryMiB.upperBound >= 1024)
        #expect(limits.diskGiB == 16...2048)
    }
}

// MARK: - VMDraft defaults

@Suite("VMDraft defaults")
struct DraftDefaultsTests {

    @Test("Windows defaults to the Secant Engine with 4 CPUs, 4 GiB and 64 GiB")
    func windowsDefaults() {
        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: [])

        #expect(draft.name == "Windows 11")
        #expect(draft.guest == .windowsARM)
        #expect(draft.backend == .intersect)
        #expect(draft.cpuCount == 4)
        #expect(draft.memoryMiB == 4096)
        #expect(draft.diskSizeGiB == 64)
        #expect(draft.limits == defaultLimits)
    }

    @Test("Linux defaults to VZ with 2 CPUs, 2 GiB and 32 GiB")
    func linuxDefaults() {
        let draft = VMDraft.defaults(for: .linuxARM, limits: defaultLimits, existingNames: [])

        #expect(draft.name == "Linux")
        #expect(draft.guest == .linuxARM)
        #expect(draft.backend == .vz)
        #expect(draft.cpuCount == 2)
        #expect(draft.memoryMiB == 2048)
        #expect(draft.diskSizeGiB == 32)
    }

    @Test("defaults stop at the limits' upper bounds")
    func defaultsRespectLimits() {
        let limits = VMDraftLimits(cpu: 1...2, memoryMiB: 1024...2048, diskGiB: 16...2048)
        let windows = VMDraft.defaults(for: .windowsARM, limits: limits, existingNames: [])
        let linux = VMDraft.defaults(for: .linuxARM, limits: limits, existingNames: [])

        #expect(windows.cpuCount == 2)
        #expect(windows.memoryMiB == 2048)
        #expect(linux.cpuCount == 2)
        #expect(linux.memoryMiB == 2048)
    }

    @Test("a taken name is numbered from 2 upwards")
    func numbering() {
        let second = VMDraft.defaults(
            for: .windowsARM,
            limits: defaultLimits,
            existingNames: ["Windows 11"]
        )
        #expect(second.name == "Windows 11 2")

        let third = VMDraft.defaults(
            for: .windowsARM,
            limits: defaultLimits,
            existingNames: ["Windows 11", "Windows 11 2"]
        )
        #expect(third.name == "Windows 11 3")

        let linuxSecond = VMDraft.defaults(
            for: .linuxARM,
            limits: defaultLimits,
            existingNames: ["Linux"]
        )
        #expect(linuxSecond.name == "Linux 2")
    }

    @Test("with every number up to 99 taken the base name stays and duplicates")
    func exhaustedNumbering() {
        var taken: Set<String> = ["Windows 11"]
        for number in 2...99 { taken.insert("Windows 11 \(number)") }

        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: taken)

        #expect(draft.name == "Windows 11")
        #expect(draft.issues(existingNames: taken).contains(.duplicateName))
    }
}

// MARK: - VMDraft issues

@Suite("VMDraft issues")
struct DraftIssuesTests {

    private func makeDraft(
        name: String = "Test",
        guest: GuestOS = .windowsARM,
        backend: VMBackend = .qemu,
        cpuCount: Int = 2,
        memoryMiB: Int = 2048,
        diskSizeGiB: Int = 32,
        limits: VMDraftLimits = defaultLimits
    ) -> VMDraft {
        VMDraft(
            name: name,
            guest: guest,
            backend: backend,
            cpuCount: cpuCount,
            memoryMiB: memoryMiB,
            diskSizeGiB: diskSizeGiB,
            limits: limits
        )
    }

    @Test("a valid draft has no issues")
    func validDraft() {
        #expect(makeDraft().issues(existingNames: []).isEmpty)
    }

    @Test("an empty or blank name is reported")
    func emptyName() {
        #expect(makeDraft(name: "").issues(existingNames: []) == [.emptyName])
        #expect(makeDraft(name: "   ").issues(existingNames: []) == [.emptyName])
        #expect(makeDraft(name: "\n\t").issues(existingNames: []) == [.emptyName])
    }

    @Test("names the store would reject are reported as invalid")
    func invalidName() {
        for name in ["a/b", "a:b", ".hidden", " padded", "trailing "] {
            #expect(makeDraft(name: name).issues(existingNames: []) == [.invalidName(name)], "\(name)")
        }
    }

    @Test("names longer than the store's byte limit are reported as invalid")
    func tooLongName() {
        // VMStore.maximumNameByteCount is 200; 200 bytes pass, 201 do not.
        let longest = String(repeating: "a", count: 200)
        let longer = String(repeating: "a", count: 201)
        #expect(makeDraft(name: longest).issues(existingNames: []).isEmpty)
        #expect(makeDraft(name: longer).issues(existingNames: []) == [.invalidName(longer)])
    }

    @Test("an existing name is reported as a duplicate")
    func duplicateName() {
        #expect(makeDraft(name: "Taken").issues(existingNames: ["Taken"]) == [.duplicateName])
    }

    @Test("out-of-range values carry the limit ranges")
    func outOfRange() {
        #expect(makeDraft(cpuCount: 0).issues(existingNames: []) == [.cpuOutOfRange(defaultLimits.cpu)])
        #expect(makeDraft(cpuCount: 9).issues(existingNames: []) == [.cpuOutOfRange(defaultLimits.cpu)])
        #expect(makeDraft(memoryMiB: 512).issues(existingNames: []) == [.memoryOutOfRange(defaultLimits.memoryMiB)])
        #expect(makeDraft(memoryMiB: 32768).issues(existingNames: []) == [.memoryOutOfRange(defaultLimits.memoryMiB)])
        #expect(makeDraft(diskSizeGiB: 8).issues(existingNames: []) == [.diskOutOfRange(defaultLimits.diskGiB)])
        #expect(makeDraft(diskSizeGiB: 4096).issues(existingNames: []) == [.diskOutOfRange(defaultLimits.diskGiB)])
    }

    @Test("a backend the guest does not support is reported")
    func backendNotAllowed() {
        #expect(
            makeDraft(guest: .linuxARM, backend: .qemu).issues(existingNames: [])
                == [.backendNotAllowed(.qemu, .linuxARM)]
        )
        #expect(
            makeDraft(guest: .windowsARM, backend: .vz).issues(existingNames: [])
                == [.backendNotAllowed(.vz, .windowsARM)]
        )
        #expect(makeDraft(guest: .linuxARM, backend: .intersect).issues(existingNames: []).isEmpty)
    }

    @Test("several problems are reported together")
    func severalIssues() {
        let issues = makeDraft(name: "", cpuCount: 0, diskSizeGiB: 1).issues(existingNames: [])
        #expect(issues == [
            .emptyName,
            .cpuOutOfRange(defaultLimits.cpu),
            .diskOutOfRange(defaultLimits.diskGiB)
        ])
    }
}

// MARK: - VMDraft makeDefinition

@Suite("VMDraft makeDefinition")
struct DraftDefinitionTests {

    @Test("makeDefinition builds the VM definition from the draft")
    func makeDefinition() throws {
        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: [])
        let definition = try draft.makeDefinition()

        #expect(definition.name == "Windows 11")
        #expect(definition.guest == .windowsARM)
        #expect(definition.backend == .intersect)
        #expect(definition.cpuCount == 4)
        #expect(definition.memoryMiB == 4096)
        #expect(definition.disks == [DiskDefinition(path: "disk.img", sizeGiB: 64)])
        #expect(definition.schemaVersion == 2)
    }

    @Test("makeDefinition passes the definition validation through")
    func makeDefinitionValidates() {
        let draft = VMDraft.defaults(for: .windowsARM, limits: defaultLimits, existingNames: [])
        var empty = draft
        empty.name = "  "
        #expect(throws: VMDefinitionError.emptyName) { _ = try empty.makeDefinition() }

        var wrongBackend = draft
        wrongBackend.backend = .vz
        #expect(throws: VMDefinitionError.unsupportedBackend(guest: .windowsARM, backend: .vz)) {
            _ = try wrongBackend.makeDefinition()
        }

        var smallMemory = draft
        smallMemory.memoryMiB = 512
        #expect(throws: VMDefinitionError.insufficientMemory(512)) { _ = try smallMemory.makeDefinition() }
    }
}

// MARK: - SnapshotListModel

@Suite("SnapshotListModel")
@MainActor
struct SnapshotListModelTests {

    private func makeBundle(in root: URL) throws -> VMBundle {
        let store = VMStore(rootDirectory: root)
        return try store.create(makeDefinition(name: "snaps", diskGiB: 1))
    }

    @Test("refresh lists the snapshots newest first and clears isBusy")
    func refreshListsNewestFirst() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let manager = VMSnapshotManager(bundle: bundle)
        let first = try manager.create(name: "first", date: Date(timeIntervalSince1970: 1_000))
        let second = try manager.create(name: "second", date: Date(timeIntervalSince1970: 2_000))

        let model = SnapshotListModel(bundle: bundle)
        await model.refresh()

        #expect(model.snapshots.map(\.id) == [second.id, first.id])
        #expect(!model.isBusy)
    }

    @Test("create adds a snapshot and keeps the newest first")
    func createSnapshot() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let model = SnapshotListModel(bundle: bundle)

        try await model.create(name: "before install")

        #expect(model.snapshots.map(\.name) == ["before install"])
        #expect(!model.isBusy)
        #expect(try VMSnapshotManager(bundle: bundle).list().map(\.name) == ["before install"])
    }

    @Test("create reports an invalid name and leaves isBusy false")
    func createRejectsInvalidName() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let model = SnapshotListModel(bundle: bundle)

        await #expect(throws: VMSnapshotError.invalidSnapshotName(" ")) {
            try await model.create(name: " ")
        }
        #expect(model.snapshots.isEmpty)
        #expect(!model.isBusy)
    }

    @Test("restore puts the snapped disk bytes back")
    func restoreSnapshot() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let diskURL = bundle.url.appendingPathComponent("disk.img")
        let original = Data([0x41, 0x42, 0x43, 0x44])
        try writeHeader(original, to: diskURL)

        let model = SnapshotListModel(bundle: bundle)
        try await model.create(name: "before")
        let id = try #require(model.snapshots.first?.id)

        try writeHeader(Data([0x5A, 0x5A, 0x5A, 0x5A]), to: diskURL)

        try await model.restore(id: id)

        #expect(try readHeader(from: diskURL) == original)
        #expect(model.snapshots.map(\.id) == [id])
        #expect(!model.isBusy)
    }

    @Test("delete removes the snapshot from the bundle and the list")
    func deleteSnapshot() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let manager = VMSnapshotManager(bundle: bundle)
        let kept = try manager.create(name: "kept", date: Date(timeIntervalSince1970: 1_000))
        let removed = try manager.create(name: "removed", date: Date(timeIntervalSince1970: 2_000))

        let model = SnapshotListModel(bundle: bundle)
        try await model.delete(id: removed.id)

        #expect(model.snapshots.map(\.id) == [kept.id])
        #expect(try manager.list().map(\.id) == [kept.id])
        #expect(!model.isBusy)
    }

    @Test("deleting an unknown id throws and keeps the list")
    func deleteUnknownID() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundle = try makeBundle(in: root)
        let model = SnapshotListModel(bundle: bundle)

        await #expect(throws: VMSnapshotError.snapshotNotFound("missing")) {
            try await model.delete(id: "missing")
        }
        #expect(model.snapshots.isEmpty)
        #expect(!model.isBusy)
    }

    private func writeHeader(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
    }

    private func readHeader(from url: URL, count: Int = 4) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: count) ?? Data()
    }
}

// MARK: - updateConfiguration

@Suite("LibraryModel updateConfiguration")
@MainActor
struct LibraryModelConfigurationTests {

    @Test("virtioGPU3D is saved when given, kept when not, and shown on the item")
    func savesVirtioGPU3D() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win11", cpuCount: 4, memoryMiB: 4096, diskGiB: 16))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()
        #expect(model.items.first?.virtioGPU3D == false)

        let saved = model.updateConfiguration(
            "win11",
            cpuCount: 4,
            memoryMiB: 4096,
            diskGiB: 16,
            display: nil,
            virtioGPU3D: true,
            limits: defaultLimits
        )
        #expect(saved)
        #expect(model.items.first?.virtioGPU3D == true)
        #expect(try store.load(named: "win11").definition.virtioGPU3D == true)

        let kept = model.updateConfiguration(
            "win11",
            cpuCount: 4,
            memoryMiB: 4096,
            diskGiB: 16,
            display: nil,
            limits: defaultLimits
        )
        #expect(kept)
        #expect(try store.load(named: "win11").definition.virtioGPU3D == true)
    }


    @Test("a stopped VM's configuration is saved and the list refreshes")
    func savesWhenStopped() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win11", cpuCount: 4, memoryMiB: 4096, diskGiB: 16))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        let saved = model.updateConfiguration(
            "win11",
            cpuCount: 6,
            memoryMiB: 8192,
            diskGiB: 32,
            display: (width: 2560, height: 1440),
            limits: defaultLimits
        )

        #expect(saved)
        #expect(model.presentedError == nil)
        let item = try #require(model.items.first)
        #expect(item.cpuCount == 6)
        #expect(item.memoryMiB == 8192)
        #expect(item.diskSizeGiB == 32)
        #expect(item.display == DisplayDefinition(width: 2560, height: 1440))
        #expect(try store.load(named: "win11").definition.cpuCount == 6)
    }

    @Test("a running VM refuses the change and says to stop it first")
    func refusesWhileRunning() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "busy", cpuCount: 4))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("busy", allowBlankDisk: true)
        #expect(await waitUntil { recorder.latest != nil })
        recorder.latest?.advance(to: .running)
        #expect(await waitUntil { model.items.first?.state == .running })

        let saved = model.updateConfiguration(
            "busy",
            cpuCount: 2,
            memoryMiB: 4096,
            diskGiB: 8,
            display: nil,
            limits: defaultLimits
        )

        #expect(!saved)
        #expect(model.presentedError == "Stop 'busy' before changing its configuration.")
        #expect(try store.load(named: "busy").definition.cpuCount == 4)
    }

    @Test("values outside the limits are refused and nothing is written")
    func refusesOutOfLimits() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win11", cpuCount: 4))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        let saved = model.updateConfiguration(
            "win11",
            cpuCount: 9,
            memoryMiB: 4096,
            diskGiB: 8,
            display: nil,
            limits: defaultLimits
        )

        #expect(!saved)
        #expect(model.presentedError != nil)
        #expect(try store.load(named: "win11").definition.cpuCount == 4)
    }

    @Test("a disk shrink is refused by the store and presented")
    func refusesShrink() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "win11", diskGiB: 32))
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        let saved = model.updateConfiguration(
            "win11",
            cpuCount: 4,
            memoryMiB: 4096,
            diskGiB: 16,
            display: nil,
            limits: defaultLimits
        )

        #expect(!saved)
        #expect(model.presentedError != nil)
        #expect(try store.load(named: "win11").definition.disks[0].sizeGiB == 32)
    }

    @Test("a VM with several disks is refused for disk resizing")
    func refusesMultipleDisks() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        var definition = makeDefinition(name: "multi", diskGiB: 16)
        definition.disks.append(DiskDefinition(path: "second.img", sizeGiB: 16))
        _ = try store.create(definition)
        let model = LibraryModel(store: store, sessions: makeFactory(SessionRecorder()))
        model.refresh()

        let saved = model.updateConfiguration(
            "multi",
            cpuCount: 4,
            memoryMiB: 4096,
            diskGiB: 32,
            display: nil,
            limits: defaultLimits
        )

        #expect(!saved)
        #expect(model.presentedError != nil)
        #expect(try store.load(named: "multi").definition.disks.map(\.sizeGiB) == [16, 16])
    }
}

// MARK: - LibraryModel blank disk

@Suite("LibraryModel blank disk")
@MainActor
struct LibraryBlankDiskTests {

    @Test("starting a VM with a blank disk and no media asks first and makes no session")
    func blankDiskAsksFirst() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "blank"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("blank")

        #expect(model.blankDiskPrompt == "blank")
        #expect(model.presentedError == nil)
        #expect(recorder.sessions.isEmpty)
        #expect(model.items.first?.state == .stopped)
    }

    @Test("starting a blank VM with install media starts normally")
    func blankDiskWithMediaStarts() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "iso"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("iso", installMedia: [URL(fileURLWithPath: "/tmp/installer.iso")])

        #expect(model.blankDiskPrompt == nil)
        #expect(await waitUntil { recorder.sessions.count == 1 })
    }

    @Test("allowBlankDisk starts a blank VM without asking")
    func allowBlankDiskStarts() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition(name: "blank"))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("blank", allowBlankDisk: true)

        #expect(model.blankDiskPrompt == nil)
        #expect(await waitUntil { recorder.sessions.count == 1 })
    }

    @Test("a disk with a boot signature starts without asking")
    func signedDiskStarts() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition(name: "signed"))
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        let handle = try FileHandle(forWritingTo: diskURL)
        try handle.seek(toOffset: 510)
        try handle.write(contentsOf: Data([0x55, 0xAA]))
        try handle.close()

        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: makeFactory(recorder))
        model.refresh()

        model.start("signed")

        #expect(model.blankDiskPrompt == nil)
        #expect(await waitUntil { recorder.sessions.count == 1 })
    }
}
