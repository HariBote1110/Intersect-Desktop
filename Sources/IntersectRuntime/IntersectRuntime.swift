// IntersectRuntime: start preparation shared by the CLI and the app.
// The public surface is fixed by progress/gui-app.md.
import Foundation
import IntersectCore
import IntersectQEMU
import IntersectSecant
import SecantMachine

/// The command lines or configuration a start will use, by backend.
public enum VMLaunchPlan: Sendable, Equatable {
    case qemu(QEMULaunchPlan)
    case secant(SecantLaunchPlan)
}

/// The result of preparing a start, shared by `intersect start` and the app.
public struct VMLaunchPreparation: Sendable {
    public let bundle: VMBundle
    public let plan: VMLaunchPlan
    public let warnings: [String]

    public init(bundle: VMBundle, plan: VMLaunchPlan, warnings: [String]) {
        self.bundle = bundle
        self.plan = plan
        self.warnings = warnings
    }
}

public struct VMLaunchRequest: Sendable, Equatable {
    public var name: String
    public var installMedia: [URL]
    /// The answer media (Secant only): a second read only USB CD-ROM. Nil for none.
    public var answerMedia: URL?
    public var graphics: QEMUGraphics
    public var clipboard: Bool

    public init(
        name: String,
        installMedia: [URL] = [],
        answerMedia: URL? = nil,
        graphics: QEMUGraphics = .ramfb,
        clipboard: Bool = false
    ) {
        self.name = name
        self.installMedia = installMedia
        self.answerMedia = answerMedia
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

    /// The process's own environment, file system and user.
    public static var live: VMLaunchEnvironment {
        VMLaunchEnvironment(
            environment: ProcessInfo.processInfo.environment,
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            userID: getuid()
        )
    }
}

/// Where VMs live when `--root` is not given.
public func defaultStoreRootURL(environment: [String: String]) -> URL {
    if let value = environment["INTERSECT_ROOT"], !value.isEmpty {
        return URL(fileURLWithPath: value, isDirectory: true)
    }
    let home: String
    if let value = environment["HOME"], !value.isEmpty {
        home = value
    } else {
        home = NSHomeDirectory()
    }
    return URL(fileURLWithPath: home, isDirectory: true)
        .appendingPathComponent("Library/Application Support/Intersect/VMs", isDirectory: true)
}

/// Failure descriptions, worded exactly as `intersect start` words them.
public enum VMLaunchMessages {

    /// The description for an error whose text needs only the VM's name. Errors that
    /// name the bundle's log files are rendered by `describe(_:name:bundle:)`.
    public static func describe(_ error: Error, name: String) -> String {
        describe(error, name: name, logPath: nil, childLogPath: { _ in nil })
    }

    /// The description with the bundle's log files filled in, as `intersect start`
    /// words it when it has the bundle at hand.
    public static func describe(_ error: Error, name: String, bundle: VMBundle) -> String {
        let logPath = bundle.url.appendingPathComponent("qemu/qemu.log").path
        return describe(error, name: name, logPath: logPath, childLogPath: { child in
            bundle.url.appendingPathComponent("qemu/\(child).log").path
        })
    }

