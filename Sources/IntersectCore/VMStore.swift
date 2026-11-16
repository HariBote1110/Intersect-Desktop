// On-disk store for VM bundles (`<name>.intersectvm` directories).

import Foundation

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
        return url.appendingPathComponent(disk.path)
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
}

/// Manages VM bundles beneath a caller-supplied root directory.
public struct VMStore: Sendable {
    /// Maximum bundle name length in UTF-8 bytes.
    private static let maximumNameByteCount = 200

    /// Suffix identifying a bundle directory.
    private static let bundleSuffix = "intersectvm"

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

        // 3. Relative disk paths.
        let relativeDisks = definition.disks.filter { !$0.path.hasPrefix("/") }
        for disk in relativeDisks where !Self.isValidRelativeDiskPath(disk.path) {
            throw VMStoreError.invalidDiskPath(disk.path)
        }

        let fileManager = FileManager.default
        let bundleURL = rootDirectory.appendingPathComponent(
            "\(name).\(Self.bundleSuffix)",
            isDirectory: true
        )

        // 4. Existing bundle.
        guard !fileManager.fileExists(atPath: bundleURL.path) else {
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
            for disk in relativeDisks {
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
        let bundleURL = self.bundleURL(named: name)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            throw VMStoreError.notFound(name)
        }

        let data = try Data(contentsOf: bundleURL.appendingPathComponent("vm.json"))
        let definition = try VMDefinition.decode(from: data)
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
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDirectory else { continue }

            let definitionURL = entry.appendingPathComponent("vm.json")
            if let data = try? Data(contentsOf: definitionURL),
               let definition = try? VMDefinition.decode(from: data) {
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
        let fileManager = FileManager.default
        let bundleURL = self.bundleURL(named: name)
        guard fileManager.fileExists(atPath: bundleURL.path) else {
            throw VMStoreError.notFound(name)
        }

        switch mode {
        case .moveToTrash:
            try fileManager.trashItem(at: bundleURL, resultingItemURL: nil)
        case .permanent:
            try fileManager.removeItem(at: bundleURL)
        }
    }

    // MARK: - Helpers

    private func bundleURL(named name: String) -> URL {
        rootDirectory.appendingPathComponent(
            "\(name).\(Self.bundleSuffix)",
            isDirectory: true
        )
    }

    /// A name is valid when it is already trimmed, has no separators, does not start with
    /// a dot, and fits within the byte limit.
    private static func isValidBundleName(_ name: String) -> Bool {
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard !name.contains("/"), !name.contains(":") else { return false }
        guard !name.hasPrefix(".") else { return false }
        return name.utf8.count <= maximumNameByteCount
    }

    /// Relative disk paths must be non-empty and must not escape the bundle.
    private static func isValidRelativeDiskPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return !path.split(separator: "/").contains("..")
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
