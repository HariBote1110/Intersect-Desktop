import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

/// 各テスト専用の一時ディレクトリ。root の親として使い、テスト終了時に丸ごと消す。
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("VMStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// `fileExists(atPath:)` 用のパス。
private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// `/var` と `/private/var` のような差異で比較が揺れないようにそろえる。
private func normalised(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
}

private func fileSize(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.size] as? NSNumber)?.intValue ?? -1
}

/// Rewrites `vm.json` with the encoded form of `definition` (the shape `decode` accepts).
private func writeDefinition(_ definition: VMDefinition, to bundle: VMBundle) throws {
    try definition.encoded().write(to: bundle.definitionURL)
}

private func makeDefinition(
    name: String = "win11",
    cpuCount: Int = 4,
    memoryMiB: Int = 8192,
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 1)]
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks
    )
}

// MARK: - create

@Suite("VMStore create")
struct VMStoreCreateTests {

    @Test("create builds the bundle, writes vm.json and returns the right URLs")
    func createBuildsBundle() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let disk = DiskDefinition(path: "disk.img", sizeGiB: 1)
        let definition = makeDefinition(disks: [disk])

        let bundle = try store.create(definition)

        let expectedURL = root.appendingPathComponent("win11.intersectvm", isDirectory: true)
        #expect(bundle.url.lastPathComponent == "win11.intersectvm")
        #expect(normalised(bundle.url) == normalised(expectedURL))
        #expect(normalised(bundle.definitionURL) == normalised(expectedURL.appendingPathComponent("vm.json")))

        #expect(bundle.definition == definition)
        #expect(exists(bundle.definitionURL))