    private static func describe(
        _ error: Error,
        name: String,
        logPath: String?,
        childLogPath: (String) -> String?
    ) -> String {
        if let error = error as? QEMUBackendError {
            switch error {
            case .notPrepared(let path):
                return "the bundle is missing \(path)"
            case .corruptUUID:
                return "the bundle's qemu/uuid is corrupt"
            case .invalidBundleItem(let path):
                return "the bundle item \(path) has the wrong type"
            case .socketPathTooLong(let path), .unsupportedPathCharacter(let path):
                return "cannot use the socket path \(path)"
            case .unsupportedGuest(let guest):
                return "the QEMU backend cannot run a \(guest) guest"
            }
        }

        if let error = error as? QEMUControllerError {
            switch error {
            case .invalidState(let operation):
                return "cannot \(operation) the VM in its current state"
            case .socketPathOccupied(let path):
                return "something other than a socket is at \(path)"
            case .launchFailed(let path):
                return "QEMU could not be started from \(path)"
            case .alreadyRunning:
                return "'\(name)' is already running"
            case .socketTimeout(let path):
                guard let logPath else { return "QEMU did not open \(path) in time" }
                return "QEMU did not open \(path) in time; see \(logPath)"
            case .childExited(let child, let status):
                let text = "\(child) exited with status \(status) during start-up"
                guard let childLogPath = childLogPath(child) else { return text }
                return text + "; see \(childLogPath)"
            }
        }

        if let error = error as? VMLaunchError {
            switch error {
            case .unavailable(let message), .failed(let message):
                return message
            }
        }

        return error.localizedDescription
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
    public static func prepare(
        _ request: VMLaunchRequest,
        store: VMStore,
        environment: VMLaunchEnvironment
    ) throws -> VMLaunchPreparation {
        // 1. The VM. A missing or broken bundle throws and the caller reports it.
        let bundle = try store.load(named: request.name)
        let definition = bundle.definition

        // 2. Which backend. The schema document decides this by `backend`, not `guest`.
        switch definition.backend {
        case .qemu:
            break
        case .vz:
            throw VMLaunchError.unavailable("starting Linux guests is not implemented yet")
        case .intersect:
            return try prepareSecant(bundle: bundle, request: request, environment: environment)
        }

        // 3. The host tools and the firmware.
        let tools = try toolPaths(environment: environment)

        // 4. The files QEMU needs inside the bundle.
        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)

        // 5. A private socket directory named after the VM's UUID.
        let socketDirectory = try makeSocketDirectory(bundle: bundle, userID: environment.userID)

        // 6. The command lines, with the options from the request.
        let launchOptions = QEMULaunchOptions(
            socketDirectory: socketDirectory,
            installMedia: request.installMedia,
            graphics: request.graphics,
            clipboard: request.clipboard,
            startPaused: false
        )
        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: launchOptions
        )
        return VMLaunchPreparation(bundle: bundle, plan: .qemu(plan), warnings: plan.warnings)
    }

    /// The `intersect` backend: firmware, the bundle's `secant/` files and the Secant plan.
    static func prepareSecant(
        bundle: VMBundle,
        request: VMLaunchRequest,
        environment: VMLaunchEnvironment
    ) throws -> VMLaunchPreparation {
        let tools = try secantToolPaths(environment: environment)
        do {
            try SecantBundlePreparer.prepare(bundle: bundle, tools: tools)
            let options = SecantLaunchOptions(
                installMedia: request.installMedia,
                answerMedia: request.answerMedia,
                graphics: secantGraphics(for: request.graphics),
                clipboard: request.clipboard
            )
            let plan = try SecantLaunchPlanner.makePlan(bundle: bundle, options: options)
            return VMLaunchPreparation(bundle: bundle, plan: .secant(plan), warnings: plan.warnings)
        } catch let error as SecantBackendError {
            throw secantLaunchError(error)
        }
    }

    /// The display device the request asks for, in Secant's terms.
    static func secantGraphics(for graphics: QEMUGraphics) -> SecantGraphics {
        switch graphics {
        case .ramfb:
            return .ramfb
        case .virtioGPU:
            return .virtioGPU
        }
    }

    /// Wording and category for a planner error: a wrong backend or guest is unavailable,
    /// anything about the bundle or the configuration is a failure.
    static func secantLaunchError(_ error: SecantBackendError) -> VMLaunchError {
        switch error {
        case .wrongBackend, .unsupportedGuest:
            return .unavailable(error.description)
        case .notPrepared, .invalidBundleItem, .noDisk, .tooManyDisks,
             .tooManyInstallMedia, .tooManySharedFolders, .invalidConfiguration,
             .virtioGPU3DNeedsVirtioGPU, .gpuDepsNotFound:
            return .failed(error.description)
        }
    }

    // MARK: - Tools

