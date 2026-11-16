import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

/// Creates a temporary directory used as the store root's parent.
private func makeSnapshotBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("VMSnapshotManagerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func snapshotExists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func makeSnapshotDefinition(
    name: String = "win11",
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 1)]
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: disks
    )
}

/// Overwrites the first bytes of a disk without touching its (sparse) length.
private func writeHeader(_ bytes: [UInt8], to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data(bytes))
}

private func readHeader(_ count: Int, from url: URL) throws -> [UInt8] {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: count) ?? Data()
    return [UInt8](data)
}

private func snapshotJSONURL(_ bundle: VMBundle, id: String) -> URL {
    bundle.url
        .appendingPathComponent("snapshots", isDirectory: true)
        .appendingPathComponent(id, isDirectory: true)
        .appendingPathComponent("snapshot.json")
}

private func snapshotsDirectory(_ bundle: VMBundle) -> URL {
    bundle.url.appendingPathComponent("snapshots", isDirectory: true)
}

// MARK: - create

@Suite("VMSnapshotManager create")
struct VMSnapshotCreateTests {

    @Test("create writes snapshot.json and a cloned disk under snapshots/<id>/")
    func createWritesSnapshotDirectory() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let uuid = try #require(UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789"))
        let id = uuid.uuidString.lowercased()

        let snapshot = try manager.create(name: "作業前", id: uuid)

        #expect(snapshot.id == id)
        #expect(snapshot.name == "作業前")
        #expect(snapshot.definition == bundle.definition)

        let directory = snapshotsDirectory(bundle).appendingPathComponent(id, isDirectory: true)
        #expect(snapshotExists(directory))
        #expect(snapshotExists(directory.appendingPathComponent("snapshot.json")))
        #expect(snapshotExists(directory.appendingPathComponent("disk.img")))
    }

    @Test("the snapshot id directory is the lowercased UUID string")
    func createUsesLowercasedID() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let uuid = try #require(UUID(uuidString: "0F0E0D0C-0B0A-0908-0706-050403020100"))

        let snapshot = try manager.create(name: "before", id: uuid)

        let expected = "0f0e0d0c-0b0a-0908-0706-050403020100"
        #expect(snapshot.id == expected)
        #expect(snapshotExists(snapshotsDirectory(bundle).appendingPathComponent(expected)))
    }

    @Test("createdAt is truncated to whole seconds and matches the value read back")
    func createTruncatesCreatedAt() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let date = Date(timeIntervalSince1970: 1_700_000_000.75)
        let truncated = Date(timeIntervalSince1970: 1_700_000_000)

        let snapshot = try manager.create(name: "whole seconds", date: date)

        #expect(snapshot.createdAt == truncated)
        #expect(try manager.list().first?.createdAt == truncated)
    }

    @Test("snapshot.json is pretty-printed, key-sorted and uses ISO 8601 in UTC")
    func createWritesSnapshotJSONFormat() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let snapshot = try manager.create(
            name: "format",
            date: Date(timeIntervalSince1970: 1_700_000_000.9)
        )

        let url = snapshotJSONURL(bundle, id: snapshot.id)
        let raw = try String(contentsOf: url, encoding: .utf8)

        // Pretty printed: one line per value, not a single line.
        #expect(raw.contains("\n"))

        // Keys are sorted: createdAt, definition, id, name.
        // `"name"` also occurs inside the encoded definition ("win11");
        // the top-level key is its last occurrence in the file.
        let indices: [String.Index] = [
            try #require(raw.range(of: "\"createdAt\"")).lowerBound,
            try #require(raw.range(of: "\"definition\"")).lowerBound,
            try #require(raw.range(of: "\"id\"")).lowerBound,
            try #require(raw.range(of: "\"name\"", options: .backwards)).lowerBound,
        ]
        #expect(indices == indices.sorted())

        // ISO 8601 in UTC, second precision, no fractional seconds.
        #expect(raw.contains("\"2023-11-14T22:13:20Z\""))
        #expect(!raw.contains("2023-11-14T22:13:20.9"))

        // The payload carries the id and the bundle definition.
        #expect(raw.contains("\"\(snapshot.id)\""))
        #expect(raw.contains("\"win11\""))
    }

    @Test("each snapshot carries the bundle definition and keeps it through a round trip")
    func createStoresBundleDefinition() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let first = try manager.create(name: "first", date: Date(timeIntervalSince1970: 1_000))
        let second = try manager.create(name: "second", date: Date(timeIntervalSince1970: 2_000))

        #expect(first.definition == bundle.definition)
        #expect(second.definition == bundle.definition)

        let listing = try manager.list()
        #expect(listing.map { $0.id } == [first.id, second.id])
        #expect(listing.map { $0.definition } == [bundle.definition, bundle.definition])
    }

    @Test("every relative disk is cloned into the same relative path, subdirectories included")
    func createClonesEveryRelativeDisk() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let definition = makeSnapshotDefinition(disks: [
            DiskDefinition(path: "disk.img", sizeGiB: 1),
            DiskDefinition(path: "data/a.img", sizeGiB: 1),
            DiskDefinition(path: "data/nested/b.img", sizeGiB: 1)
        ])
        let bundle = try store.create(definition)
        let manager = VMSnapshotManager(bundle: bundle)

        let snapshot = try manager.create(name: "multi")

        let directory = snapshotsDirectory(bundle).appendingPathComponent(snapshot.id, isDirectory: true)
        for path in ["disk.img", "data/a.img", "data/nested/b.img"] {
            #expect(snapshotExists(directory.appendingPathComponent(path)), "missing clone of \(path)")
        }
    }

    @Test("a clone is independent of later writes to the bundle disk")
    func createClonedDiskIsIndependent() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let diskURL = bundle.url.appendingPathComponent("disk.img")
        let original: [UInt8] = [0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48]
        try writeHeader(original, to: diskURL)

        let snapshot = try manager.create(name: "independent")

        try writeHeader([0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A], to: diskURL)

        let cloned = snapshotsDirectory(bundle)
            .appendingPathComponent(snapshot.id, isDirectory: true)
            .appendingPathComponent("disk.img")
        #expect(try readHeader(original.count, from: cloned) == original)
        #expect(try readHeader(original.count, from: diskURL) == [0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A])
    }

    @Test("a failed clone throws cloneFailed with the relative path and rolls back")
    func createReportsCloneFailure() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let uuid = try #require(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        let id = uuid.uuidString.lowercased()

        let directory = snapshotsDirectory(bundle).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Occupying the clone destination makes clonefile(2) fail with EEXIST.
        try Data([0x00]).write(to: directory.appendingPathComponent("disk.img"))

        #expect(throws: VMSnapshotError.cloneFailed(path: "disk.img", errno: EEXIST)) {
            try manager.create(name: "clash", id: uuid)
        }
        #expect(!snapshotExists(directory))
        #expect(try manager.list().isEmpty)
    }

    @Test("the same name may be used more than once")
    func createAllowsDuplicateNames() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let first = try manager.create(name: "作業前", date: Date(timeIntervalSince1970: 1_000))
        let second = try manager.create(name: "作業前", date: Date(timeIntervalSince1970: 2_000))

        #expect(first.id != second.id)
        #expect(try manager.list().map { $0.name } == ["作業前", "作業前"])
    }
}

