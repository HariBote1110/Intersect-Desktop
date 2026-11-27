// On-disk store for VM bundles (`<name>.intersectvm` directories).

import Foundation

/// Collapses empty and `.` elements of a relative path (`./a//b.img` → `a/b.img`).
private func normalisedRelativeDiskPath(_ path: String) -> String {
    path
        .split(separator: "/", omittingEmptySubsequences: false)
        .filter { !$0.isEmpty && $0 != "." }
        .joined(separator: "/")
}

/// A VM bundle: a directory holding `vm.json` and its relative disks.
public struct VMBundle: Equatable, Sendable {
    public let url: URL
    public let definition: VMDefinition

    public init(url: URL, definition: VMDefinition) {
        self.url = url
        self.definition = definition
    }

    /// The location of `vm.json` inside the bundle.
    public var definitionURL: URL {
        url.appendingPathComponent("vm.json")
    }

    /// Resolves a disk path: absolute paths are used as-is, relative ones sit inside the bundle.
    public func diskURL(for disk: DiskDefinition) -> URL {
        if disk.path.hasPrefix("/") {
            return URL(fileURLWithPath: disk.path)
        }
        return url.appendingPathComponent(normalisedRelativeDiskPath(disk.path))
    }
}

/// Result of scanning the store: usable bundles and bundles that could not be read.
public struct VMListing: Equatable, Sendable {
    public var bundles: [VMBundle]
    public var brokenBundleURLs: [URL]

    public init(bundles: [VMBundle], brokenBundleURLs: [URL]) {
        self.bundles = bundles
        self.brokenBundleURLs = brokenBundleURLs
    }
}

/// How a bundle should be disposed of.
public enum VMDeletionMode: Sendable {
    case moveToTrash
    case permanent
}

public enum VMStoreError: Error, Equatable, Sendable {
    case alreadyExists(String)
    case notFound(String)
    case invalidBundleName(String)
    case invalidDiskPath(String)
    case inconsistentBundle(String)
    /// `update` may not change a VM's name, because the name fixes its bundle directory.
    case nameChangeNotAllowed
    /// `update` may not add, remove, reorder or re-path disks.
    case diskLayoutChangeNotAllowed
    /// `update` may not make a disk smaller than it is.
    case diskShrinkNotAllowed(path: String)
}

/// Manages VM bundles beneath a caller-supplied root directory.
public struct VMStore: Sendable {
    /// Maximum bundle name length in UTF-8 bytes.
    private static let maximumNameByteCount = 200

    /// Suffix identifying a bundle directory.
    private static let bundleSuffix = "intersectvm"

    /// Relative disk names the bundle reserves for its own files.
    private static let reservedDiskNames: Set<String> = ["vm.json", "machine-id", "efi-vars.fd"]

    public let rootDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    // MARK: - create

    public func create(_ definition: VMDefinition) throws -> VMBundle {
        // 1. Schema validation (its errors pass through untouched).
        try definition.validate()

        // 2. Bundle name.
        let name = definition.name
        guard Self.isValidBundleName(name) else {
            throw VMStoreError.invalidBundleName(name)
        }

        // 3. Relative disk paths (the first offender is reported).
        if let invalidPath = Self.firstInvalidRelativeDiskPath(in: definition.disks) {
            throw VMStoreError.invalidDiskPath(invalidPath)
        }

        let fileManager = FileManager.default
        let bundleURL = rootDirectory.appendingPathComponent(
            "\(name).\(Self.bundleSuffix)",
            isDirectory: true
        )

        // 4. Existing bundle. `attributesOfItem` does not follow symlinks, so a dangling
        //    link still counts as occupied.
        guard (try? fileManager.attributesOfItem(atPath: bundleURL.path)) == nil else {
            throw VMStoreError.alreadyExists(name)
        }

        // 5. Root and bundle directories.
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        let bundle = VMBundle(url: bundleURL, definition: definition)

        do {
            // 6. Definition document.
            try definition.encoded().write(to: bundle.definitionURL, options: .atomic)

            // 7. Sparse files for relative disks only.
            for disk in definition.disks where !disk.path.hasPrefix("/") {
                let diskURL = bundle.diskURL(for: disk)
                let parentURL = diskURL.deletingLastPathComponent()
                if !fileManager.fileExists(atPath: parentURL.path) {
                    try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
                }
                try Self.createSparseFile(at: diskURL, sizeGiB: disk.sizeGiB)
            }
        } catch {
            // 8. Roll the whole bundle back, then rethrow the original error.
            try? fileManager.removeItem(at: bundleURL)
            throw error
        }

        return bundle
    }

