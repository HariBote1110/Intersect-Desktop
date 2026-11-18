// IntersectRuntime: start preparation shared by the CLI and the app.
// The public surface below is fixed by progress/gui-app.md. Bodies are placeholders until U1 implements them.
import Foundation
import IntersectCore
import IntersectQEMU

/// The result of preparing a start, shared by `intersect start` and the app.
public struct VMLaunchPreparation: Sendable {
    public let bundle: VMBundle
    public let plan: QEMULaunchPlan
    public let warnings: [String]

    public init(bundle: VMBundle, plan: QEMULaunchPlan, warnings: [String]) {
        self.bundle = bundle
        self.plan = plan
        self.warnings = warnings
    }
}

public struct VMLaunchRequest: Sendable, Equatable {
    public var name: String
    public var installMedia: [URL]
    public var graphics: QEMUGraphics
    public var clipboard: Bool

    public init(name: String, installMedia: [URL] = [], graphics: QEMUGraphics = .ramfb, clipboard: Bool = false) {
        self.name = name
        self.installMedia = installMedia
        self.graphics = graphics
        self.clipboard = clipboard
    }
}

/// The boundary with the outside world (faked in tests).
public struct VMLaunchEnvironment: Sendable {
    public var environment: [String: String]
    public var fileExists: @Sendable (String) -> Bool
    public var userID: UInt32

    public init(environment: [String: String], fileExists: @escaping @Sendable (String) -> Bool, userID: UInt32) {
        self.environment = environment
        self.fileExists = fileExists
        self.userID = userID
    }

    public static var live: VMLaunchEnvironment {
        fatalError("IntersectRuntime: not implemented yet (U1)")
    }
}

/// Where VMs live when `--root` is not given.
public func defaultStoreRootURL(environment: [String: String]) -> URL {
    fatalError("IntersectRuntime: not implemented yet (U1)")
}

/// Failure descriptions, worded exactly as `intersect start` words them.
public enum VMLaunchMessages {
    public static func describe(_ error: Error, name: String) -> String {
        fatalError("IntersectRuntime: not implemented yet (U1)")
    }
}

public enum VMLaunchError: Error, Equatable, Sendable {
    /// Not possible in this build, or QEMU is missing (CLI exit code 69).
    case unavailable(String)
    /// The socket directory is unusable, etc. (CLI exit code 1).
    case failed(String)
}

public enum VMLauncher {
    /// Steps 1-6 of StartCommand plus warning collection. Writes nothing to stdout or stderr.
    public static func prepare(_ request: VMLaunchRequest, store: VMStore, environment: VMLaunchEnvironment) throws -> VMLaunchPreparation {
        fatalError("IntersectRuntime: not implemented yet (U1)")
    }
}

public enum VMSessionState: Equatable, Sendable {
    case starting, running, paused, stopping
    case stopped
    case exited(Int32)
    case failed(String)
}

/// One running VM. Thread-safe; state notifications may arrive on any thread.
public protocol VMSession: AnyObject, Sendable {
    var name: String { get }
    var state: VMSessionState { get }
    func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws
    func requestPowerOff() throws
    func stop()
}

/// The real session, wrapping QEMUProcessController. Internal state is guarded by a lock.
public final class QEMUVMSession: VMSession, @unchecked Sendable {
    public init(preparation: VMLaunchPreparation) {
        fatalError("IntersectRuntime: not implemented yet (U1)")
    }

    public var name: String { fatalError("IntersectRuntime: not implemented yet (U1)") }
    public var state: VMSessionState { fatalError("IntersectRuntime: not implemented yet (U1)") }
    public func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        fatalError("IntersectRuntime: not implemented yet (U1)")
    }
    public func requestPowerOff() throws { fatalError("IntersectRuntime: not implemented yet (U1)") }
    public func stop() { fatalError("IntersectRuntime: not implemented yet (U1)") }
}