// MARK: - create validation

@Suite("VMSnapshotManager create validation")
struct VMSnapshotCreateValidationTests {

    @Test("a blank or whitespace-only name is rejected")
    func createRejectsBlankNames() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        for name in ["", " ", "   ", "\n", "\t \n"] {
            #expect(throws: VMSnapshotError.invalidSnapshotName(name)) {
                try manager.create(name: name)
            }
        }
        #expect(!snapshotExists(snapshotsDirectory(bundle)))
    }

    @Test("a name longer than 100 UTF-8 bytes is rejected")
    func createRejectsTooLongNames() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let names = [
            String(repeating: "a", count: 101),
            String(repeating: "あ", count: 34)   // 102 bytes
        ]
        for name in names {
            #expect(throws: VMSnapshotError.invalidSnapshotName(name)) {
                try manager.create(name: name)
            }
        }
        #expect(!snapshotExists(snapshotsDirectory(bundle)))
    }

    @Test("a name of exactly 100 UTF-8 bytes is accepted")
    func createAcceptsNameOfExactly100Bytes() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let name = String(repeating: "a", count: 100)

        let snapshot = try manager.create(name: name)

        #expect(snapshot.name == name)
    }

    @Test("a name with surrounding whitespace is accepted")
    func createAcceptsSurroundingWhitespace() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let snapshot = try manager.create(name: "  作業前  ")

        #expect(snapshotExists(snapshotJSONURL(bundle, id: snapshot.id)))
    }

    @Test("a name containing control characters is rejected")
    func createRejectsControlCharacters() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        for name in ["a\u{0}b", "a\nb", "a\u{7F}b", "\u{1B}"] {
            #expect(throws: VMSnapshotError.invalidSnapshotName(name)) {
                try manager.create(name: name)
            }
        }
        #expect(!snapshotExists(snapshotsDirectory(bundle)))
    }

    @Test("the first absolute disk path is reported and nothing is written")
    func createRejectsAbsoluteDisk() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let first = base.appendingPathComponent("external/first.img")
        let second = base.appendingPathComponent("external/second.img")
        let definition = makeSnapshotDefinition(disks: [
            DiskDefinition(path: "disk.img", sizeGiB: 1),
            DiskDefinition(path: first.path, sizeGiB: 8),
            DiskDefinition(path: second.path, sizeGiB: 8)
        ])
        let bundle = try store.create(definition)
        let manager = VMSnapshotManager(bundle: bundle)

        #expect(throws: VMSnapshotError.externalDiskNotSupported(first.path)) {
            try manager.create(name: "external")
        }
        #expect(!snapshotExists(snapshotsDirectory(bundle)))
    }

    @Test("the name is checked before the absolute disk check")
    func createChecksNameBeforeAbsoluteDisk() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let external = base.appendingPathComponent("external/existing.img")
        let definition = makeSnapshotDefinition(disks: [
            DiskDefinition(path: external.path, sizeGiB: 8)
        ])
        let bundle = try store.create(definition)
        let manager = VMSnapshotManager(bundle: bundle)

        #expect(throws: VMSnapshotError.invalidSnapshotName(" ")) {
            try manager.create(name: " ")
        }
        #expect(!snapshotExists(snapshotsDirectory(bundle)))
    }

    @Test("a failure while writing snapshot.json rethrows the file-system error and rolls the snapshot directory back")
    func createRollsBackOnWriteFailure() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let uuid = try #require(UUID(uuidString: "22222222-2222-2222-2222-222222222222"))
        let id = uuid.uuidString.lowercased()

        // snapshot.json の場所をディレクトリにしておくと、書き込みだけが失敗する。
        let directory = snapshotsDirectory(bundle).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("snapshot.json", isDirectory: true),
            withIntermediateDirectories: true
        )

        var thrown: (any Error)?
        do {
            _ = try manager.create(name: "failing", id: uuid)
        } catch {
            thrown = error
        }

        let error = try #require(thrown)
        #expect(!(error is VMSnapshotError), "the error must be the underlying file-system failure")
        #expect(!snapshotExists(directory), "the partially created snapshot must be removed")
        #expect(try manager.list().isEmpty)
    }
}