    /// `INTERSECT_SECANT_FIRMWARE`, then the app's resources, then the folder of the running
    /// executable: the first file that exists wins.
    ///
    /// - Throws: `VMLaunchError.unavailable` when none of them exists.
    static func secantToolPaths(
        environment: VMLaunchEnvironment,
        resourceDirectory: URL? = Bundle.main.resourceURL,
        executableDirectory: URL? = Bundle.main.executableURL?.deletingLastPathComponent()
    ) throws -> SecantToolPaths {
        var candidates: [URL] = []
        if let value = environment.environment["INTERSECT_SECANT_FIRMWARE"], !value.isEmpty {
            candidates.append(URL(fileURLWithPath: value))
        }
        if let resourceDirectory {
            candidates.append(resourceDirectory.appendingPathComponent("SECANT_EFI.fd"))
        }
        if let executableDirectory {
            candidates.append(executableDirectory.appendingPathComponent("SECANT_EFI.fd"))
        }
        guard let found = candidates.first(where: { environment.fileExists($0.path) }) else {
            throw VMLaunchError.unavailable(
                "the Secant firmware is missing; set INTERSECT_SECANT_FIRMWARE to SECANT_EFI.fd"
            )
        }
        return SecantToolPaths(firmware: found)
    }

    /// `INTERSECT_QEMU_PREFIX` when set, otherwise the Homebrew locations.
    ///
    /// - Throws: `VMLaunchError.unavailable` naming the first missing path.
    static func toolPaths(environment: VMLaunchEnvironment) throws -> QEMUToolPaths {
        let tools: QEMUToolPaths
        if let prefix = environment.environment["INTERSECT_QEMU_PREFIX"], !prefix.isEmpty {
            let root = URL(fileURLWithPath: prefix, isDirectory: true)
            tools = QEMUToolPaths(
                qemuSystem: root.appendingPathComponent("bin/qemu-system-aarch64"),
                swtpm: root.appendingPathComponent("bin/swtpm"),
                firmwareCode: root.appendingPathComponent("share/qemu/edk2-aarch64-code.fd"),
                firmwareVarsTemplate: root.appendingPathComponent("share/qemu/edk2-arm-vars.fd")
            )
        } else {
            tools = .homebrew
        }

        let required = [
            tools.qemuSystem,
            tools.swtpm,
            tools.firmwareCode,
            tools.firmwareVarsTemplate
        ]
        if let missing = required.first(where: { !environment.fileExists($0.path) }) {
            throw VMLaunchError.unavailable(
                "QEMU is not installed (missing \(missing.path)); "
                    + "install it with: brew install qemu swtpm"
            )
        }
        return tools
    }

    // MARK: - Socket directory

    /// `/tmp/intersect-<uid>/<first 8 characters of the bundle's UUID>`, both private.
    ///
    /// - Throws: `VMLaunchError.failed` when the path is occupied by something else,
    ///   or by another user's directory.
    static func makeSocketDirectory(bundle: VMBundle, userID: UInt32) throws -> URL {
        let fileManager = FileManager.default
        let uuidURL = bundle.url.appendingPathComponent("qemu/uuid")
        let stored = (try? String(contentsOf: uuidURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let shortUUID = String(stored.prefix(8))

        let parent = URL(fileURLWithPath: "/tmp/intersect-\(userID)", isDirectory: true)
        let directory = parent.appendingPathComponent(shortUUID, isDirectory: true)

        for path in [parent, directory] {
            try makePrivateDirectory(at: path, fileManager: fileManager)
        }
        return directory
    }

    /// Creates `url` when absent, otherwise checks that it is a directory owned by this
    /// process, and forces its permissions to 0700 either way.
    private static func makePrivateDirectory(at url: URL, fileManager: FileManager) throws {
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]

        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: permissions
            )
            return
        }

        // "Owned by me" means owned by the user running this process; the injected
        // `userID` only names the directory, so tests can use a scratch path.
        guard (attributes[.type] as? FileAttributeType) == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw VMLaunchError.failed("cannot use the socket directory \(url.path)")
        }
        try fileManager.setAttributes(permissions, ofItemAtPath: url.path)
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

