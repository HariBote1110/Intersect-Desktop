// Tests for QEMUBundlePreparer: the files a bundle needs before QEMU can start.

import Foundation
import Testing
import IntersectCore
import IntersectQEMU

// MARK: - Helpers

/// A throwaway directory that the whole test cleans up afterwards.
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("QEMUBundlePreparerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func isDirectory(_ url: URL) -> Bool {
    var flag: ObjCBool = false
    let found = FileManager.default.fileExists(atPath: url.path, isDirectory: &flag)
    return found && flag.boolValue
}

/// A definition is only carried around; the preparer must not need it to do its work.
private func makeDefinition(name: String = "win11") -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disks/disk.img", sizeGiB: 1)]
    )
}

/// A bundle directory inside `base`; the preparer creates everything below it.
private func makeBundle(in base: URL, name: String = "win11") throws -> VMBundle {
    let url = base.appendingPathComponent("\(name).intersectvm", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return VMBundle(url: url, definition: makeDefinition(name: name))
}

/// A stand-in for the Homebrew firmware variables template.
private func makeTemplate(in base: URL, contents: String = "template-vars") throws -> URL {
    let url = base.appendingPathComponent("edk2-aarch64-vars.fd")
    try Data(contents.utf8).write(to: url)
    return url
}

/// The tool paths only matter for the firmware template in this unit.
private func makeToolPaths(template: URL) -> QEMUToolPaths {
    QEMUToolPaths(
        qemuSystem: URL(fileURLWithPath: "/opt/homebrew/bin/qemu-system-aarch64"),
        swtpm: URL(fileURLWithPath: "/opt/homebrew/bin/swtpm"),
        firmwareCode: URL(fileURLWithPath: "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"),
        firmwareVarsTemplate: template
    )
}

private func qemuDirectory(_ bundle: VMBundle) -> URL {
    bundle.url.appendingPathComponent("qemu", isDirectory: true)
}

private func uuidFile(_ bundle: VMBundle) -> URL {
    qemuDirectory(bundle).appendingPathComponent("uuid")
}

private func firmwareVarsFile(_ bundle: VMBundle) -> URL {
    qemuDirectory(bundle).appendingPathComponent("efi-vars.fd")
}

private func tpmDirectory(_ bundle: VMBundle) -> URL {
    qemuDirectory(bundle).appendingPathComponent("tpm", isDirectory: true)
}

private func text(at url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

private func fileSize(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.size] as? NSNumber)?.intValue ?? -1
}

// MARK: - qemu/ and the UUID

@Suite("QEMUBundlePreparer UUID")
struct QEMUBundlePreparerUUIDTests {

    @Test("prepare creates the qemu directory")
    func prepareCreatesQemuDirectory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        #expect(!exists(qemuDirectory(bundle)))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(isDirectory(qemuDirectory(bundle)))
    }

    @Test("prepare writes qemu/uuid as a lowercase UUID and a newline")
    func prepareWritesLowercaseUUID() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(isDirectory(qemuDirectory(bundle)))
        #expect(exists(uuidFile(bundle)))

        let contents = try text(at: uuidFile(bundle))
        #expect(contents.hasSuffix("\n"))
        #expect(contents == contents.lowercased(), "the UUID must be stored in lower case")

        let value = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(value.count == 36, "a canonical UUID string is 36 characters")
        #expect(UUID(uuidString: value) != nil, "the stored value must parse as a UUID")
        #expect(value == value.lowercased())
        #expect(try fileSize(uuidFile(bundle)) == 37, "36 characters plus the trailing newline")
    }

    @Test("two freshly prepared bundles get different UUIDs")
    func prepareGeneratesDistinctUUIDs() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let template = try makeTemplate(in: base)
        let tools = makeToolPaths(template: template)
        let first = try makeBundle(in: base, name: "first")
        let second = try makeBundle(in: base, name: "second")

        try QEMUBundlePreparer.prepare(bundle: first, tools: tools)
        try QEMUBundlePreparer.prepare(bundle: second, tools: tools)

        #expect(try text(at: uuidFile(first)) != (try text(at: uuidFile(second))))
    }

    @Test("an existing uuid is kept untouched")
    func prepareKeepsExistingUUID() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        let stored = "3f2b1c4a-5d6e-4f70-8a9b-0c1d2e3f4a5b\n"
        try Data(stored.utf8).write(to: uuidFile(bundle))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(try text(at: uuidFile(bundle)) == stored)
    }

    @Test("a uuid with surrounding whitespace is accepted and kept")
    func prepareAcceptsSurroundingWhitespace() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        let stored = "  3F2B1C4A-5D6E-4F70-8A9B-0C1D2E3F4A5B  \n"
        try Data(stored.utf8).write(to: uuidFile(bundle))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(try text(at: uuidFile(bundle)) == stored)
    }

    @Test("a corrupt uuid throws corruptUUID and leaves the file alone")
    func prepareThrowsOnCorruptUUID() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        try Data("not-a-uuid\n".utf8).write(to: uuidFile(bundle))

        #expect(throws: QEMUBackendError.corruptUUID) {
            try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))
        }

        #expect(try text(at: uuidFile(bundle)) == "not-a-uuid\n", "the corrupt file must not be rewritten")
    }

    @Test("an empty uuid file throws corruptUUID")
    func prepareThrowsOnEmptyUUID() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        try Data().write(to: uuidFile(bundle))

        #expect(throws: QEMUBackendError.corruptUUID) {
            try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))
        }
    }

    @Test("a uuid with extra characters throws corruptUUID")
    func prepareThrowsOnTrailingGarbage() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        try Data("3f2b1c4a-5d6e-4f70-8a9b-0c1d2e3f4a5bz\n".utf8).write(to: uuidFile(bundle))

        #expect(throws: QEMUBackendError.corruptUUID) {
            try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))
        }
    }
}