    // MARK: - load

    public func load(named name: String) throws -> VMBundle {
        guard Self.isValidBundleName(name) else {
            throw VMStoreError.invalidBundleName(name)
        }

        let bundleURL = self.bundleURL(named: name)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            throw VMStoreError.notFound(name)
        }

        let data = try Data(contentsOf: bundleURL.appendingPathComponent("vm.json"))
        let definition = try VMDefinition.decode(from: data)

        guard Self.isConsistent(definition: definition, directoryName: bundleURL.lastPathComponent) else {
            throw VMStoreError.inconsistentBundle(name)
        }

        return VMBundle(url: bundleURL, definition: definition)
    }

    // MARK: - list

    public func list() throws -> VMListing {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: rootDirectory.path) else {
            return VMListing(bundles: [], brokenBundleURLs: [])
        }

        let entries = try fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        )

        var bundles: [VMBundle] = []
        var brokenBundleURLs: [URL] = []

        for entry in entries where entry.pathExtension == Self.bundleSuffix {
            // Directory symlinks are followed for the directory test, but the bundle keeps
            // the entry URL (the link itself).
            let resolved = entry.resolvingSymlinksInPath()
            let isDirectory = (try? resolved.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDirectory else {
                // A dangling symlink is reported; a link to a file (or a plain file) is ignored.
                let attributes = try? fileManager.attributesOfItem(atPath: entry.path)
                let isSymlink = (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
                if isSymlink, !fileManager.fileExists(atPath: entry.path) {
                    brokenBundleURLs.append(entry)
                }
                continue
            }

            let definitionURL = entry.appendingPathComponent("vm.json")
            if let data = try? Data(contentsOf: definitionURL),
               let definition = try? VMDefinition.decode(from: data),
               Self.isConsistent(definition: definition, directoryName: entry.lastPathComponent) {
                bundles.append(VMBundle(url: entry, definition: definition))
            } else {
                brokenBundleURLs.append(entry)
            }
        }

        bundles.sort { $0.definition.name < $1.definition.name }
        brokenBundleURLs.sort { $0.lastPathComponent < $1.lastPathComponent }

        return VMListing(bundles: bundles, brokenBundleURLs: brokenBundleURLs)
    }

    // MARK: - delete

    public func delete(named name: String, mode: VMDeletionMode) throws {
        guard Self.isValidBundleName(name) else {
            throw VMStoreError.invalidBundleName(name)
        }

        let fileManager = FileManager.default
        let bundleURL = self.bundleURL(named: name)
        // `attributesOfItem` does not follow symlinks: a dangling link still counts as
        // present and can be removed (the link itself, never its target).
        guard (try? fileManager.attributesOfItem(atPath: bundleURL.path)) != nil else {
            throw VMStoreError.notFound(name)
        }

        switch mode {
        case .moveToTrash:
            try fileManager.trashItem(at: bundleURL, resultingItemURL: nil)
        case .permanent:
            try fileManager.removeItem(at: bundleURL)
        }
    }

    // MARK: - update

    /// Applies `change` to a stored VM's definition and writes `vm.json` atomically.
    ///
    /// Rules: the name stays the same; the disks keep their count, order and paths; a disk may
    /// only grow. The result must pass `validate()`, otherwise nothing is written. A grown disk
    /// file that is a regular file smaller than the new size is extended sparsely (no data is
    /// written); a missing file is left alone.
    ///
    /// The store cannot tell whether the VM is running. The caller must make sure it is stopped.
    @discardableResult
    public func update(named name: String, _ change: (inout VMDefinition) throws -> Void) throws -> VMBundle {
        let bundle = try load(named: name)
        let current = bundle.definition

        var updated = current
        try change(&updated)

        guard updated.name == current.name else {
            throw VMStoreError.nameChangeNotAllowed
        }
        try updated.validate()

        guard updated.disks.count == current.disks.count,
              zip(updated.disks, current.disks).allSatisfy({ $0.path == $1.path }) else {
            throw VMStoreError.diskLayoutChangeNotAllowed
        }
        for (old, new) in zip(current.disks, updated.disks) where new.sizeGiB < old.sizeGiB {
            throw VMStoreError.diskShrinkNotAllowed(path: new.path)
        }

        for (old, new) in zip(current.disks, updated.disks) where new.sizeGiB > old.sizeGiB {
            try Self.growDiskFile(at: bundle.diskURL(for: new), toGiB: new.sizeGiB)
        }

        try updated.encoded().write(to: bundle.definitionURL, options: .atomic)
        return VMBundle(url: bundle.url, definition: updated)
    }

    // MARK: - Helpers

    private func bundleURL(named name: String) -> URL {
        rootDirectory.appendingPathComponent(
            "\(name).\(Self.bundleSuffix)",
            isDirectory: true
        )
    }

    /// A name is valid when it is already trimmed, has no separators, does not start with
    /// a dot, fits within the byte limit, and has no control characters.
    private static func isValidBundleName(_ name: String) -> Bool {
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard !name.contains("/"), !name.contains(":") else { return false }
        guard !name.hasPrefix(".") else { return false }
        guard name.utf8.count <= maximumNameByteCount else { return false }
        return !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// Returns the first relative disk path that breaks the rules, or `nil` when all are fine.
    ///
    /// Absolute paths are skipped; they are references to images outside the bundle.
    static func firstInvalidRelativeDiskPath(in disks: [DiskDefinition]) -> String? {
        var seen: Set<String> = []

        for disk in disks where !disk.path.hasPrefix("/") {
            let path = disk.path
            if path.isEmpty { return path }
            if path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return path }
            if path.hasSuffix("/") { return path }
            if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") { return path }

            let normalised = normalisedRelativeDiskPath(path)
            if normalised.isEmpty { return path }
            if reservedDiskNames.contains(normalised) { return path }
            // The snapshot store and the QEMU layer own these directories, so a disk must not
            // sit inside them.
            let firstElement = normalised.split(separator: "/").first
            if firstElement == "snapshots" || firstElement == "qemu" { return path }
            if !seen.insert(normalised).inserted { return path }
        }

        return nil
    }

    /// A bundle is consistent when its stored definition names the directory it sits in and
    /// every relative disk stays inside it.
    private static func isConsistent(definition: VMDefinition, directoryName: String) -> Bool {
        guard isValidBundleName(definition.name) else { return false }
        guard directoryName == "\(definition.name).\(bundleSuffix)" else { return false }
        guard firstInvalidRelativeDiskPath(in: definition.disks) == nil else { return false }
        return true
    }

    /// Extends a regular disk file (links followed) sparsely to `sizeGiB` when it is smaller.
    /// Missing files and non-regular files are left alone.
    private static func growDiskFile(at url: URL, toGiB sizeGiB: Int) throws {
        let target = url.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: target.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let currentSize = (attributes[.size] as? NSNumber)?.uint64Value else {
            return
        }

        let wantedSize = UInt64(sizeGiB) * 1024 * 1024 * 1024
        guard currentSize < wantedSize else { return }

        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.truncate(atOffset: wantedSize)
    }

    /// Creates an empty file and extends it sparsely to the requested logical size.
    private static func createSparseFile(at url: URL, sizeGiB: Int) throws {
        let fileManager = FileManager.default
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }

        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(sizeGiB) * 1024 * 1024 * 1024)
    }
}
