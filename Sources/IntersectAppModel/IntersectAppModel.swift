// IntersectAppModel: observable state for the app, free of SwiftUI and AppKit.
// The public surface below is fixed by progress/gui-app.md. Bodies are placeholders until U2 implements them.
import Foundation
import Observation
import IntersectCore
import IntersectRuntime

/// One row of the VM list.
public struct VMItem: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int
    public var state: VMSessionState
    public var canStart: Bool

    public init(name: String, guest: GuestOS, backend: VMBackend, cpuCount: Int, memoryMiB: Int,
                diskSizeGiB: Int, state: VMSessionState, canStart: Bool) {
        self.name = name
        self.guest = guest
        self.backend = backend
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.diskSizeGiB = diskSizeGiB
        self.state = state
        self.canStart = canStart
    }
}

/// How sessions are made (faked in tests).
public struct VMSessionFactory: Sendable {
    public var make: @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String])

    public init(make: @escaping @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String])) {
        self.make = make
    }

    public static func live(environment: VMLaunchEnvironment) -> VMSessionFactory {
        fatalError("IntersectAppModel: not implemented yet (U2)")
    }
}

extension VMBackend {
    /// The name shown on screen.
    public var displayName: String {
        switch self {
        case .qemu: return "QEMU"
        case .vz: return "Apple Virtualization"
        case .intersect: return "Secant Engine"
        }
    }
}

@MainActor @Observable
public final class LibraryModel {
    public init(store: VMStore, sessions: VMSessionFactory) {
        fatalError("IntersectAppModel: not implemented yet (U2)")
    }

    public private(set) var items: [VMItem] = []
    public private(set) var brokenBundles: [URL] = []
    public var selection: VMItem.ID?
    public var presentedError: String?
    public private(set) var lastWarnings: [String] = []

    public func refresh() { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func create(_ draft: VMDraft) throws -> VMItem.ID { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func delete(_ id: VMItem.ID, permanently: Bool) { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func start(_ id: VMItem.ID, installMedia: [URL] = []) { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func requestPowerOff(_ id: VMItem.ID) { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func forceStop(_ id: VMItem.ID) { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public var hasRunningVMs: Bool { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func requestPowerOffAll() { fatalError("IntersectAppModel: not implemented yet (U2)") }
}

/// Ranges decided by the host. Tests build the values directly.
public struct VMDraftLimits: Equatable, Sendable {
    public var cpu: ClosedRange<Int>
    public var memoryMiB: ClosedRange<Int>
    public var diskGiB: ClosedRange<Int>

    public init(cpu: ClosedRange<Int>, memoryMiB: ClosedRange<Int>, diskGiB: ClosedRange<Int>) {
        self.cpu = cpu
        self.memoryMiB = memoryMiB
        self.diskGiB = diskGiB
    }

    public static func host() -> VMDraftLimits { fatalError("IntersectAppModel: not implemented yet (U2)") }
}

/// The input of the create sheet.
public struct VMDraft: Equatable, Sendable {
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int
    public var limits: VMDraftLimits

    public init(name: String, guest: GuestOS, backend: VMBackend, cpuCount: Int, memoryMiB: Int,
                diskSizeGiB: Int, limits: VMDraftLimits) {
        self.name = name
        self.guest = guest
        self.backend = backend
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.diskSizeGiB = diskSizeGiB
        self.limits = limits
    }

    public static func defaults(for guest: GuestOS, limits: VMDraftLimits, existingNames: Set<String>) -> VMDraft {
        fatalError("IntersectAppModel: not implemented yet (U2)")
    }
    public func issues(existingNames: Set<String>) -> [VMDraftIssue] { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func makeDefinition() throws -> VMDefinition { fatalError("IntersectAppModel: not implemented yet (U2)") }
}

public enum VMDraftIssue: Equatable, Sendable {
    case emptyName, invalidName(String), duplicateName
    case cpuOutOfRange(ClosedRange<Int>), memoryOutOfRange(ClosedRange<Int>), diskOutOfRange(ClosedRange<Int>)
    case backendNotAllowed(VMBackend, GuestOS)
}

/// Snapshots (only while the VM is stopped).
@MainActor @Observable
public final class SnapshotListModel {
    public init(bundle: VMBundle) { fatalError("IntersectAppModel: not implemented yet (U2)") }

    public private(set) var snapshots: [VMSnapshot] = []
    public private(set) var isBusy: Bool = false
    public func refresh() async { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func create(name: String) async throws { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func restore(id: String) async throws { fatalError("IntersectAppModel: not implemented yet (U2)") }
    public func delete(id: String) async throws { fatalError("IntersectAppModel: not implemented yet (U2)") }
}