        let data = try Data(contentsOf: bundle.definitionURL)
        let decoded = try VMDefinition.decode(from: data)
        #expect(decoded == definition)
    }

    @Test("create makes a missing root directory, including intermediate directories")
    func createMakesMissingRoot() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // root は存在しない入れ子のパス。中間ディレクトリも作られるはず。
        let root = base
            .appendingPathComponent("does", isDirectory: true)
            .appendingPathComponent("not", isDirectory: true)
            .appendingPathComponent("exist", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        #expect(!exists(root))

        let bundle = try store.create(makeDefinition())

        #expect(exists(root))
        #expect(exists(bundle.url))
        #expect(exists(bundle.definitionURL))
    }

    @Test("a relative disk is created with exactly sizeGiB x 1024^3 bytes")
    func createMakesRelativeDiskOfExactSize() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let disk = DiskDefinition(path: "disks/a.img", sizeGiB: 1)

        let bundle = try store.create(makeDefinition(disks: [disk]))

        // Spec: relative disks live inside the bundle, with their subdirectories created.
        let diskURL = bundle.url.appendingPathComponent("disks/a.img")
        #expect(exists(diskURL))
        #expect(exists(diskURL.deletingLastPathComponent()))
        #expect(try fileSize(diskURL) == 1_073_741_824)
    }

    @Test("an absolute disk path is referenced but never created")
    func createLeavesAbsoluteDiskAlone() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let absolutePath = base
            .appendingPathComponent("external", isDirectory: true)
            .appendingPathComponent("existing.img")
        let disk = DiskDefinition(path: absolutePath.path, sizeGiB: 64)

        _ = try store.create(makeDefinition(disks: [disk]))

        #expect(!exists(absolutePath))
    }

    @Test("create of an existing name throws alreadyExists")
    func createExistingNameThrowsAlreadyExists() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        #expect(throws: VMStoreError.alreadyExists("win11")) {
            try store.create(makeDefinition())
        }
    }

    @Test("a validation error is rethrown untouched and nothing is written")
    func createRethrowsValidationError() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try store.create(makeDefinition(cpuCount: 0))
        }

        #expect(!exists(root))
    }

    @Test("invalid bundle names are rejected and nothing is written")
    func createRejectsInvalidNames() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidNames = [
            " win11",                            // 前後の空白
            "win/11",                            // "/" を含む
            "win:11",                            // ":" を含む
            ".win11",                            // "." で始まる
            String(repeating: "a", count: 201)   // 201 バイト
        ]

        for (index, name) in invalidNames.enumerated() {
            let root = base.appendingPathComponent("invalid-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)

            #expect(throws: VMStoreError.invalidBundleName(name)) {
                try store.create(makeDefinition(name: name))
            }
            #expect(!exists(root), "root must not be created for name \(name)")
        }
    }

    @Test("a name of exactly 200 bytes is accepted")
    func createAcceptsNameOf200Bytes() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let name = String(repeating: "a", count: 200)

        let bundle = try store.create(makeDefinition(name: name))

        #expect(bundle.url.lastPathComponent == "\(name).intersectvm")
    }

    @Test("invalid relative disk paths are rejected and nothing is written")
    func createRejectsInvalidDiskPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = ["../x.img", "a/../../x.img", ""]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("invalid-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("a disk path of ./disk.img is accepted")
    func createAcceptsDotPrefixedDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let disk = DiskDefinition(path: "./disk.img", sizeGiB: 1)

        let bundle = try store.create(makeDefinition(disks: [disk]))

        #expect(exists(bundle.url.appendingPathComponent("./disk.img")))
        #expect(try fileSize(bundle.url.appendingPathComponent("disk.img")) == 1_073_741_824)
    }

    @Test("names containing control characters are rejected and nothing is written")
    func createRejectsControlCharactersInName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidNames = ["a\u{0}b", "a\nb", "a\u{7F}b"]

        for (index, name) in invalidNames.enumerated() {
            let root = base.appendingPathComponent("control-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)

            #expect(throws: VMStoreError.invalidBundleName(name)) {
                try store.create(makeDefinition(name: name))
            }
            #expect(!exists(root), "root must not be created for name \(name.unicodeScalars)")
        }
    }

    @Test("disk paths containing control characters are rejected and nothing is written")
    func createRejectsControlCharactersInDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = ["a\u{0}b.img", "a\nb.img"]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("control-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path.unicodeScalars)")
        }
    }

    @Test("disk paths that normalise to nothing are rejected and nothing is written")
    func createRejectsDiskPathThatNormalisesToEmpty() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = [".", "./."]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("empty-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("a trailing slash disk path is rejected and nothing is written")
    func createRejectsTrailingSlashDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let definition = makeDefinition(disks: [DiskDefinition(path: "disks/", sizeGiB: 1)])

        #expect(throws: VMStoreError.invalidDiskPath("disks/")) {
            try store.create(definition)
        }
        #expect(!exists(root))
    }

    @Test("a disk path that normalises to vm.json is rejected and nothing is written")
    func createRejectsOverwritingDefinitionFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = ["vm.json", "./vm.json"]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("definition-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("disk paths that normalise to reserved names are rejected and nothing is written")
    func createRejectsReservedDiskPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = [
            "vm.json",
            "machine-id",
            "./machine-id",
            "efi-vars.fd",
            "./efi-vars.fd"
        ]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("reserved-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("disk paths whose first element is snapshots are rejected and nothing is written")
    func createRejectsDiskPathsInsideSnapshots() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = [
            "snapshots/a.img",
            "./snapshots/x/y.img"
        ]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("snapshots-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("disk paths whose first element is qemu are rejected and nothing is written")
    func createRejectsDiskPathsInsideQEMU() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let invalidPaths = [
            "qemu/a.img",
            "./qemu/x/y.img"
        ]

        for (index, path) in invalidPaths.enumerated() {
            let root = base.appendingPathComponent("qemu-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            #expect(throws: VMStoreError.invalidDiskPath(path)) {
                try store.create(definition)
            }
            #expect(!exists(root), "root must not be created for disk path \(path)")
        }
    }

    @Test("disk paths that merely resemble the qemu directory are accepted")
    func createAcceptsQEMULookalikeDiskPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let acceptedPaths = ["qemu.img", "a/qemu/b.img"]

        for (index, path) in acceptedPaths.enumerated() {
            let root = base.appendingPathComponent("qemu-lookalike-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            let bundle = try store.create(definition)

            let diskURL = bundle.url.appendingPathComponent(path)
            #expect(exists(diskURL), "disk \(path) must be created")
            #expect(try fileSize(diskURL) == 1_073_741_824)
        }
    }

    @Test("disk paths that merely resemble reserved names are accepted")
    func createAcceptsReservedLookalikeDiskPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let acceptedPaths = ["snapshot.img", "a/snapshots/b.img"]

        for (index, path) in acceptedPaths.enumerated() {
            let root = base.appendingPathComponent("lookalike-\(index)/root", isDirectory: true)
            let store = VMStore(rootDirectory: root)
            let definition = makeDefinition(disks: [DiskDefinition(path: path, sizeGiB: 1)])

            let bundle = try store.create(definition)

            let diskURL = bundle.url.appendingPathComponent(path)
            #expect(exists(diskURL), "disk \(path) must be created")
            #expect(try fileSize(diskURL) == 1_073_741_824)
        }
    }

    @Test("duplicate disk paths are reported at the second path")
    func createRejectsDuplicateNormalisedDiskPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let definition = makeDefinition(disks: [
            DiskDefinition(path: "a.img", sizeGiB: 1),
            DiskDefinition(path: "./a.img", sizeGiB: 1)
        ])

        #expect(throws: VMStoreError.invalidDiskPath("./a.img")) {
            try store.create(definition)
        }
        #expect(!exists(root))
    }

    @Test("a disk path with empty and dot elements is normalised into the bundle")
    func createNormalisesDiskPathElements() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let definition = makeDefinition(disks: [DiskDefinition(path: "./a//b.img", sizeGiB: 1)])

        let bundle = try store.create(definition)

        let diskURL = bundle.url.appendingPathComponent("a/b.img")
        #expect(exists(diskURL))
        #expect(try fileSize(diskURL) == 1_073_741_824)
    }

    @Test("the first invalid disk path is the one reported")
    func createReportsFirstInvalidDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let definition = makeDefinition(disks: [
            DiskDefinition(path: "good.img", sizeGiB: 1),
            DiskDefinition(path: "first/bad/", sizeGiB: 1),
            DiskDefinition(path: "../second/bad.img", sizeGiB: 1)
        ])

        #expect(throws: VMStoreError.invalidDiskPath("first/bad/")) {
            try store.create(definition)
        }
        #expect(!exists(root))
    }

    @Test("a dangling symlink at the bundle path counts as an existing bundle")
    func createSeesDanglingSymlinkAsExisting() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        // 存在しない先を指すシンボリックリンク。辿らずに「ある」とみなす。
        let linkURL = root.appendingPathComponent("win11.intersectvm", isDirectory: true)
        let missingTarget = base.appendingPathComponent("missing-target", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: missingTarget)

        #expect(throws: VMStoreError.alreadyExists("win11")) {
            try store.create(makeDefinition())
        }
        // fileExists follows symlinks, so check the link itself.
        #expect((try? FileManager.default.attributesOfItem(atPath: linkURL.path)) != nil)
    }

    @Test("a failure while creating a disk rolls the bundle back and rethrows the disk error")
    func createRollsBackOnDiskFailure() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        // "a.img" が先にファイルとして作られるので、"a.img/inner.img" の親はディレクトリになれない。
        let definition = makeDefinition(disks: [
            DiskDefinition(path: "a.img", sizeGiB: 1),
            DiskDefinition(path: "a.img/inner.img", sizeGiB: 1)
        ])

        var thrown: (any Error)?
        do {
            _ = try store.create(definition)
        } catch {
            thrown = error
        }

        let error = try #require(thrown)
        #expect(!(error is VMStoreError), "the error must be the underlying file-system failure")
        #expect(!(error is VMDefinitionError), "the error must be the underlying file-system failure")

        let bundleURL = root.appendingPathComponent("win11.intersectvm", isDirectory: true)
        #expect(!exists(bundleURL), "the partially created bundle must be removed")
    }
}

