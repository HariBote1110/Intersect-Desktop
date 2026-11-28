// Builds the read-only answer ISO (autounattend.xml, setup scripts, GuestTools) that Windows Setup reads
// from a second USB CD-ROM. The image is made with `hdiutil makehybrid` (ISO 9660 + Joliet).

import Foundation

public enum AnswerMediaError: Error, Equatable {
    /// A relative path is empty, absolute, or contains `.`, `..` or an empty component.
    case invalidPath(String)
    /// hdiutil reported success, but the output has no ISO 9660 volume descriptor.
    case notISO
}

public enum AnswerMediaBuilder {
    /// Writes an ISO at `destination`, replacing any file there.
    ///
    /// - Parameters:
    ///   - files: relative path inside the image (for example `autounattend.xml` or `setup/first-logon.cmd`) to contents.
    ///   - directories: relative destination name inside the image to the source directory copied there.
    ///   - volumeName: the volume label Windows shows for the CD-ROM.
    public static func build(
        files: [String: Data],
        copying directories: [String: URL],
        volumeName: String,
        to destination: URL
    ) throws {
        try build(
            files: files,
            copying: directories,
            volumeName: volumeName,
            to: destination,
            runner: ProcessHdiutilRunner()
        )
    }

    /// Deletes the file at `url` if it exists. The app calls this after the session ends.
    public static func remove(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func build(
        files: [String: Data],
        copying directories: [String: URL],
        volumeName: String,
        to destination: URL,
        runner: HdiutilRunner
    ) throws {
        for path in files.keys {
            try validate(path)
        }
        for path in directories.keys {
            try validate(path)
        }

        let fileManager = FileManager.default
        let stage = fileManager.temporaryDirectory
            .appendingPathComponent("AnswerMedia-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stage) }

        for (path, contents) in files {
            let target = stage.appendingPathComponent(path)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: target)
        }
        for (name, source) in directories {
            let target = stage.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: source, to: target)
        }

        // Written beside the destination so the final move is a rename on the same volume.
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial.iso")
        defer { try? fileManager.removeItem(at: partial) }

        try runner.run([
            "makehybrid", "-iso", "-joliet", "-default-volume-name", volumeName, "-o", partial.path, stage.path
        ])
        try verifyISO(at: partial)

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: partial)
        } else {
            try fileManager.moveItem(at: partial, to: destination)
        }
    }

    /// Rejects anything that could land outside the stage directory.
    private static func validate(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        let isValid = !path.isEmpty
            && !path.hasPrefix("/")
            && !path.contains("\\")
            && !path.contains("\0")
            && !components.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        guard isValid else {
            throw AnswerMediaError.invalidPath(path)
        }
    }

    /// The ISO 9660 volume descriptor sits at sector 16 (byte 32768); its identifier "CD001" starts at byte 32769.
    private static func verifyISO(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 32769)
        let identifier = try handle.read(upToCount: 5) ?? Data()
        guard identifier == Data("CD001".utf8) else {
            throw AnswerMediaError.notISO
        }
    }
}
