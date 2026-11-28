// Tests for WindowsMediaInspector: finding the install image in a mounted ISO and always detaching it.
// Most tests use a fake mounter that "mounts" a temporary directory; the end-to-end test attaches a
// real ISO made with hdiutil and is skipped when hdiutil is missing.

import Foundation
import Testing
@testable import IntersectRuntime

/// A mounter stand-in. `attach` returns `mountPoint`; `detach` records each call.
private final class FakeDiskImageMounter: DiskImageMounter, @unchecked Sendable {
    private let lock = NSLock()
    private let mountPoint: URL
    private var detaches: [(URL, Bool)] = []
    private var attaches: [URL] = []
    var attachError: Error?
    /// When true, a non-forced detach fails, so the inspector has to force it.
    var refuseUnforcedDetach = false

    init(mountPoint: URL) {
        self.mountPoint = mountPoint
    }

    func attach(_ image: URL) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        attaches.append(image)
        if let attachError { throw attachError }
        return mountPoint
    }

    func detach(_ mountPoint: URL, force: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        detaches.append((mountPoint, force))
        if refuseUnforcedDetach && !force {
            throw FakeMounterError.refused
        }
    }

    var detachCalls: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return detaches.map { $0.1 }
    }

    var attachCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attaches.count
    }

    enum FakeMounterError: Error { case refused }
}

/// A WIM header with an uncompressed UTF-16 XML resource, as the reader expects.
private func inspectorWIMBytes(images: [(index: Int, name: String)]) -> Data {
    let body = images
        .map { "<IMAGE INDEX=\"\($0.index)\"><NAME>\($0.name)</NAME><WINDOWS><ARCH>12</ARCH></WINDOWS></IMAGE>" }
        .joined()
    let xml = "<WIM>\(body)</WIM>"
    var payload = Data([0xFF, 0xFE])
    for unit in xml.utf16 {
        payload.append(UInt8(unit & 0xFF))
        payload.append(UInt8(unit >> 8))
    }
    var header = [UInt8](repeating: 0, count: 208)
    header.replaceSubrange(0..<8, with: Array("MSWIM".utf8) + [0, 0, 0])
    header[8] = 208
    let resource: [UInt8] = [UInt8(payload.count & 0xFF), UInt8((payload.count >> 8) & 0xFF), 0, 0, 0, 0, 0, 0]
        + [208, 0, 0, 0, 0, 0, 0, 0]
        + [UInt8(payload.count & 0xFF), UInt8((payload.count >> 8) & 0xFF), 0, 0, 0, 0, 0, 0]
    header.replaceSubrange(0x48..<0x60, with: resource)
    return Data(header) + payload
}