// MARK: - create checks in order

@Suite("VMStore create validation order")
struct VMStoreCreateOrderTests {

    @Test("validation runs before the bundle name check")
    func validationBeforeName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try store.create(makeDefinition(name: " win11", cpuCount: 0))
        }
        #expect(!exists(root))
    }

    @Test("the bundle name is checked before the disk paths")
    func nameBeforeDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let definition = makeDefinition(
            name: "win/11",
            disks: [DiskDefinition(path: "../x.img", sizeGiB: 1)]
        )

        #expect(throws: VMStoreError.invalidBundleName("win/11")) {
            try store.create(definition)
        }
        #expect(!exists(root))
    }

    @Test("disk paths are checked before the existing-bundle check")
    func diskPathBeforeExisting() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        let conflicting = makeDefinition(disks: [DiskDefinition(path: "../x.img", sizeGiB: 1)])
        #expect(throws: VMStoreError.invalidDiskPath("../x.img")) {
            try store.create(conflicting)
        }
    }

    @Test("validation runs before the existing-bundle check")
    func validationBeforeExisting() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try store.create(makeDefinition(cpuCount: 0))
        }
    }
}

// MARK: - load

@Suite("VMStore load")
struct VMStoreLoadTests {

    @Test("load returns the same bundle create returned")
    func loadReturnsCreatedBundle() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let created = try store.create(makeDefinition())

