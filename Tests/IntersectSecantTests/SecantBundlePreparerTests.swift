// Tests for SecantBundlePreparer: the files a bundle needs under `secant/` before Secant can start.

import Foundation
import Testing
import IntersectCore
@testable import IntersectSecant

// MARK: - Helpers

/// A throwaway directory that the test removes afterwards.
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("SecantBundlePreparerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func makeDefinition(name: String = "win11") -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disks/system.img", sizeGiB: 1)]
    )
}

/// A bundle directory created through `VMStore`, so `vm.json` exists as in real use.
private func makeBundle(in base: URL) throws -> VMBundle {
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    return try store.create(makeDefinition())
}

/// A stand-in for the Homebrew firmware image.
private func makeFirmwareSource(in base: URL, contents: String = "firmware-image") throws -> URL {
    let url = base.appendingPathComponent("SECANT_EFI.fd")
    try Data(contents.utf8).write(to: url)
    return url
}

private func secantDirectory(_ bundle: VMBundle) -> URL {
    bundle.url.appendingPathComponent("secant", isDirectory: true)
}

private func isDirectory(_ url: URL) -> Bool {
    var flag: ObjCBool = false
    let found = FileManager.default.fileExists(atPath: url.path, isDirectory: &flag)
    return found && flag.boolValue
}

private func text(at url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

// MARK: - Tests

@Suite("SecantBundlePreparer")
struct SecantBundlePreparerTests {

    @Test("prepare creates the secant directory and copies the firmware into it")
    func prepareCopiesFirmware() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        let source = try makeFirmwareSource(in: base)

        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))

        #expect(isDirectory(secantDirectory(bundle)))
        let copied = secantDirectory(bundle).appendingPathComponent("SECANT_EFI.fd")
        #expect(try text(at: copied) == "firmware-image")
    }

    @Test("prepare does not create the UEFI variable store, which Secant creates on first boot")
    func prepareDoesNotCreateVars() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        let source = try makeFirmwareSource(in: base)

        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))

        let vars = secantDirectory(bundle).appendingPathComponent("efi-vars.fd")
        #expect(!FileManager.default.fileExists(atPath: vars.path))
    }

    @Test("prepare is idempotent and keeps an existing firmware copy even when the source changed")
    func prepareKeepsExistingCopy() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        let source = try makeFirmwareSource(in: base, contents: "first")

        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))
        try Data("second".utf8).write(to: source)
        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))

        let copied = secantDirectory(bundle).appendingPathComponent("SECANT_EFI.fd")
        #expect(try text(at: copied) == "first")
    }

    @Test("a regular file named secant is reported as an invalid bundle item")
    func secantFileIsInvalid() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        try Data().write(to: secantDirectory(bundle))
        let source = try makeFirmwareSource(in: base)

        #expect(throws: SecantBackendError.invalidBundleItem("secant")) {
            try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))
        }
    }

    @Test("a directory at secant/SECANT_EFI.fd is reported as an invalid bundle item")
    func firmwareDirectoryIsInvalid() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        let firmware = secantDirectory(bundle).appendingPathComponent("SECANT_EFI.fd", isDirectory: true)
        try FileManager.default.createDirectory(at: firmware, withIntermediateDirectories: true)
        let source = try makeFirmwareSource(in: base)

        #expect(throws: SecantBackendError.invalidBundleItem("secant/SECANT_EFI.fd")) {
            try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))
        }
    }

    @Test("a directory at secant/efi-vars.fd is reported as an invalid bundle item")
    func varsDirectoryIsInvalid() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        let vars = secantDirectory(bundle).appendingPathComponent("efi-vars.fd", isDirectory: true)
        try FileManager.default.createDirectory(at: vars, withIntermediateDirectories: true)
        let source = try makeFirmwareSource(in: base)

        #expect(throws: SecantBackendError.invalidBundleItem("secant/efi-vars.fd")) {
            try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))
        }
    }

    @Test("an existing regular efi-vars.fd is left untouched")
    func existingVarsIsKept() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: secantDirectory(bundle), withIntermediateDirectories: true)
        let vars = secantDirectory(bundle).appendingPathComponent("efi-vars.fd")
        try Data("existing-vars".utf8).write(to: vars)
        let source = try makeFirmwareSource(in: base)

        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))

        #expect(try text(at: vars) == "existing-vars")
    }
}