/// What `QEMUVMSession` needs from a controller, so tests can supply a fake.
protocol QEMUControllable: AnyObject, Sendable {
    var state: QEMURunState { get }
    var onStateChange: (@Sendable (QEMURunState) -> Void)? { get set }
    func start() throws
    func requestPowerOff() throws
    func stop()
}

/// The real controller, adapted to `QEMUControllable`: `stop(timeout:)` is called
/// with the controller's own default.
final class QEMUControllerAdapter: QEMUControllable, @unchecked Sendable {
    private let controller: QEMUProcessController

    init(_ controller: QEMUProcessController) {
        self.controller = controller
    }

    var state: QEMURunState { controller.state }

    var onStateChange: (@Sendable (QEMURunState) -> Void)? {
        get { controller.onStateChange }
        set { controller.onStateChange = newValue }
    }

    func start() throws { try controller.start() }
    func requestPowerOff() throws { try controller.requestPowerOff() }
    func stop() { controller.stop() }
}

/// The real session, wrapping QEMUProcessController. Internal state is guarded by a lock.
public final class QEMUVMSession: VMSession, @unchecked Sendable {

    private let bundle: VMBundle
    private let controller: any QEMUControllable

    /// Guards `currentState`, `stateChangeHandler` and `hasStarted`.
    private let lock = NSLock()
    /// Keeps the notifications in the order of the state writes.
    private let notificationLock = NSRecursiveLock()

    private var currentState: VMSessionState = .stopped
    private var stateChangeHandler: (@Sendable (VMSessionState) -> Void)?
    private var hasStarted = false

    /// - Precondition: `preparation` was made for the QEMU backend.
    public convenience init(preparation: VMLaunchPreparation) {
        guard case .qemu(let plan) = preparation.plan else {
            preconditionFailure("QEMUVMSession needs a QEMU launch plan")
        }
        self.init(
            preparation: preparation,
            controller: QEMUControllerAdapter(
                QEMUProcessController(bundle: preparation.bundle, plan: plan)
            )
        )
    }

    init(preparation: VMLaunchPreparation, controller: any QEMUControllable) {
        self.bundle = preparation.bundle
        self.controller = controller
    }

    public var name: String { bundle.definition.name }

    public var state: VMSessionState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    /// QEMU's state as the session's state. `stop()` is reported by the session itself,
    /// because a controller that has already exited stays `.exited` until `stop()`.
    static func sessionState(for state: QEMURunState) -> VMSessionState {
        switch state {
        case .stopped: return .stopped
        case .paused: return .paused
        case .running: return .running
        case .exited(let status): return .exited(status)
        }
    }

    public func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws {
        lock.lock()
        guard !hasStarted else {
            lock.unlock()
            return
        }
        hasStarted = true
        stateChangeHandler = onStateChange
        lock.unlock()

        setState(.starting)

        controller.onStateChange = { [weak self] state in
            self?.controllerStateChanged(state)
        }

        do {
            try controller.start()
        } catch {
            let message = VMLaunchMessages.describe(error, name: bundle.definition.name, bundle: bundle)
            setState(.failed(message))
            throw error
        }
    }

    public func requestPowerOff() throws {
        try controller.requestPowerOff()
        setState(.stopping)
    }

    public func stop() {
        controller.stop()
        setState(.stopped)
    }

    // MARK: - State

    private func controllerStateChanged(_ state: QEMURunState) {
        setState(Self.sessionState(for: state))
    }

    /// Replaces the state and notifies, in that order, under one lock, so the
    /// notifications arrive in the order of the state writes.
    private func setState(_ newState: VMSessionState) {
        notificationLock.lock()
        defer { notificationLock.unlock() }

        lock.lock()
        let changed = currentState != newState
        currentState = newState
        let handler = stateChangeHandler
        lock.unlock()

        guard changed, let handler else { return }
        handler(newState)
    }
}