        let loaded = try store.load(named: "win11")

        #expect(loaded == created)
        #expect(loaded.definition == created.definition)
    }

    @Test("load of an unknown name throws notFound")
    func loadUnknownNameThrowsNotFound() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        #expect(throws: VMStoreError.notFound("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("load rejects a name that escapes the root without touching the file system")
    func loadRejectsTraversingName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        // root の兄弟ディレクトリに、名前経由で届きうるバンドルを置いておく。
        let sibling = base.appendingPathComponent("x.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try makeDefinition(name: "x").encoded().write(to: sibling.appendingPathComponent("vm.json"))

        #expect(throws: VMStoreError.invalidBundleName("../x")) {
            try store.load(named: "../x")
        }
        #expect(exists(sibling))
    }

    @Test("load reports an inconsistent bundle when vm.json names another VM")
    func loadRejectsRenamedDefinition() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        try writeDefinition(makeDefinition(name: "other"), to: bundle)

        #expect(throws: VMStoreError.inconsistentBundle("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("load reports an inconsistent bundle when a disk path escapes the bundle")
    func loadRejectsEscapingDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        let tampered = makeDefinition(disks: [DiskDefinition(path: "../outside.img", sizeGiB: 1)])
        try writeDefinition(tampered, to: bundle)

        #expect(throws: VMStoreError.inconsistentBundle("win11")) {
            try store.load(named: "win11")
        }
        #expect(!exists(base.appendingPathComponent("outside.img")))
    }

    @Test("load reports an inconsistent bundle when a disk path points into qemu")
    func loadRejectsQEMUDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        let tampered = makeDefinition(disks: [DiskDefinition(path: "qemu/a.img", sizeGiB: 1)])
        try writeDefinition(tampered, to: bundle)

        #expect(throws: VMStoreError.inconsistentBundle("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("load reports an inconsistent bundle when the definition name breaks the name rules")
    func loadRejectsInvalidDefinitionName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        // "a/b" は validate() は通るが名前規則に違反する。
        try writeDefinition(makeDefinition(name: "a/b"), to: bundle)

        #expect(throws: VMStoreError.inconsistentBundle("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("load reports an inconsistent bundle when the directory and definition names differ")
    func loadRejectsMismatchedDirectoryName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        try FileManager.default.moveItem(
            at: root.appendingPathComponent("win11.intersectvm", isDirectory: true),
            to: root.appendingPathComponent("w11.intersectvm", isDirectory: true)
        )

        #expect(throws: VMStoreError.inconsistentBundle("w11")) {
            try store.load(named: "w11")
        }
    }
}

// MARK: - list

@Suite("VMStore list")
struct VMStoreListTests {

    @Test("a missing root directory lists as empty")
    func listMissingRootIsEmpty() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        let listing = try store.list()