// MARK: - efi-vars.fd

@Suite("QEMUBundlePreparer firmware variables")
struct QEMUBundlePreparerFirmwareVarsTests {

    @Test("prepare copies the firmware variables template into qemu/efi-vars.fd")
    func prepareCopiesTemplate() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let template = try makeTemplate(in: base, contents: "template-bytes")
        #expect(!exists(firmwareVarsFile(bundle)))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: template))

        #expect(exists(firmwareVarsFile(bundle)))
        #expect(try Data(contentsOf: firmwareVarsFile(bundle)) == Data(contentsOf: template))
        #expect(try text(at: firmwareVarsFile(bundle)) == "template-bytes")
    }

    @Test("the template is left untouched")
    func prepareLeavesTemplateAlone() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let template = try makeTemplate(in: base, contents: "template-bytes")
        let before = try Data(contentsOf: template)

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: template))

        #expect(try Data(contentsOf: template) == before)
        #expect(exists(template))
    }

    @Test("an existing efi-vars.fd is never overwritten")
    func prepareKeepsExistingFirmwareVars() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        try Data("my-own-vars".utf8).write(to: firmwareVarsFile(bundle))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(try text(at: firmwareVarsFile(bundle)) == "my-own-vars")
    }

    @Test("a partly prepared bundle gets only the missing pieces")
    func prepareFillsInOnlyTheMissingFiles() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: qemuDirectory(bundle), withIntermediateDirectories: true)
        let stored = "3f2b1c4a-5d6e-4f70-8a9b-0c1d2e3f4a5b\n"
        try Data(stored.utf8).write(to: uuidFile(bundle))
        #expect(!exists(firmwareVarsFile(bundle)))
        #expect(!exists(tpmDirectory(bundle)))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base, contents: "template-bytes")))

        #expect(try text(at: uuidFile(bundle)) == stored)
        #expect(try text(at: firmwareVarsFile(bundle)) == "template-bytes")
        #expect(isDirectory(tpmDirectory(bundle)))
    }
}

// MARK: - tpm/

@Suite("QEMUBundlePreparer TPM state")
struct QEMUBundlePreparerTPMTests {

    @Test("prepare creates qemu/tpm as a directory")
    func prepareCreatesTPMDirectory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        #expect(!exists(tpmDirectory(bundle)))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(exists(tpmDirectory(bundle)))
        #expect(isDirectory(tpmDirectory(bundle)))
    }

    @Test("existing TPM state is kept")
    func prepareKeepsExistingTPMState() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try FileManager.default.createDirectory(at: tpmDirectory(bundle), withIntermediateDirectories: true)
        let state = tpmDirectory(bundle).appendingPathComponent("tpm2-00.permall")
        try Data("tpm-state".utf8).write(to: state)

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(isDirectory(tpmDirectory(bundle)))
        #expect(try text(at: state) == "tpm-state")
    }
}

// MARK: - Idempotency

@Suite("QEMUBundlePreparer idempotency")
struct QEMUBundlePreparerIdempotencyTests {

    @Test("preparing twice leaves the bundle exactly as the first run did")
    func prepareIsIdempotent() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let tools = makeToolPaths(template: try makeTemplate(in: base, contents: "template-bytes"))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)

        let uuidBefore = try Data(contentsOf: uuidFile(bundle))
        let varsBefore = try Data(contentsOf: firmwareVarsFile(bundle))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)

        #expect(try Data(contentsOf: uuidFile(bundle)) == uuidBefore)
        #expect(try Data(contentsOf: firmwareVarsFile(bundle)) == varsBefore)
        #expect(isDirectory(qemuDirectory(bundle)))
        #expect(isDirectory(tpmDirectory(bundle)))
    }

    @Test("preparing three times still succeeds and keeps one UUID")
    func prepareRepeatedlyIsStable() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let tools = makeToolPaths(template: try makeTemplate(in: base))

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)
        let first = try text(at: uuidFile(bundle))
        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)
        try QEMUBundlePreparer.prepare(bundle: bundle, tools: tools)

        #expect(try text(at: uuidFile(bundle)) == first)
        #expect(UUID(uuidString: first.trimmingCharacters(in: .whitespacesAndNewlines)) != nil)
    }

    @Test("prepare does not create or change the definition file")
    func prepareLeavesDefinitionAlone() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        try bundle.definition.encoded().write(to: bundle.definitionURL)
        let before = try Data(contentsOf: bundle.definitionURL)

        try QEMUBundlePreparer.prepare(bundle: bundle, tools: makeToolPaths(template: try makeTemplate(in: base)))

        #expect(try Data(contentsOf: bundle.definitionURL) == before)
    }
}
