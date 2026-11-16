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
}