        #expect(listing.bundles.isEmpty)
        #expect(listing.brokenBundleURLs.isEmpty)
    }

    @Test("bundles are ordered by name and other entries are ignored")
    func listOrdersByNameAndIgnoresOthers() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        _ = try store.create(makeDefinition(name: "beta"))
        _ = try store.create(makeDefinition(name: "alpha"))
        _ = try store.create(makeDefinition(name: "gamma"))

        // 無視されるべきもの。
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("notes", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("hello".utf8).write(to: root.appendingPathComponent("plain.txt"))
        try Data("hello".utf8).write(to: root.appendingPathComponent("file.intersectvm"))

        let listing = try store.list()

        #expect(listing.bundles.map(\.definition.name) == ["alpha", "beta", "gamma"])
        #expect(listing.brokenBundleURLs.isEmpty)
    }

    @Test("bundles without vm.json or with broken JSON are reported as broken")
    func listReportsBrokenBundles() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        _ = try store.create(makeDefinition(name: "healthy"))

        // vm.json が無いバンドル。
        let missingJSON = root.appendingPathComponent("broken-alpha.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: missingJSON, withIntermediateDirectories: true)

        // 中身が壊れた JSON のバンドル。
        let corruptJSON = root.appendingPathComponent("broken-zeta.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptJSON, withIntermediateDirectories: true)
        try Data("{ this is not json".utf8)
            .write(to: corruptJSON.appendingPathComponent("vm.json"))

        let listing = try store.list()

        #expect(listing.bundles.map(\.definition.name) == ["healthy"])
        #expect(listing.brokenBundleURLs.map(\.lastPathComponent)
            == ["broken-alpha.intersectvm", "broken-zeta.intersectvm"])
    }

    @Test("a bundle whose definition was tampered with is listed as broken")
    func listReportsInconsistentBundles() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        let renamedName = try store.create(makeDefinition(name: "renamed"))
        try writeDefinition(makeDefinition(name: "somebody-else"), to: renamedName)

        let escapingDisk = try store.create(makeDefinition(name: "escaping"))
        try writeDefinition(
            makeDefinition(name: "escaping", disks: [DiskDefinition(path: "../outside.img", sizeGiB: 1)]),
            to: escapingDisk
        )

        let invalidName = try store.create(makeDefinition(name: "invalid"))
        try writeDefinition(makeDefinition(name: "a/b"), to: invalidName)

        let listing = try store.list()

        #expect(listing.bundles.isEmpty)
        #expect(listing.brokenBundleURLs.map(\.lastPathComponent)
            == ["escaping.intersectvm", "invalid.intersectvm", "renamed.intersectvm"])
    }

    @Test("a bundle whose directory name differs from the definition name is listed as broken")
    func listReportsMismatchedDirectoryName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        let renamed = root.appendingPathComponent("w11.intersectvm", isDirectory: true)
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("win11.intersectvm", isDirectory: true),
            to: renamed
        )

        let listing = try store.list()

        #expect(listing.bundles.isEmpty)
        #expect(listing.brokenBundleURLs.map(\.lastPathComponent) == ["w11.intersectvm"])
    }

    @Test("a bundle whose vm.json fails validation is listed as broken")
    func listReportsFailedValidation() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        // cpuCount 0 は validate() に失敗する。
        try writeDefinition(makeDefinition(cpuCount: 0), to: bundle)

        let listing = try store.list()

        #expect(listing.bundles.isEmpty)
        #expect(listing.brokenBundleURLs.map(\.lastPathComponent) == ["win11.intersectvm"])
    }

    @Test("a dangling symlink is listed as broken and a link to a file is ignored")
    func listReportsDanglingSymlinkAndIgnoresFileLink() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        // リンク切れ。名前が .intersectvm で終わるので broken に入る。
        let dangling = root.appendingPathComponent("gone.intersectvm", isDirectory: true)
        let missingTarget = base.appendingPathComponent("missing-target", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missingTarget)

        // ファイルを指すリンク。ディレクトリではないので無視される。
        let fileTarget = base.appendingPathComponent("plain.txt")
        try Data("hello".utf8).write(to: fileTarget)
        let fileLink = root.appendingPathComponent("file.intersectvm", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: fileTarget)

        let listing = try store.list()

        #expect(listing.bundles.isEmpty)
        #expect(listing.brokenBundleURLs.map(\.lastPathComponent) == ["gone.intersectvm"])
    }

    @Test("a symlink named after its target's definition is listed as a bundle")
    func listFollowsSymlinkNamedAfterDefinition() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        // 実体は base/elsewhere にあり、リンク名は定義名に合わせる。
        let elsewhereRoot = base.appendingPathComponent("elsewhere", isDirectory: true)
        let elsewhereStore = VMStore(rootDirectory: elsewhereRoot)
        let realBundle = try elsewhereStore.create(makeDefinition())

        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("win11.intersectvm", isDirectory: true),
            withDestinationURL: realBundle.url
        )

        let listing = try store.list()

        #expect(listing.bundles.map(\.definition.name) == ["win11"])
        #expect(listing.brokenBundleURLs.isEmpty)
    }
}