// MARK: - list

@Suite("VMSnapshotManager list")
struct VMSnapshotListTests {

    @Test("a missing snapshots directory lists as empty")
    func listWithoutSnapshotsDirectoryIsEmpty() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        #expect(!snapshotExists(snapshotsDirectory(bundle)))
        #expect(try manager.list().isEmpty)
    }

    @Test("list returns what create returned, field for field")
    func listReturnsCreatedSnapshots() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let first = try manager.create(name: "one", date: Date(timeIntervalSince1970: 1_000.5))
        let second = try manager.create(name: "two", date: Date(timeIntervalSince1970: 2_000))

        let listing = try manager.list()

        #expect(listing == [first, second])
    }

    @Test("entries without a readable snapshot.json are skipped")
    func listSkipsUnreadableEntries() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let valid = try manager.create(name: "valid", date: Date(timeIntervalSince1970: 3_000))

        let snapshots = snapshotsDirectory(bundle)
        try FileManager.default.createDirectory(
            at: snapshots.appendingPathComponent("no-json", isDirectory: true),
            withIntermediateDirectories: true
        )

        let corrupt = snapshots.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: corrupt.appendingPathComponent("snapshot.json"))

        // A plain file directly under snapshots/ is not a snapshot directory.
        try Data("hello".utf8).write(to: snapshots.appendingPathComponent("notes.txt"))

        let listing = try manager.list()

        #expect(listing.map { $0.id } == [valid.id])
    }

    @Test("list is ordered by createdAt, then by id")
    func listOrdersByDateThenID() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let earlier = Date(timeIntervalSince1970: 5_000)
        let later = Date(timeIntervalSince1970: 9_000)

        let late = try manager.create(name: "late", date: later)
        let sameDayB = try manager.create(
            name: "tie-b",
            date: earlier,
            id: try #require(UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"))
        )
        let sameDayA = try manager.create(
            name: "tie-a",
            date: earlier,
            id: try #require(UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"))
        )

        #expect(try manager.list().map { $0.id } == [sameDayA.id, sameDayB.id, late.id])
    }
}