/// A fresh temporary directory for one test.
private func inspectorTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("WindowsMediaInspectorTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A directory laid out like a mounted Windows ISO, with `sources/<fileName>` holding `wim`.
private func mountedTree(in base: URL, sourcesDirectory: String = "sources", fileName: String, wim: Data) throws -> URL {
    let mount = base.appendingPathComponent("mount", isDirectory: true)
    let sources = mount.appendingPathComponent(sourcesDirectory, isDirectory: true)
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    try wim.write(to: sources.appendingPathComponent(fileName))
    return mount
}

@Suite("WindowsMediaInspector")
struct WindowsMediaInspectorTests {
    @Test("lists the editions in sources/install.wim and detaches the image")
    func readsInstallWIM() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mount = try mountedTree(
            in: base,
            fileName: "install.wim",
            wim: inspectorWIMBytes(images: [(1, "Windows 11 Home"), (2, "Windows 11 Pro")])
        )
        let mounter = FakeDiskImageMounter(mountPoint: mount)

        let images = try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)

        #expect(images.map(\.name) == ["Windows 11 Home", "Windows 11 Pro"])
        #expect(images.map(\.index) == [1, 2])
        #expect(mounter.detachCalls == [false])
    }

    @Test("finds install.esd and matches names case-insensitively")
    func findsUpperCaseESD() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mount = try mountedTree(
            in: base,
            sourcesDirectory: "SOURCES",
            fileName: "INSTALL.ESD",
            wim: inspectorWIMBytes(images: [(1, "Windows 11 Enterprise")])
        )
        let mounter = FakeDiskImageMounter(mountPoint: mount)

        let images = try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)

        #expect(images.map(\.name) == ["Windows 11 Enterprise"])
    }

    @Test("an ISO without an install image is an error, and it is still detached")
    func noInstallImage() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mount = base.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount.appendingPathComponent("sources"), withIntermediateDirectories: true)
        let mounter = FakeDiskImageMounter(mountPoint: mount)

        #expect(throws: WindowsMediaInspectorError.noInstallImage) {
            try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)
        }
        #expect(mounter.detachCalls == [false])
    }

    @Test("a malformed install image still detaches the mounted ISO")
    func detachesAfterReadFailure() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mount = try mountedTree(in: base, fileName: "install.wim", wim: Data(repeating: 0x41, count: 256))
        let mounter = FakeDiskImageMounter(mountPoint: mount)

        #expect(throws: WIMImageInfoError.notAWIM) {
            try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)
        }
        #expect(mounter.detachCalls == [false])
    }

    @Test("a failed plain detach is retried with force")
    func forcesDetachWhenPlainDetachFails() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mount = try mountedTree(
            in: base,
            fileName: "install.wim",
            wim: inspectorWIMBytes(images: [(1, "Windows 11 Home")])
        )
        let mounter = FakeDiskImageMounter(mountPoint: mount)
        mounter.refuseUnforcedDetach = true

        _ = try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)

        #expect(mounter.detachCalls == [false, true])
    }

    @Test("an attach failure reports the error and detaches nothing")
    func attachFailure() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mounter = FakeDiskImageMounter(mountPoint: base)
        mounter.attachError = WindowsMediaInspectorError.mountFailed("no such image")

        #expect(throws: WindowsMediaInspectorError.mountFailed("no such image")) {
            try WindowsMediaInspector.inspect(iso: base.appendingPathComponent("win.iso"), mounter: mounter)
        }
        #expect(mounter.detachCalls.isEmpty)
    }

    @Test("the mount point is read from the attach plist")
    func parsesAttachPlist() throws {
        let plist: [String: Any] = [
            "system-entities": [
                ["content-hint": "GUID_partition_scheme", "dev-entry": "/dev/disk4"],
                ["content-hint": "Windows_NTFS", "mount-point": "/Volumes/CCCOMA_X64FRE", "dev-entry": "/dev/disk4s1"]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        #expect(try HdiutilDiskImageMounter.mountPoint(fromAttachPlist: data).path == "/Volumes/CCCOMA_X64FRE")
    }

    @Test("an attach plist without a mount point is rejected")
    func rejectsPlistWithoutMountPoint() throws {
        let plist: [String: Any] = ["system-entities": [["dev-entry": "/dev/disk4"]]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        #expect(throws: WindowsMediaInspectorError.self) {
            try HdiutilDiskImageMounter.mountPoint(fromAttachPlist: data)
        }
    }

    @Test(
        "inspects a real ISO through hdiutil attach and detach",
        .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil"), "hdiutil is required")
    )
    func endToEndWithRealISO() throws {
        let base = try inspectorTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let stage = base.appendingPathComponent("stage", isDirectory: true)
        let sources = stage.appendingPathComponent("sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try inspectorWIMBytes(images: [(1, "Windows 11 Home"), (2, "Windows 11 Pro")])
            .write(to: sources.appendingPathComponent("install.wim"))
        let iso = base.appendingPathComponent("test.iso")

        let make = Process()
        make.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        make.arguments = ["makehybrid", "-iso", "-joliet", "-default-volume-name", "TESTWIN", "-o", iso.path, stage.path]
        make.standardOutput = FileHandle.nullDevice
        make.standardError = FileHandle.nullDevice
        try make.run()
        make.waitUntilExit()
        try #require(make.terminationStatus == 0)

        let images = try WindowsMediaInspector.inspect(iso: iso)

        #expect(images.map(\.name) == ["Windows 11 Home", "Windows 11 Pro"])
    }
}

/// Opt-in check on a real Windows ISO, run as `INTERSECT_WINDOWS_ISO=/path/to.iso swift test --filter realWindowsISO`.
/// The ISO is attached read-only and detached again; it is never copied or modified.
@Suite("WindowsMediaInspector real ISO")
struct WindowsMediaInspectorRealISOTests {
    @Test(
        "lists the editions of the ISO named by INTERSECT_WINDOWS_ISO",
        .enabled(if: ProcessInfo.processInfo.environment["INTERSECT_WINDOWS_ISO"] != nil, "INTERSECT_WINDOWS_ISO is not set")
    )
    func realWindowsISO() throws {
        let path = try #require(ProcessInfo.processInfo.environment["INTERSECT_WINDOWS_ISO"])
        let images = try WindowsMediaInspector.inspect(iso: URL(fileURLWithPath: path))
        for image in images {
            print("EDITION \(image.index) \(image.name) arch=\(image.architecture.map(String.init) ?? "-") languages=\(image.languages.joined(separator: ","))")
        }
        #expect(!images.isEmpty)
    }
}