// MARK: - delete

@Suite("VMStore delete")
struct VMStoreDeleteTests {

    @Test("permanent deletion removes the whole bundle")
    func permanentDeletionRemovesBundle() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        let bundle = try store.create(makeDefinition())

        try store.delete(named: "win11", mode: .permanent)

        #expect(!exists(bundle.url))
        #expect(exists(root))
        #expect(throws: VMStoreError.notFound("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("deleting an unknown name throws notFound")
    func deleteUnknownNameThrowsNotFound() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        #expect(throws: VMStoreError.notFound("win11")) {
            try store.delete(named: "win11", mode: .permanent)
        }
    }

    @Test("an absolute disk outside the bundle survives deletion")
    func deletionKeepsAbsoluteDisk() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)

        let external = base.appendingPathComponent("external/existing.img")
        try FileManager.default.createDirectory(
            at: external.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: external)

        let definition = makeDefinition(disks: [DiskDefinition(path: external.path, sizeGiB: 1)])
        let bundle = try store.create(definition)

        try store.delete(named: "win11", mode: .permanent)

        #expect(!exists(bundle.url))
        #expect(exists(external))
    }

    @Test("delete rejects a name that escapes the root and leaves the sibling bundle alone")
    func deleteRejectsTraversingName() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        // root の兄弟ディレクトリに、名前経由で届きうるバンドルを置いておく。
        let sibling = base.appendingPathComponent("x.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try makeDefinition(name: "x").encoded().write(to: sibling.appendingPathComponent("vm.json"))

        #expect(throws: VMStoreError.invalidBundleName("../x")) {
            try store.delete(named: "../x", mode: .permanent)
        }
        #expect(exists(sibling))
    }

    @Test("permanent deletion removes an inconsistent bundle without reading it")
    func deleteRemovesMismatchedBundle() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeDefinition())

        let renamed = root.appendingPathComponent("w11.intersectvm", isDirectory: true)
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("win11.intersectvm", isDirectory: true),
            to: renamed
        )

        try store.delete(named: "w11", mode: .permanent)

        #expect(!exists(renamed))
    }

    @Test("a dangling symlink can be deleted and the link itself disappears")
    func deleteRemovesDanglingSymlink() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        let linkURL = root.appendingPathComponent("gone.intersectvm", isDirectory: true)
        let missingTarget = base.appendingPathComponent("missing-target", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: missingTarget)

        try store.delete(named: "gone", mode: .permanent)

        // fileExists はリンクを辿るので、リンク自体は attributesOfItem で確かめる。
        #expect((try? FileManager.default.attributesOfItem(atPath: linkURL.path)) == nil)
    }

    @Test("deleting a symlink removes the link but keeps the bundle it points at")
    func deleteRemovesSymlinkButKeepsTarget() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = VMStore(rootDirectory: root)

        // 実体は base/elsewhere にある正常なバンドル。
        let elsewhereRoot = base.appendingPathComponent("elsewhere", isDirectory: true)
        let elsewhereStore = VMStore(rootDirectory: elsewhereRoot)
        let realBundle = try elsewhereStore.create(makeDefinition())

        let linkURL = root.appendingPathComponent("win11.intersectvm", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realBundle.url)

        try store.delete(named: "win11", mode: .permanent)

        #expect((try? FileManager.default.attributesOfItem(atPath: linkURL.path)) == nil)
        #expect(exists(realBundle.url))
        #expect(exists(realBundle.definitionURL))
    }
}
