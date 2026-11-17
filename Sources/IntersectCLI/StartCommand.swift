// `intersect start <name>`: runs one Windows ARM VM on the QEMU backend in the
// foreground until it ends.

import Foundation
import IntersectCore
import IntersectQEMU

/// A failure with a fixed exit code, reported as `error: <message>`.
public struct StartFailure: Error {
    public let exitCode: Int32
    public let message: String

    public init(exitCode: Int32, message: String) {
        self.exitCode = exitCode
        self.message = message
    }
}

public enum StartCommand {

    /// Exit code for something this build cannot do yet, or a missing dependency.
    public static let unavailableExitCode: Int32 = 69

    /// The command line after `start` and the VM name have been read.
    public struct Options {
        public var name: String
        public var installMedia: [URL]
        public var graphics: QEMUGraphics
        public var clipboard: Bool

        public init(
            name: String,
            installMedia: [URL] = [],
            graphics: QEMUGraphics = .ramfb,
            clipboard: Bool = false
        ) {
            self.name = name
            self.installMedia = installMedia
            self.graphics = graphics
            self.clipboard = clipboard
        }
    }

    /// Runs the VM to completion.
    ///
    /// - Throws: `StartFailure` for the cases with a documented exit code of 69 or 1;
    ///   store and definition errors are left to the caller.
    public static func run(
        options: Options,
        store: VMStore,
        environment: [String: String],
        factory: VMRunnerFactory = .live,
        standardOutput: (String) -> Void,
        standardError: @escaping (String) -> Void
    ) throws {
        // 1. The VM. A missing or broken bundle throws and the caller reports it.
        let bundle = try store.load(named: options.name)
        let definition = bundle.definition

        // 2. Which backend. The schema document decides this by `backend`, not `guest`.
        switch definition.backend {
        case .qemu:
            break
        case .vz:
            throw StartFailure(
                exitCode: unavailableExitCode,
                message: "starting Linux guests is not implemented yet"
            )
        case .intersect:
            throw StartFailure(
                exitCode: unavailableExitCode,
                message: "the Intersect VMM backend is not available yet"
            )
        }

        // 3. The host tools and the firmware.
        let tools = try toolPaths(environment: environment, fileExists: factory.fileExists)

        // 4. The files QEMU needs inside the bundle.
        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)

        // 5. A private socket directory named after the VM's UUID.
        let socketDirectory = try makeSocketDirectory(
            bundle: bundle,
            userID: factory.userID
        )

        // 6. The command lines, with the options from the command line.
        let launchOptions = QEMULaunchOptions(
            socketDirectory: socketDirectory,
            installMedia: options.installMedia,
            graphics: options.graphics,
            clipboard: options.clipboard,
            startPaused: false
        )
        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: launchOptions
        )
        for warning in plan.warnings {
            standardError("warning: \(warning)\n")
        }

        // 7. Start it. A `QEMUControllerError` is explained here because its text
        //    needs the VM's name and the bundle's paths; other errors keep the
        //    descriptions `CommandRunner` already has.
        let runner = factory.makeRunner(bundle, plan)
        do {
            try runner.start()
        } catch let error as QEMUControllerError {
            throw StartFailure(
                exitCode: 1,
                message: describe(error, definition: definition, bundle: bundle)
            )
        }
        standardOutput("started \(definition.name)\n")

        // 8. Wait, turning the first SIGINT/SIGTERM into a graceful shutdown request
        //    and the second into a forced stop.
        let signals = SignalCounter()
        factory.installSignalHandler {
            switch signals.next() {
            case 1:
                try? runner.requestPowerOff()
                standardError("requesting shutdown; press Ctrl-C again to force\n")
            default:
                runner.stop()
            }
        }

        let finalState = runner.waitUntilFinished()

        // 9. The exit code.
        if signals.count >= 2 {
            // Forced with the second Ctrl-C: whatever QEMU reported, this was asked for.
            return
        }
        switch finalState {
        case .exited(0):
            return
        case .stopped:
            return
        case .exited(let status):
            throw StartFailure(
                exitCode: 1,
                message: "QEMU exited with status \(status); see "
                    + bundle.url.appendingPathComponent("qemu/qemu.log").path
            )
        case .paused, .running:
            // Not a final state; treat it as a clean stop rather than a crash.
            return
        }
    }

    // MARK: - Tools

    /// `INTERSECT_QEMU_PREFIX` when set, otherwise the Homebrew locations.
    ///
    /// - Throws: `StartFailure` (69) naming the first missing path.
    private static func toolPaths(
        environment: [String: String],
        fileExists: (String) -> Bool
    ) throws -> QEMUToolPaths {
        let tools: QEMUToolPaths
        if let prefix = environment["INTERSECT_QEMU_PREFIX"], !prefix.isEmpty {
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
        if let missing = required.first(where: { !fileExists($0.path) }) {
            throw StartFailure(
                exitCode: unavailableExitCode,
                message: "QEMU is not installed (missing \(missing.path)); "
                    + "install it with: brew install qemu swtpm"
            )
        }
        return tools
    }

    // MARK: - Socket directory

    /// `/tmp/intersect-<uid>/<first 8 characters of the bundle's UUID>`, both private.
    ///
    /// - Throws: `StartFailure` (1) when the path is occupied by something else, or by
    ///   another user's directory.
    private static func makeSocketDirectory(bundle: VMBundle, userID: UInt32) throws -> URL {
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
    private static func makePrivateDirectory(
        at url: URL,
        fileManager: FileManager
    ) throws {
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
            throw StartFailure(
                exitCode: 1,
                message: "cannot use the socket directory \(url.path)"
            )
        }
        try fileManager.setAttributes(permissions, ofItemAtPath: url.path)
    }

    // MARK: - Error text

    /// English sentences for the QEMU errors `start` can meet.
    ///
    /// - Returns: `nil` for an error this command does not explain, so the caller can
    ///   fall back to `localizedDescription`.
    static func errorDescription(for error: Error) -> String? {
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
            case .alreadyRunning, .socketTimeout, .childExited:
                // These three need the VM's name and the bundle's log paths, so the
                // description is built where the bundle is at hand.
                return nil
            }
        }

        return nil
    }

    /// The descriptions that name the VM and the files to look at.
    private static func describe(
        _ error: QEMUControllerError,
        definition: VMDefinition,
        bundle: VMBundle
    ) -> String {
        let log = bundle.url.appendingPathComponent("qemu/qemu.log").path

        switch error {
        case .alreadyRunning:
            return "'\(definition.name)' is already running"
        case .socketTimeout(let path):
            return "QEMU did not open \(path) in time; see \(log)"
        case .childExited(let name, let status):
            return "\(name) exited with status \(status) during start-up; "
                + "see \(bundle.url.appendingPathComponent("qemu/\(name).log").path)"
        case .invalidState, .socketPathOccupied, .launchFailed:
            return errorDescription(for: error) ?? error.localizedDescription
        }
    }

    // MARK: - Signals

    /// Counts SIGINT / SIGTERM deliveries; the handler runs on another thread.
    private final class SignalCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var delivered = 0

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return delivered
        }

        func next() -> Int {
            lock.lock()
            delivered += 1
            let value = delivered
            lock.unlock()
            return value
        }
    }
}