// MARK: - restore

@Suite("VMSnapshotManager restore")
struct VMSnapshotRestoreTests {

    @Test("restore puts the snapped disk bytes back")
    func restoreBringsBackDiskContents() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let diskURL = bundle.url.appendingPathComponent("disk.img")
        let original: [UInt8] = [0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48]
        try writeHeader(original, to: diskURL)

        let snapshot = try manager.create(name: "before edits")
        try writeHeader([0x58, 0x58, 0x58, 0x58, 0x58, 0x58, 0x58, 0x58], to: diskURL)

        try manager.restore(id: snapshot.id)

        #expect(try readHeader(original.count, from: diskURL) == original)
    }

    @Test("restore puts every snapped disk back, subdirectories included")
    func restoreBringsBackAllDisks() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let definition = makeSnapshotDefinition(disks: [
            DiskDefinition(path: "disk.img", sizeGiB: 1),
            DiskDefinition(path: "data/a.img", sizeGiB: 1)
        ])
        let bundle = try store.create(definition)
        let manager = VMSnapshotManager(bundle: bundle)
        let firstURL = bundle.url.appendingPathComponent("disk.img")
        let secondURL = bundle.url.appendingPathComponent("data/a.img")
        let original: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        try writeHeader(original, to: firstURL)
        try writeHeader(original, to: secondURL)

        let snapshot = try manager.create(name: "both")
        try writeHeader([9, 9, 9, 9, 9, 9, 9, 9], to: firstURL)
        try writeHeader([9, 9, 9, 9, 9, 9, 9, 9], to: secondURL)

        try manager.restore(id: snapshot.id)

        #expect(try readHeader(original.count, from: firstURL) == original)
        #expect(try readHeader(original.count, from: secondURL) == original)
        // No temporary clone is left behind.
        #expect(!snapshotExists(firstURL.deletingLastPathComponent().appendingPathComponent(".disk.img.restoring")))
    }

    @Test("restore recreates a disk that has been deleted, with its subdirectories")
    func restoreRecreatesMissingDisk() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let definition = makeSnapshotDefinition(disks: [
            DiskDefinition(path: "disks/a.img", sizeGiB: 1)
        ])
        let bundle = try store.create(definition)
        let manager = VMSnapshotManager(bundle: bundle)
        let diskURL = bundle.url.appendingPathComponent("disks/a.img")
        let original: [UInt8] = [0x0A, 0x0B, 0x0C, 0x0D]
        try writeHeader(original, to: diskURL)

        let snapshot = try manager.create(name: "before deletion")
        try FileManager.default.removeItem(at: bundle.url.appendingPathComponent("disks", isDirectory: true))

        try manager.restore(id: snapshot.id)

        #expect(snapshotExists(bundle.url.appendingPathComponent("disks", isDirectory: true)))
        #expect(try readHeader(original.count, from: diskURL) == original)
    }

    @Test("restore puts the snapped definition back into vm.json")
    func restoreBringsBackDefinition() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let snapshot = try manager.create(name: "before edits")

        let changed = VMDefinition(
            name: bundle.definition.name,
            guest: .windowsARM,
            cpuCount: 8,
            memoryMiB: 16_384,
            disks: bundle.definition.disks
        )
        try changed.encoded().write(to: bundle.definitionURL)
        #expect(try VMDefinition.decode(from: Data(contentsOf: bundle.definitionURL)) == changed)

        try manager.restore(id: snapshot.id)

        let restored = try VMDefinition.decode(from: Data(contentsOf: bundle.definitionURL))
        #expect(restored == bundle.definition)
        #expect(restored == snapshot.definition)
    }

    @Test("restore leaves a disk file that the snapshot does not know about")
    func restoreKeepsUnknownDiskFile() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let snapshot = try manager.create(name: "before extra disk")

        let extraURL = bundle.url.appendingPathComponent("extra.img")
        try Data("EXTRA".utf8).write(to: extraURL)
        let withExtra = makeSnapshotDefinition(disks: [
            DiskDefinition(path: "disk.img", sizeGiB: 1),
            DiskDefinition(path: "extra.img", sizeGiB: 1)
        ])
        try withExtra.encoded().write(to: bundle.definitionURL)

        try manager.restore(id: snapshot.id)

        #expect(snapshotExists(extraURL))
        #expect(try Data(contentsOf: extraURL) == Data("EXTRA".utf8))
    }

    @Test("the snapshot survives a restore, so it can be used again")
    func restoreKeepsTheSnapshot() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let diskURL = bundle.url.appendingPathComponent("disk.img")
        let original: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        try writeHeader(original, to: diskURL)

        let snapshot = try manager.create(name: "reusable")

        try writeHeader([0x01, 0x02, 0x03, 0x04], to: diskURL)
        try manager.restore(id: snapshot.id)
        #expect(try readHeader(original.count, from: diskURL) == original)

        try writeHeader([0x05, 0x06, 0x07, 0x08], to: diskURL)
        try manager.restore(id: snapshot.id)

        #expect(try readHeader(original.count, from: diskURL) == original)
        #expect(try manager.list() == [snapshot])
    }

    @Test("restore removes its temporary clone when the swap fails")
    func restoreCleansUpTemporaryFileOnFailure() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let diskURL = bundle.url.appendingPathComponent("disk.img")
        let snapshot = try manager.create(name: "before failure")

        // A non-empty directory in place of the disk makes the final swap fail,
        // after the temporary clone has already been made.
        try FileManager.default.removeItem(at: diskURL)
        try FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)
        try Data([0x00]).write(to: diskURL.appendingPathComponent("occupied"))

        let temporaryURL = bundle.url.appendingPathComponent(".disk.img.restoring")

        #expect(throws: (any Error).self) {
            try manager.restore(id: snapshot.id)
        }
        #expect(!snapshotExists(temporaryURL), "the temporary clone must be removed on failure")
    }

    @Test("restore of an unknown id throws snapshotNotFound")
    func restoreUnknownIDThrowsNotFound() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        _ = try manager.create(name: "existing")

        #expect(throws: VMSnapshotError.snapshotNotFound("does-not-exist")) {
            try manager.restore(id: "does-not-exist")
        }
    }

    @Test("restore of a snapshot directory without snapshot.json throws snapshotNotFound")
    func restoreSnapshotWithoutJSONThrowsNotFound() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let id = "11111111-1111-1111-1111-111111111111"
        try FileManager.default.createDirectory(
            at: snapshotsDirectory(bundle).appendingPathComponent(id, isDirectory: true),
            withIntermediateDirectories: true
        )

        #expect(throws: VMSnapshotError.snapshotNotFound(id)) {
            try manager.restore(id: id)
        }
    }
}

