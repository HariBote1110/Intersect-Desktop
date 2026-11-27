// `intersect start <name>`: runs one Windows ARM VM on the QEMU backend in the
// foreground until it ends.

import Foundation
import IntersectCore
import IntersectQEMU
import IntersectRuntime
import IntersectSecant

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

    /// Said on the first Ctrl-C for a Secant VM, which has no power button yet.
    static let secantCtrlCText =
        "Secant has no power button yet; press Ctrl-C again to stop the VM (Windows is not shut down cleanly)\n"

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
        // 1-6. The VM, the backend, the tools, the bundle's files, the socket
        //      directory and the launch plan, all shared with the app.
        let launchEnvironment = VMLaunchEnvironment(
            environment: environment,
            fileExists: { path in factory.fileExists(path) },
            userID: factory.userID
        )
        let request = VMLaunchRequest(
            name: options.name,
            installMedia: options.installMedia,
            graphics: options.graphics,
            clipboard: options.clipboard
        )
        let preparation: VMLaunchPreparation
        do {
            preparation = try VMLauncher.prepare(request, store: store, environment: launchEnvironment)
        } catch let error as VMLaunchError {
            throw startFailure(for: error)
        }
        let bundle = preparation.bundle
        let definition = bundle.definition

        for warning in preparation.warnings {
            standardError("warning: \(warning)\n")
        }

        // 7. Start it. A `QEMUControllerError` is explained here because its text
        //    needs the VM's name and the bundle's paths; other errors keep the
        //    descriptions `CommandRunner` already has.
        let isSecant: Bool
        if case .secant = preparation.plan {
            isSecant = true
        } else {
            isSecant = false
        }

        let runner = factory.makeRunner(bundle, preparation.plan)
        do {
            try runner.start()
        } catch let error as QEMUControllerError {
            throw StartFailure(
                exitCode: 1,
                message: VMLaunchMessages.describe(error, name: definition.name, bundle: bundle)
            )
        } catch let error as VMLaunchError {
            throw startFailure(for: error)
        }
        standardOutput("started \(definition.name)\n")

        // 8. Wait, turning the first SIGINT/SIGTERM into a graceful shutdown request
        //    and the second into a forced stop. Secant has no graceful request, so its
        //    first Ctrl-C only explains that.
        let signals = SignalCounter()
        factory.installSignalHandler {
            switch signals.next() {
            case 1:
                try? runner.requestPowerOff()
                standardError(isSecant
                    ? secantCtrlCText
                    : "requesting shutdown; press Ctrl-C again to force\n")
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
            let logPath = isSecant
                ? bundle.url.appendingPathComponent("secant/secant.log").path
                : bundle.url.appendingPathComponent("qemu/qemu.log").path
            let backend = isSecant ? "Secant" : "QEMU"
            throw StartFailure(
                exitCode: 1,
                message: "\(backend) exited with status \(status); see \(logPath)"
            )
        case .paused, .running:
            // Not a final state; treat it as a clean stop rather than a crash.
            return
        }
    }

    /// The exit code and text for a preparation failure.
    private static func startFailure(for error: VMLaunchError) -> StartFailure {
        switch error {
        case .unavailable(let message):
            return StartFailure(exitCode: unavailableExitCode, message: message)
        case .failed(let message):
            return StartFailure(exitCode: 1, message: message)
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
