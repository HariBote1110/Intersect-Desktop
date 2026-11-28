// Lists the editions inside a Windows ISO: mounts it read-only, reads sources/install.wim (or .esd),
// and always detaches it again.

import Foundation

public enum WindowsMediaInspectorError: Error, Equatable {
    /// The mounted image has no sources/install.wim or sources/install.esd.
    case noInstallImage
    /// hdiutil attach did not return a mount point.
    case mountFailed(String)
}

/// Runs `hdiutil` with the given arguments and returns its standard output.
protocol HdiutilRunner: Sendable {
    func run(_ arguments: [String]) throws -> Data
}

/// `hdiutil` failed with a non-zero exit status.
struct HdiutilError: Error, Equatable {
    let status: Int32
    let message: String
}

struct ProcessHdiutilRunner: HdiutilRunner {
    func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardOutput = standardOutput
        process.standardError = standardError
        try process.run()
        // Read both pipes to the end before waiting, so a full pipe cannot block the child.
        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = standardError.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HdiutilError(
                status: process.terminationStatus,
                message: String(decoding: errorOutput, as: UTF8.self)
            )
        }
        return output
    }
}

/// Attaches and detaches disk images. The fake in the tests replaces hdiutil with a temporary directory.
protocol DiskImageMounter: Sendable {
    /// Attaches `image` read-only and returns the mount point.
    func attach(_ image: URL) throws -> URL
    func detach(_ mountPoint: URL, force: Bool) throws
}

struct HdiutilDiskImageMounter: DiskImageMounter {
    let runner: HdiutilRunner

    init(runner: HdiutilRunner = ProcessHdiutilRunner()) {
        self.runner = runner
    }

    func attach(_ image: URL) throws -> URL {
        let plist = try runner.run([
            "attach", "-readonly", "-nobrowse", "-noverify", "-noautofsck", "-plist", image.path
        ])
        return try Self.mountPoint(fromAttachPlist: plist)
    }

    func detach(_ mountPoint: URL, force: Bool) throws {
        var arguments = ["detach", mountPoint.path]
        if force {
            arguments.append("-force")
        }
        _ = try runner.run(arguments)
    }

    /// The first `mount-point` in the `system-entities` of hdiutil's attach plist.
    static func mountPoint(fromAttachPlist data: Data) throws -> URL {
        guard let property = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = property as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]],
              let path = entities.lazy.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw WindowsMediaInspectorError.mountFailed("hdiutil attach returned no mount point")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

public enum WindowsMediaInspector {
    /// The editions in a Windows ISO, read from its install image. The ISO is attached read-only and detached before returning.
    public static func inspect(iso: URL) throws -> [WindowsImageInfo] {
        try inspect(iso: iso, mounter: HdiutilDiskImageMounter())
    }

    static func inspect(iso: URL, mounter: DiskImageMounter) throws -> [WindowsImageInfo] {
        let mountPoint = try mounter.attach(iso)
        defer { detach(mountPoint, using: mounter) }
        let image = try installImage(in: mountPoint)
        return try readImages(at: image)
    }

    /// A plain detach first; if that fails, a forced one. Errors are not thrown from here
    /// because this runs in a `defer`.
    private static func detach(_ mountPoint: URL, using mounter: DiskImageMounter) {
        do {
            try mounter.detach(mountPoint, force: false)
        } catch {
            try? mounter.detach(mountPoint, force: true)
        }
    }

    /// `sources/install.wim` in preference to `sources/install.esd`, matched case-insensitively.
    private static func installImage(in mountPoint: URL) throws -> URL {
        guard let sources = child(of: mountPoint, named: "sources") else {
            throw WindowsMediaInspectorError.noInstallImage
        }
        for name in ["install.wim", "install.esd"] {
            if let image = child(of: sources, named: name) {
                return image
            }
        }
        throw WindowsMediaInspectorError.noInstallImage
    }

    private static func child(of directory: URL, named name: String) -> URL? {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Closes the handle before the caller detaches, because the image is still open until this returns.
    private static func readImages(at url: URL) throws -> [WindowsImageInfo] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try WIMImageInfoReader.images(fromWIMHeaderAndXML: handle)
    }
}
