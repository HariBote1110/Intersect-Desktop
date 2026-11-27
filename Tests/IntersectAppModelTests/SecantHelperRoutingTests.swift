// A second Secant VM goes to a helper process; the first stays in-process (I4).

import Foundation
import Testing
import IntersectCore
import IntersectRuntime
@testable import IntersectAppModel

/// A helper session whose state the test advances by hand.
private final class FakeHelperVM: SecantHelperSession, @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var current: VMSessionState = .stopped
    private var handler: (@Sendable (VMSessionState) -> Void)?
    private var starts = 0
    private var displays = 0

    init(name: String) {
        self.name = name
    }

    var state: VMSessionState {
        lock.withLock { current }
    }

    var startCount: Int {
        lock.withLock { starts }
    }

    var displayCount: Int {
        lock.withLock { displays }
    }

    func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        lock.withLock {
            handler = onStateChange
            starts += 1
        }
        advance(to: .starting)
    }

    func requestPowerOff() throws {
        advance(to: .stopping)
    }

    func stop() {
        advance(to: .stopped)
    }

    func showDisplay() {
        lock.withLock { displays += 1 }
    }

    func advance(to state: VMSessionState) {
        let notify: (@Sendable (VMSessionState) -> Void)? = lock.withLock {
            current = state
            return handler
        }
        notify?(state)
    }
}

/// The in-process sessions and the helper sessions a test made, in order.
private final class FactoryRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var inProcess: [FakeSession] = []
    private var helpers: [FakeHelperVM] = []
    private var helperRoots: [URL] = []
    private var helperMedia: [[URL]] = []

    func recordInProcess(_ session: FakeSession) {
        lock.withLock { inProcess.append(session) }
    }

    func recordHelper(_ session: FakeHelperVM, root: URL, installMedia: [URL]) {
        lock.withLock {
            helpers.append(session)
            helperRoots.append(root)
            helperMedia.append(installMedia)
        }
    }

    var helperInstallMedia: [[URL]] {
        lock.withLock { helperMedia }
    }

    var inProcessSessions: [FakeSession] {
        lock.withLock { inProcess }
    }

    var helperSessions: [FakeHelperVM] {
        lock.withLock { helpers }
    }

    var roots: [URL] {
        lock.withLock { helperRoots }
    }
}

private func makeTemporaryRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("SecantHelperRoutingTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeSecantDefinition(name: String) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 4096,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 8)]
    )
}

private func makeInProcessFactory(_ record: FactoryRecord) -> VMSessionFactory {
    VMSessionFactory { request, _ in
        let session = FakeSession(name: request.name)
        record.recordInProcess(session)
        return (session, [])
    }
}

private func makeHelperFactory(_ record: FactoryRecord) -> SecantHelperSessionFactory {
    SecantHelperSessionFactory { request, root in
        let session = FakeHelperVM(name: request.name)
        record.recordHelper(session, root: root, installMedia: request.installMedia)
        return session
    }
}

/// Polls for up to five seconds while letting detached work and main-actor hops run.
@MainActor
private func waitForCondition(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<2500 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

@Suite("Secant VM routing to the helper process")
@MainActor
struct SecantHelperRoutingTests {

    @Test("the first Secant VM runs in-process")
    func firstRunsInProcess() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()

        model.start("first", allowBlankDisk: true)

        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        #expect(record.helperSessions.isEmpty)
    }

    @Test("a second Secant VM starts in a helper process while the first runs in-process")
    func secondRunsInHelper() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        #expect(await waitForCondition { record.inProcessSessions.first?.startCount == 1 })
        record.inProcessSessions.first?.advance(to: .running)
        #expect(await waitForCondition { model.items.first { $0.name == "first" }?.state == .running })

        model.start("second", allowBlankDisk: true)

        #expect(model.presentedError == nil)
        #expect(record.inProcessSessions.count == 1)
        #expect(record.helperSessions.map(\.name) == ["second"])
        #expect(record.roots.first?.standardizedFileURL == root.standardizedFileURL)
        #expect(await waitForCondition { record.helperSessions.first?.startCount == 1 })
    }

    @Test("install media given to a second Secant VM reaches its helper")
    func installMediaReachesHelper() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()
        let iso = root.appendingPathComponent("Windows.iso")

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        model.start("second", installMedia: [iso])

        #expect(record.helperInstallMedia == [[iso]])
    }

    @Test("a Secant VM runs in-process again once the in-process VM has stopped")
    func runsInProcessAfterStop() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        #expect(await waitForCondition { record.inProcessSessions.first?.startCount == 1 })
        record.inProcessSessions.first?.advance(to: .stopped)
        #expect(await waitForCondition { model.items.first { $0.name == "first" }?.canStart == true })

        model.start("second", allowBlankDisk: true)

        #expect(record.inProcessSessions.count == 2)
        #expect(record.helperSessions.isEmpty)
    }

    @Test("showDisplay opens the helper's display through the helper session")
    func showDisplayRoutesToHelper() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()
        var presented: [String] = []
        model.displayPresenter = { presented.append($0) }

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        model.start("second", allowBlankDisk: true)
        #expect(await waitForCondition { record.helperSessions.first?.startCount == 1 })

        model.showDisplay("second")
        model.showDisplay("first")

        #expect(record.helperSessions.first?.displayCount == 1)
        #expect(presented == ["first"])
    }

    @Test("the helper's state updates its row in the list")
    func helperStateUpdatesRow() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(
            store: store,
            sessions: makeInProcessFactory(record),
            helperSessions: makeHelperFactory(record)
        )
        model.refresh()

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        model.start("second", allowBlankDisk: true)
        #expect(await waitForCondition { record.helperSessions.first?.startCount == 1 })

        record.helperSessions.first?.advance(to: .running)

        #expect(await waitForCondition { model.items.first { $0.name == "second" }?.state == .running })
        #expect(model.items.first { $0.name == "first" }?.state == .starting)
    }

    @Test("without a helper factory a second Secant VM is reported, not started")
    func withoutHelperFactoryReportsError() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantDefinition(name: "first"))
        _ = try store.create(makeSecantDefinition(name: "second"))
        let record = FactoryRecord()
        let model = LibraryModel(store: store, sessions: makeInProcessFactory(record))
        model.refresh()

        model.start("first", allowBlankDisk: true)
        #expect(await waitForCondition { record.inProcessSessions.count == 1 })
        #expect(await waitForCondition { record.inProcessSessions.first?.startCount == 1 })
        record.inProcessSessions.first?.advance(to: .running)
        #expect(await waitForCondition { model.items.first { $0.name == "first" }?.state == .running })

        model.start("second", allowBlankDisk: true)

        #expect(model.presentedError == "The Secant helper process is not available.")
        #expect(record.inProcessSessions.count == 1)
    }
}
