// Command layer for the `intersect` executable: arguments in, text out.

import Foundation
import IntersectCore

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
      help                          Show this help

    Options:
      --root <directory>            Store location; defaults to INTERSECT_ROOT, then
                                    ~/Library/Application Support/Intersect/VMs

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
        standardError: (String) -> Void
    ) -> Int32 {
        do {
            try perform(
                arguments: arguments,
                environment: environment,
                standardOutput: standardOutput
            )
            return 0
        } catch let failure as UsageFailure {
            standardError("error: \(failure.message)\n")
            standardError(usage)
            return 64
        } catch {
            standardError("error: \(describe(error))\n")
            return 1
        }
    }

    // MARK: - Dispatch

    private static func perform(
        arguments: [String],
        environment: [String: String],
        standardOutput: (String) -> Void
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
        let store = VMStore(rootDirectory: try rootURL(flag: rootFromFlag, environment: environment))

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

        default:
            throw UsageFailure(message: "unknown command '\(command.text)'")
        }
    }

    // MARK: - Argument helpers

    private static func requireNoOperands(_ commandOperands: [Operand], command: String) throws {
        guard let operand = commandOperands.first else { return }
        if operand.isOption {
            throw UsageFailure(message: "unknown option '\(operand.text)'")
        }
        throw UsageFailure(message: "'\(command)' takes no arguments")
    }

    /// Root precedence: `--root`, then `INTERSECT_ROOT`, then the user's home directory.
    private static func rootURL(flag: String?, environment: [String: String]) throws -> URL {
        if let flag {
            return URL(fileURLWithPath: flag, isDirectory: true)
        }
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
            }
        }

        if let error = error as? VMDefinitionError {
            return "invalid VM definition: \(describe(error))"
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
        }
    }
}
