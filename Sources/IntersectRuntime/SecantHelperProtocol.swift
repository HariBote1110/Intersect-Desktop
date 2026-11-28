// The line protocol between the app and a Secant helper process (I4), and the
// helper's command line. One JSON object per line, UTF-8; unknown lines are ignored.

import Foundation

/// A state the helper reports. The helper never reports `running` before the guest runs,
/// and `paused` is not sent because Secant cannot pause a VM.
public enum SecantHelperState: String, Codable, CaseIterable, Sendable, Equatable {
    case starting, running, stopping, stopped, exited
}

/// What the helper tells the app.
public enum SecantHelperEvent: Equatable, Sendable {
    /// `code` is the guest exit code, and is only used with `.exited`.
    case state(SecantHelperState, code: Int32?)
    case failed(String)
    case warning(String)
}

/// What the app tells the helper.
public enum SecantHelperCommand: String, Codable, CaseIterable, Sendable, Equatable {
    /// Presses the virtual power button.
    case powerOff
    /// Stops the VM now.
    case stop
    /// Brings the VM's window forward.
    case showDisplay
}

/// Encodes and decodes protocol lines. Lines carry no trailing newline.
public enum SecantHelperWire {

    /// The fields of one line. Each line uses only some of them.
    private struct Line: Codable {
        var event: String?
        var state: SecantHelperState?
        var code: Int32?
        var message: String?
        var command: SecantHelperCommand?
    }

    public static func line(for event: SecantHelperEvent) -> String {
        switch event {
        case .state(let state, let code):
            return encode(Line(event: "state", state: state, code: code))
        case .failed(let message):
            return encode(Line(event: "failed", message: message))
        case .warning(let message):
            return encode(Line(event: "warning", message: message))
        }
    }

    public static func line(for command: SecantHelperCommand) -> String {
        encode(Line(command: command))
    }

    /// The event a line carries, or nil for garbage, unknown events and malformed fields.
    public static func event(from line: String) -> SecantHelperEvent? {
        guard let decoded = decode(line), let name = decoded.event else { return nil }
        switch name {
        case "state":
            guard let state = decoded.state else { return nil }
            return .state(state, code: decoded.code)
        case "failed":
            guard let message = decoded.message else { return nil }
            return .failed(message)
        case "warning":
            guard let message = decoded.message else { return nil }
            return .warning(message)
        default:
            return nil
        }
    }

    /// The command a line carries, or nil for garbage and unknown commands.
    public static func command(from line: String) -> SecantHelperCommand? {
        decode(line)?.command
    }

    private static func encode(_ line: Line) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Every value is a string or a number, so encoding cannot fail.
        let data = (try? encoder.encode(line)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ line: String) -> Line? {
        try? JSONDecoder().decode(Line.self, from: Data(line.utf8))
    }
}

/// Splits bytes read from a pipe into lines. A line can arrive in several chunks.
public struct SecantHelperLineBuffer: Sendable {
    private var pending = Data()

    public init() {}

    /// Adds `data` and returns the complete lines it finished, without empty ones.
    public mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = Data(pending[pending.startIndex..<newline])
            pending = Data(pending[(newline + 1)...])
            if !line.isEmpty {
                lines.append(String(decoding: line, as: UTF8.self))
            }
        }
        return lines
    }

    /// The text left without a newline at the end of the input, if any.
    public mutating func flush() -> [String] {
        defer { pending = Data() }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}

/// The command line that starts a helper: the app's own executable with `--secant-helper`.
public struct SecantHelperArguments: Equatable, Sendable {
    public static let flag = "--secant-helper"

    /// The store root the helper loads the VM from.
    public var rootPath: String
    /// The VM to run.
    public var name: String
    /// The install media paths, in the order the request gave them.
    public var installMedia: [String]
    /// The answer media path, when the VM has one.
    public var answerMedia: String?

    public init(rootPath: String, name: String, installMedia: [String] = [], answerMedia: String? = nil) {
        self.rootPath = rootPath
        self.name = name
        self.installMedia = installMedia
        self.answerMedia = answerMedia
    }

    /// The arguments after the executable path.
    public var commandLineArguments: [String] {
        var arguments = [Self.flag, "--root", rootPath, "--name", name]
        for path in installMedia {
            arguments += ["--install-media", path]
        }
        if let answerMedia {
            arguments += ["--answer-media", answerMedia]
        }
        return arguments
    }

    public enum Parse: Equatable, Sendable {
        /// An ordinary launch of the app.
        case notHelper
        case helper(SecantHelperArguments)
        /// The helper flag is present, but its arguments are not usable.
        case invalid(String)
    }

    /// Reads a full command line (its first item is the executable path).
    public static func parse(_ arguments: [String]) -> Parse {
        guard arguments.contains(flag) else { return .notHelper }
        guard let root = value(after: "--root", in: arguments) else {
            return .invalid("--root is missing")
        }
        guard let name = value(after: "--name", in: arguments) else {
            return .invalid("--name is missing")
        }
        var media: [String] = []
        var index = arguments.startIndex
        while let next = arguments[index...].firstIndex(of: "--install-media") {
            guard let path = value(at: next + 1, in: arguments) else {
                return .invalid("--install-media is missing its path")
            }
            media.append(path)
            index = next + 2
        }
        var answer: String?
        if arguments.contains("--answer-media") {
            guard let path = value(after: "--answer-media", in: arguments) else {
                return .invalid("--answer-media is missing its path")
            }
            answer = path
        }
        return .helper(SecantHelperArguments(rootPath: root, name: name, installMedia: media, answerMedia: answer))
    }

    /// The item after the first `option`, unless it is missing, empty or another option.
    private static func value(after option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option) else { return nil }
        return value(at: index + 1, in: arguments)
    }

    private static func value(at index: Int, in arguments: [String]) -> String? {
        guard index < arguments.count else { return nil }
        let value = arguments[index]
        return value.isEmpty || value.hasPrefix("--") ? nil : value
    }
}

/// What the helper does when its input (the app's end of the pipe) closes.
public enum SecantHelperEOFAction: Equatable, Sendable {
    /// Nothing is running: exit now.
    case exitNow
    /// The guest is still starting, so there is nothing to shut down: stop now.
    case stopNow
    /// Press the power button, then stop the VM if it has not stopped in time.
    case powerOffThenStop
    /// The guest is already shutting down: wait, then stop the VM if it has not stopped in time.
    case waitThenStop
}

public enum SecantHelperEOFPolicy {
    /// How long the guest has to shut itself down after the app goes away.
    public static let powerOffTimeout: TimeInterval = 60

    public static func action(for state: VMSessionState) -> SecantHelperEOFAction {
        switch state {
        case .stopped, .exited, .failed:
            return .exitNow
        case .starting:
            return .stopNow
        case .running, .paused:
            return .powerOffThenStop
        case .stopping:
            return .waitThenStop
        }
    }
}
