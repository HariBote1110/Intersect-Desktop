// Command layer for the `intersect` executable: arguments in, text out.

import Foundation
import IntersectCore
import IntersectQEMU
import IntersectRuntime

/// Interprets a command line and returns the process exit code.
public struct CommandRunner {

    // MARK: - Usage

    private static let usage = """
    Usage: intersect <command> [options]

    Commands:
      list                          List the stored VMs
      create <definition.json>      Create a VM from a definition file
      show <name>                   Print the stored definition of a VM
      delete <name> [--permanent]   Delete a VM (moved to the Trash by default)
      start <name> [options]        Run a Windows VM until it ends (QEMU or Secant backend)
      help                          Show this help

    Options:
      --root <directory>            Store location; defaults to INTERSECT_ROOT, then
                                    ~/Library/Application Support/Intersect/VMs

    Options for start:
      --install-media <path>        Attach an ISO as a CD-ROM; may be repeated
      --graphics ramfb|virtio-gpu   Display device; defaults to ramfb
      --clipboard                   Share the clipboard with the guest

    Press Ctrl-C once to request a shutdown, twice to force the VM to stop.
    Secant VMs (backend "intersect") have no shutdown request: Ctrl-C once only
    explains that, and twice stops the VM. Their firmware comes from
    INTERSECT_SECANT_FIRMWARE, or SECANT_EFI.fd beside the executable.

    """

    /// A command line that cannot be understood; reported with the usage text.
    private struct UsageFailure: Error {
        let message: String
    }

    /// One argument after the global options have been removed.
    ///
    /// `isLiteral` is true for arguments that came after `--`: they are operands even when they
    /// start with a dash.
    private struct Operand {
        let text: String
        let isLiteral: Bool

        var isOption: Bool { text.hasPrefix("-") && !isLiteral }
    }

    // MARK: - Entry point

    public static func run(
        arguments: [String],
        environment: [String: String],
        standardOutput: (String) -> Void,
        standardError: @escaping (String) -> Void,
        factory: VMRunnerFactory = .live
    ) -> Int32 {
        do {
            try perform(
                arguments: arguments,
                environment: environment,
                standardOutput: standardOutput,
                standardError: standardError,
                factory: factory
            )
            return 0
        } catch let failure as UsageFailure {
            standardError("error: \(failure.message)\n")
            standardError(usage)
            return 64
        } catch let failure as StartFailure {
            standardError("error: \(failure.message)\n")
            return failure.exitCode
        } catch {
            standardError("error: \(describe(error))\n")
            return 1
        }
    }

    // MARK: - Dispatch

