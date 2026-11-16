// Disk snapshots for VM bundles, taken as APFS clones (`clonefile(2)`).

import Darwin
import Foundation

/// Collapses empty and `.` elements of a relative path (`./a//b.img` → `a/b.img`).
private func normalisedSnapshotPath(_ path: String) -> String {
    path
        .split(separator: "/", omittingEmptySubsequences: false)
        .filter { !$0.isEmpty && $0 != "." }
        .joined(separator: "/")
}

/// A point-in-time copy of a bundle's disks and definition.
public struct VMSnapshot: Codable, Equatable, Sendable {
    /// Lowercased UUID string.
    public var id: String
    public var name: String
    public var createdAt: Date
    public var definition: VMDefinition

    public init(id: String, name: String, createdAt: Date, definition: VMDefinition) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.definition = definition
    }
}

public enum VMSnapshotError: Error, Equatable, Sendable {
    case invalidSnapshotName(String)
    case snapshotNotFound(String)
    case externalDiskNotSupported(String)
    case cloneFailed(path: String, errno: Int32)
    case invalidDiskPath(String)
    case snapshotAlreadyExists(String)
}

/// Creates, lists, restores and deletes bundling snapshots.
///
/// The caller is responsible for stopping the VM first; this type never inspects the
/// running state.
public struct VMSnapshotManager: Sendable {
    /// Maximum snapshot name length in UTF-8 bytes.
    private static let maximumNameByteCount = 100

    private static let snapshotFileName = "snapshot.json"

    public let bundle: VMBundle

    public init(bundle: VMBundle) {
        self.bundle = bundle
    }

    // MARK: - create

    public func create(name: String, date: Date = Date(), id: UUID = UUID()) throws -> VMSnapshot {
        // 1. Name check: nothing is written for an invalid name.
        guard Self.isValidName(name) else {
            throw VMSnapshotError.invalidSnapshotName(name)
        }

        // 2. External disks cannot be cloned inside the bundle.
        if let external = bundle.definition.disks.first(where: { $0.path.hasPrefix("/") }) {
            throw VMSnapshotError.externalDiskNotSupported(external.path)
        }

        // 3. Relative disk paths follow the store's rules, so a snapshot can never
        //    write outside the bundle.
        if let invalidPath = VMStore.firstInvalidRelativeDiskPath(in: bundle.definition.disks) {
            throw VMSnapshotError.invalidDiskPath(invalidPath)
        }

        let identifier = id.uuidString.lowercased()
        let directory = snapshotDirectory(id: identifier)
        let fileManager = FileManager.default

        // 4. Anything already at the id blocks the snapshot. `attributesOfItem` does not
        //    follow symlinks, so a dangling link still counts as occupied.
        guard (try? fileManager.attributesOfItem(atPath: directory.path)) == nil else {
            throw VMSnapshotError.snapshotAlreadyExists(identifier)
        }

        let snapshot = VMSnapshot(
            id: identifier,
            name: name,
            // Second precision, so the value read back matches the returned one.
            createdAt: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)),
            definition: bundle.definition
        )

        do {
            // 5. Snapshot directory and one clone per relative disk.
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            for disk in bundle.definition.disks {
                let relativePath = normalisedSnapshotPath(disk.path)
                let destination = directory.appendingPathComponent(relativePath)
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Self.clone(
                    from: bundle.diskURL(for: disk),
                    to: destination,
                    relativePath: relativePath
                )
            }

            // 6. Metadata document, written atomically so a crash cannot truncate it.
            try Self.encode(snapshot).write(
                to: directory.appendingPathComponent(Self.snapshotFileName),
                options: .atomic
            )
        } catch {
            // 7. Roll the partially created snapshot back, then rethrow.
            try? fileManager.removeItem(at: directory)
            throw error
        }

        return snapshot
    }

    // MARK: - list

    public func list() throws -> [VMSnapshot] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: snapshotsURL.path) else {
            return []
        }

        let entries = try fileManager.contentsOfDirectory(
            at: snapshotsURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        )

        var snapshots: [VMSnapshot] = []
        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                continue
            }
            guard let data = try? Data(contentsOf: entry.appendingPathComponent(Self.snapshotFileName)),
                  let snapshot = try? Self.decode(data) else {
                continue
            }
            snapshots.append(snapshot)
        }

        snapshots.sort { lhs, rhs in
            lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt < rhs.createdAt
        }
        return snapshots
    }

    // MARK: - restore

    public func restore(id: String) throws {
        try Self.validate(id: id)
        let directory = snapshotDirectory(id: id)
        let metadataURL = directory.appendingPathComponent(Self.snapshotFileName)
        guard let data = try? Data(contentsOf: metadataURL) else {
            throw VMSnapshotError.snapshotNotFound(id)
        }

        // A document that exists but cannot be read is a real failure, not a missing
        // snapshot: its error passes through untouched.
        let snapshot = try Self.decode(data)
        if let invalidPath = VMStore.firstInvalidRelativeDiskPath(in: snapshot.definition.disks) {
            throw VMSnapshotError.invalidDiskPath(invalidPath)
        }

        let fileManager = FileManager.default

        for disk in snapshot.definition.disks where !disk.path.hasPrefix("/") {
            let relativePath = normalisedSnapshotPath(disk.path)
            let source = directory.appendingPathComponent(relativePath)
            let destination = bundle.url.appendingPathComponent(relativePath)
            let parent = destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

            let temporary = parent.appendingPathComponent(".\(destination.lastPathComponent).restoring")
            try Self.clone(from: source, to: temporary, relativePath: relativePath)

            let status = rename(temporary.path, destination.path)
            guard status == 0 else {
                let code = errno
                try? fileManager.removeItem(at: temporary)
                throw VMSnapshotError.cloneFailed(path: relativePath, errno: code)
            }
        }

        try snapshot.definition.encoded().write(to: bundle.definitionURL, options: .atomic)
    }

    // MARK: - delete

    public func delete(id: String) throws {
        try Self.validate(id: id)
        let directory = snapshotDirectory(id: id)
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else {
            throw VMSnapshotError.snapshotNotFound(id)
        }
        try fileManager.removeItem(at: directory)
    }

    // MARK: - Helpers

    private var snapshotsURL: URL {
        bundle.url.appendingPathComponent("snapshots", isDirectory: true)
    }

    private func snapshotDirectory(id: String) -> URL {
        snapshotsURL.appendingPathComponent(id, isDirectory: true)
    }

    /// A name is valid when it is not blank, fits the byte limit and has no control characters.
    private static func isValidName(_ name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard name.utf8.count <= maximumNameByteCount else { return false }
        return !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// An id is usable when it is a UUID and already in the canonical lowercased form,
    /// so it cannot name a directory outside the snapshot store.
    private static func validate(id: String) throws {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else {
            throw VMSnapshotError.snapshotNotFound(id)
        }
    }

    private static func clone(from source: URL, to destination: URL, relativePath: String) throws {
        let status = clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW))
        guard status == 0 else {
            let code = errno
            throw VMSnapshotError.cloneFailed(path: relativePath, errno: code)
        }
    }

    private static func encode(_ snapshot: VMSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot)
    }

    private static func decode(_ data: Data) throws -> VMSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VMSnapshot.self, from: data)
    }
}
