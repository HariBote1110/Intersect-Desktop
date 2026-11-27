// Fixtures shared by the IntersectRuntime tests: temporary stores, a fake
// INTERSECT_QEMU_PREFIX, and a fake QEMU controller.

import Foundation
import IntersectCore
import IntersectQEMU
@testable import IntersectRuntime

extension VMLaunchPreparation {
    /// The QEMU plan of a QEMU preparation; a test that reaches it with a Secant plan is wrong.
    var qemu: QEMULaunchPlan {
        guard case .qemu(let plan) = plan else { preconditionFailure("not a QEMU plan") }
        return plan
    }
}

/// A fresh temporary directory, removed by the test when it is done.
func makeTemporaryBase() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("IntersectRuntimeTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// Writes a fake `INTERSECT_QEMU_PREFIX` tree. The firmware template holds real
/// bytes because the preparer copies it.
func makeToolPrefix(in base: URL) throws -> URL {
    let fileManager = FileManager.default
    let prefix = base.appendingPathComponent("qemu-prefix", isDirectory: true)
    let binaryDirectory = prefix.appendingPathComponent("bin", isDirectory: true)
    let shareDirectory = prefix.appendingPathComponent("share/qemu", isDirectory: true)
    try fileManager.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: shareDirectory, withIntermediateDirectories: true)

    for executable in ["qemu-system-aarch64", "swtpm"] {
        try Data().write(to: binaryDirectory.appendingPathComponent(executable))
    }
    try Data("code".utf8).write(to: shareDirectory.appendingPathComponent("edk2-aarch64-code.fd"))
    try Data(repeating: 0xab, count: 64)
        .write(to: shareDirectory.appendingPathComponent("edk2-arm-vars.fd"))
    return prefix
}

/// A store root with one Windows ARM VM in it.
@discardableResult
func makeVM(
    in root: URL,
    name: String = "win11",
    guest: GuestOS = .windowsARM,
    backend: VMBackend? = nil,
    sharedFolders: [SharedFolderDefinition] = []
) throws -> VMBundle {
    let store = VMStore(rootDirectory: root)
    let definition = VMDefinition(
        name: name,
        guest: guest,
        backend: backend,
        cpuCount: 2,
        memoryMiB: 2048,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)],
        sharedFolders: sharedFolders
    )
    return try store.create(definition)
}

/// An environment that finds the fake prefix tree and ignores everything else.
func makeFakeEnvironment(
    prefix: URL,
    userID: UInt32,
    existing: Set<String>? = nil
) -> VMLaunchEnvironment {
    VMLaunchEnvironment(
        environment: ["INTERSECT_QEMU_PREFIX": prefix.path],
        fileExists: { path in
            guard let existing else { return FileManager.default.fileExists(atPath: path) }
            return existing.contains(path)
        },
        userID: userID
    )
}

/// Removes the socket directory of a plan, plus its parent when it is empty.
func removeSocketDirectory(of plan: QEMULaunchPlan?) {
    guard let plan else { return }
    let directory = plan.qmpSocket.deletingLastPathComponent()
    try? FileManager.default.removeItem(at: directory)
    try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
}

/// Collects state notifications from any thread.
final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [VMSessionState] = []

    var states: [VMSessionState] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ state: VMSessionState) {
        lock.lock()
        stored.append(state)
        lock.unlock()
    }
}

/// A QEMU controller stand-in: it moves through the states the real one would,
/// without starting anything.
final class FakeController: QEMUControllable, @unchecked Sendable {
    private let lock = NSLock()
    private var currentState: QEMURunState = .stopped
    private var handler: (@Sendable (QEMURunState) -> Void)?

    /// Thrown by `start()` after the state has been left at `.stopped`.
    var startError: Error?
    /// Called inside `start()`, after the state becomes `.running`.
    var duringStart: (() -> Void)?

    private(set) var startCallCount = 0

    var state: QEMURunState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var onStateChange: (@Sendable (QEMURunState) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return handler
        }
        set {
            lock.lock()
            handler = newValue
            lock.unlock()
        }
    }

    func start() throws {
        lock.lock()
        startCallCount += 1
        lock.unlock()

        if let startError {
            setState(.stopped)
            throw startError
        }
        setState(.running)
        duringStart?()
    }

    func requestPowerOff() throws {}

    func stop() {
        setState(.stopped)
    }

    /// Simulates QEMU ending on its own.
    func exit(_ status: Int32) {
        setState(.exited(status))
    }

    private func setState(_ newState: QEMURunState) {
        lock.lock()
        let changed = currentState != newState
        currentState = newState
        let current = handler
        lock.unlock()
        guard changed, let current else { return }
        current(newState)
    }
}