    private static func perform(
        arguments: [String],
        environment: [String: String],
        standardOutput: (String) -> Void,
        standardError: @escaping (String) -> Void,
        factory: VMRunnerFactory
    ) throws {
        var operands: [Operand] = []
        var rootFromFlag: String?
        var index = 0

        // `--root` is global and is removed before the command is read; the first one wins.
        // Everything after `--` is an operand, dashes or not (and `--root` there is just a operand).
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                for literal in arguments[(index + 1)...] {
                    operands.append(Operand(text: literal, isLiteral: true))
                }
                break
            }
            if argument == "--root" {
                guard index + 1 < arguments.count else {
                    throw UsageFailure(message: "option '--root' requires a value")
                }
                let value = arguments[index + 1]
                guard !value.isEmpty else {
                    throw UsageFailure(message: "option '--root' requires a non-empty value")
                }
                if rootFromFlag == nil {
                    rootFromFlag = value
                }
                index += 2
            } else {
                operands.append(Operand(text: argument, isLiteral: false))
                index += 1
            }
        }

        guard let command = operands.first else {
            throw UsageFailure(message: "no command given")
        }
        let commandOperands = Array(operands.dropFirst())

        // Resolve the root before the command text so a bad `--root` is reported either way.
        let store = VMStore(rootDirectory: rootURL(flag: rootFromFlag, environment: environment))

        switch command.text {
        case "help", "--help", "-h":
            try requireNoOperands(commandOperands, command: command.text)
            standardOutput(usage)

        case "list":
            try requireNoOperands(commandOperands, command: command.text)
            let listing = try store.list()
            var text = ""
            for bundle in listing.bundles {
                let definition = bundle.definition
                text += "\(definition.name)\t\(definition.guest.rawValue)\t"
                text += "\(definition.cpuCount)\t\(definition.memoryMiB)\n"
            }
            for url in listing.brokenBundleURLs {
                text += "broken\t\(url.lastPathComponent)\n"
            }
            if !text.isEmpty {
                standardOutput(text)
            }

        case "create":
            guard commandOperands.count == 1 else {
                throw UsageFailure(message: "'create' takes exactly one definition file")
            }
            let operand = commandOperands[0]
            guard !operand.isOption else {
                throw UsageFailure(message: "unknown option '\(operand.text)'")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: operand.text))
            let definition = try VMDefinition.decode(from: data)
            let bundle = try store.create(definition)
            standardOutput(bundle.url.path + "\n")

        case "show":
            guard commandOperands.count == 1 else {
                throw UsageFailure(message: "'show' takes exactly one VM name")
            }
            let operand = commandOperands[0]
            guard !operand.isOption else {
                throw UsageFailure(message: "unknown option '\(operand.text)'")
            }
            let bundle = try store.load(named: operand.text)
            let definition = String(decoding: try bundle.definition.encoded(), as: UTF8.self)
            standardOutput(definition + "\n")

        case "delete":
            var names: [String] = []
            var permanent = false
            for operand in commandOperands {
                if operand.text == "--permanent" && !operand.isLiteral {
                    permanent = true
                } else if operand.isOption {
                    throw UsageFailure(message: "unknown option '\(operand.text)'")
                } else {
                    names.append(operand.text)
                }
            }
            guard names.count == 1 else {
                throw UsageFailure(message: "'delete' takes exactly one VM name")
            }
            try store.delete(named: names[0], mode: permanent ? .permanent : .moveToTrash)

        case "start":
            let options = try parseStartOptions(commandOperands)
            try StartCommand.run(
                options: options,
                store: store,
                environment: environment,
                factory: factory,
                standardOutput: standardOutput,
                standardError: standardError
            )

        default:
            throw UsageFailure(message: "unknown command '\(command.text)'")
        }
    }

    // MARK: - Argument helpers

    /// Reads `start`'s operands: exactly one VM name, plus the repeatable
    /// `--install-media`, `--graphics` and `--clipboard`.
    private static func parseStartOptions(_ commandOperands: [Operand]) throws -> StartCommand.Options {
        var name: String?
        var installMedia: [URL] = []
        var graphics: QEMUGraphics = .ramfb
        var clipboard = false
        var index = 0

        func value(after option: String) throws -> String {
            guard index + 1 < commandOperands.count else {
                throw UsageFailure(message: "option '\(option)' requires a value")
            }
            let operand = commandOperands[index + 1]
            guard !operand.isOption else {
                throw UsageFailure(message: "option '\(option)' requires a value")
            }
            guard !operand.text.isEmpty else {
                throw UsageFailure(message: "option '\(option)' requires a non-empty value")
            }
            index += 1
            return operand.text
        }

        while index < commandOperands.count {
            let operand = commandOperands[index]
            if operand.isOption {
                switch operand.text {
                case "--install-media":
                    let path = try value(after: operand.text)
                    installMedia.append(URL(fileURLWithPath: path))
                case "--graphics":
                    let value = try value(after: operand.text)
                    switch value {
                    case "ramfb":
                        graphics = .ramfb
                    case "virtio-gpu":
                        graphics = .virtioGPU
                    default:
                        throw UsageFailure(
                            message: "'\(value)' is not a display device; use ramfb or virtio-gpu"
                        )
                    }
                case "--clipboard":
                    clipboard = true
                default:
                    throw UsageFailure(message: "unknown option '\(operand.text)'")
                }
            } else if name == nil {
                name = operand.text
            } else {
                throw UsageFailure(message: "'start' takes exactly one VM name")
            }
            index += 1
        }

        guard let name else {
            throw UsageFailure(message: "'start' takes exactly one VM name")
        }
        return StartCommand.Options(
            name: name,
            installMedia: installMedia,
            graphics: graphics,
            clipboard: clipboard
        )
    }

    private static func requireNoOperands(_ commandOperands: [Operand], command: String) throws {
        guard let operand = commandOperands.first else { return }
        if operand.isOption {
            throw UsageFailure(message: "unknown option '\(operand.text)'")
        }
        throw UsageFailure(message: "'\(command)' takes no arguments")
    }

    /// Root precedence: `--root`, then the environment's default.
    private static func rootURL(flag: String?, environment: [String: String]) -> URL {
        if let flag {
            return URL(fileURLWithPath: flag, isDirectory: true)
        }
        return defaultStoreRootURL(environment: environment)
    }

    // MARK: - Error text

    private static func describe(_ error: Error) -> String {
        if let error = error as? VMStoreError {
            switch error {
            case .alreadyExists(let name):
                return "a VM named '\(name)' already exists"
            case .notFound(let name):
                return "no VM named '\(name)'"
            case .invalidBundleName(let name):
                return "'\(name)' is not a valid VM name"
            case .invalidDiskPath(let path):
                return "'\(path)' is not a valid disk path"
            case .inconsistentBundle(let name):
                return "the bundle for '\(name)' is inconsistent with its vm.json"
            case .nameChangeNotAllowed:
                return "a VM cannot be renamed"
            case .diskLayoutChangeNotAllowed:
                return "the disks cannot be added, removed or re-pathed"
            case .diskShrinkNotAllowed(let path):
                return "the disk '\(path)' cannot be made smaller"
            }
        }

        if let error = error as? VMDefinitionError {
            return "invalid VM definition: \(describe(error))"
        }

        // Errors the QEMU backend defines, shared with `intersect start`.
        if error is QEMUBackendError {
            return VMLaunchMessages.describe(error, name: "")
        }

        if let error = error as? QEMUControllerError {
            switch error {
            case .alreadyRunning(let path):
                return "the VM at \(path) is already running"
            case .socketTimeout(let path):
                return "QEMU did not open \(path) in time"
            case .childExited(let name, let status):
                return "\(name) exited with status \(status) during start-up"
            case .invalidState, .socketPathOccupied, .launchFailed:
                return error.localizedDescription
            }
        }

        return error.localizedDescription
    }

    private static func describe(_ error: VMDefinitionError) -> String {
        switch error {
        case .unsupportedSchemaVersion(let version):
            return "unsupported schema version \(version)"
        case .emptyName:
            return "the name is empty"
        case .invalidCPUCount(let count):
            return "cpuCount must be at least 1, but is \(count)"
        case .insufficientMemory(let memory):
            return "memoryMiB must be at least 1024, but is \(memory)"
        case .noDisks:
            return "at least one disk is required"
        case .invalidDiskSize(let size):
            return "a disk size of \(size) GiB is out of range"
        case .invalidSharedFolderTag(let tag):
            return "'\(tag)' is not a valid shared folder tag"
        case .duplicateSharedFolderTag(let tag):
            return "the shared folder tag '\(tag)' is used twice"
        case .backendRequiresSchemaVersion2:
            return "the backend needs schema version 2"
        case .unsupportedBackend(let guest, let backend):
            return "\(guest.rawValue) cannot run on the \(backend.rawValue) backend"
        case .invalidDisplaySize(let width, let height):
            return "the display size \(width)x\(height) is out of range"
        }
    }
}