// MARK: - delete

@Suite("VMSnapshotManager delete")
struct VMSnapshotDeleteTests {

    @Test("delete removes the snapshot directory and leaves the rest alone")
    func deleteRemovesSnapshotDirectory() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let kept = try manager.create(name: "kept", date: Date(timeIntervalSince1970: 1_000))
        let removed = try manager.create(name: "removed", date: Date(timeIntervalSince1970: 2_000))

        try manager.delete(id: removed.id)

        #expect(!snapshotExists(snapshotsDirectory(bundle).appendingPathComponent(removed.id)))
        #expect(snapshotExists(snapshotsDirectory(bundle).appendingPathComponent(kept.id)))
        #expect(snapshotExists(snapshotsDirectory(bundle)))
        #expect(try manager.list().map { $0.id } == [kept.id])
    }

    @Test("delete can remove every snapshot, leaving an empty snapshots directory")
    func deleteAllSnapshots() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        let first = try manager.create(name: "one", date: Date(timeIntervalSince1970: 1_000))
        let second = try manager.create(name: "two", date: Date(timeIntervalSince1970: 2_000))

        try manager.delete(id: first.id)
        try manager.delete(id: second.id)

        #expect(!snapshotExists(snapshotsDirectory(bundle).appendingPathComponent(first.id)))
        #expect(!snapshotExists(snapshotsDirectory(bundle).appendingPathComponent(second.id)))
        #expect(try manager.list().isEmpty)
    }

    @Test("delete of an unknown id throws snapshotNotFound")
    func deleteUnknownIDThrowsNotFound() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)

        #expect(throws: VMSnapshotError.snapshotNotFound("missing-id")) {
            try manager.delete(id: "missing-id")
        }
    }

    @Test("deleting the same snapshot twice throws snapshotNotFound the second time")
    func deleteTwiceThrowsNotFound() throws {
        let base = try makeSnapshotBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeSnapshotDefinition())
        let manager = VMSnapshotManager(bundle: bundle)
        let snapshot = try manager.create(name: "once")

        try manager.delete(id: snapshot.id)

        #expect(throws: VMSnapshotError.snapshotNotFound(snapshot.id)) {
            try manager.delete(id: snapshot.id)
        }
    }
}
