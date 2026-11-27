import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("VMStoreUpdateTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func makeDefinition(
    name: String = "win11",
    cpuCount: Int = 4,
    memoryMiB: Int = 8192,
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 4)]
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks
    )
}

/// The logical size of a file in bytes.
private func logicalSize(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.size] as? NSNumber)?.intValue ?? -1
}

/// The bytes the file actually occupies on disk.
private func allocatedSize(_ url: URL) throws -> Int {
    let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
    return values.totalFileAllocatedSize ?? -1
}

// MARK: - update

@Suite("VMStore update")
struct VMStoreUpdateTests {

    @Test("update persists CPU and memory changes and returns the new bundle")
    func updatePersistsCPUAndMemory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        _ = try store.create(makeDefinition())

        let updated = try store.update(named: "win11") { definition in
            definition.cpuCount = 6
            definition.memoryMiB = 12288
        }

        #expect(updated.definition.cpuCount == 6)
        #expect(updated.definition.memoryMiB == 12288)
        let reloaded = try store.load(named: "win11")
        #expect(reloaded.definition == updated.definition)
    }

    @Test("update refuses a rename and leaves vm.json unchanged")
    func updateRefusesRename() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        _ = try store.create(makeDefinition())

        #expect(throws: VMStoreError.nameChangeNotAllowed) {
            try store.update(named: "win11") { $0.name = "renamed" }
        }
        #expect(try store.load(named: "win11").definition.name == "win11")
    }

    @Test("update refuses a disk shrink and leaves vm.json unchanged")
    func updateRefusesShrink() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        _ = try store.create(makeDefinition())

        #expect(throws: VMStoreError.diskShrinkNotAllowed(path: "disk.img")) {
            try store.update(named: "win11") { $0.disks[0].sizeGiB = 3 }
        }
        #expect(try store.load(named: "win11").definition.disks[0].sizeGiB == 4)
    }

    @Test("update refuses changing the disk count or paths")
    func updateRefusesDiskLayoutChange() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        _ = try store.create(makeDefinition())

        #expect(throws: VMStoreError.diskLayoutChangeNotAllowed) {
            try store.update(named: "win11") { $0.disks[0].path = "other.img" }
        }
        #expect(throws: VMStoreError.diskLayoutChangeNotAllowed) {
            try store.update(named: "win11") {
                $0.disks.append(DiskDefinition(path: "second.img", sizeGiB: 4))
            }
        }
        #expect(try store.load(named: "win11").definition.disks == [DiskDefinition(path: "disk.img", sizeGiB: 4)])
    }

    @Test("growing a disk extends its file sparsely")
    func growExtendsSparseFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeDefinition())
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])

        _ = try store.update(named: "win11") { $0.disks[0].sizeGiB = 8 }

        #expect(try logicalSize(diskURL) == 8 * 1024 * 1024 * 1024)
        #expect(try allocatedSize(diskURL) < 1024 * 1024)
        #expect(try store.load(named: "win11").definition.disks[0].sizeGiB == 8)
    }

    @Test("a validation failure leaves vm.json and the disk file unchanged")
    func validationFailureChangesNothing() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        let bundle = try store.create(makeDefinition())
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])

        #expect(throws: VMDefinitionError.insufficientMemory(512)) {
            try store.update(named: "win11") { definition in
                definition.memoryMiB = 512
                definition.disks[0].sizeGiB = 8
            }
        }

        let reloaded = try store.load(named: "win11")
        #expect(reloaded.definition.memoryMiB == 8192)
        #expect(reloaded.definition.disks[0].sizeGiB == 4)
        #expect(try logicalSize(diskURL) == 4 * 1024 * 1024 * 1024)
    }

    @Test("update of a missing VM throws notFound")
    func updateMissingVM() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))

        #expect(throws: VMStoreError.notFound("ghost")) {
            try store.update(named: "ghost") { $0.cpuCount = 2 }
        }
    }

    @Test("update stores a display size and a later load returns it")
    func updateStoresDisplay() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
        _ = try store.create(makeDefinition())

        _ = try store.update(named: "win11") { $0.display = DisplayDefinition(width: 2560, height: 1440) }

        #expect(try store.load(named: "win11").definition.display == DisplayDefinition(width: 2560, height: 1440))
    }
}
