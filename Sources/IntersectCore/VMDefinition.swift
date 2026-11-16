// Declarative VM definition (schema v1) and its validation.

import Foundation

/// Supported guest operating systems.
public enum GuestOS: String, Codable, Sendable {
    case linuxARM = "linux-arm"
    case windowsARM = "windows-arm"
}

/// Networking mode. Phase A supports NAT only.
public enum NetworkMode: String, Codable, Sendable {
    case nat
}

public struct NetworkDefinition: Codable, Equatable, Sendable {
    public var mode: NetworkMode

    public init(mode: NetworkMode) {
        self.mode = mode
    }
}

public struct DiskDefinition: Codable, Equatable, Sendable {
    public var path: String
    public var sizeGiB: Int
    public var readOnly: Bool

    public init(path: String, sizeGiB: Int, readOnly: Bool = false) {
        self.path = path
        self.sizeGiB = sizeGiB
        self.readOnly = readOnly
    }

    private enum CodingKeys: String, CodingKey {
        case path, sizeGiB, readOnly
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        sizeGiB = try container.decode(Int.self, forKey: .sizeGiB)
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }
}

public struct SharedFolderDefinition: Codable, Equatable, Sendable {
    public var tag: String
    public var hostPath: String
    public var readOnly: Bool

    public init(tag: String, hostPath: String, readOnly: Bool = false) {
        self.tag = tag
        self.hostPath = hostPath
        self.readOnly = readOnly
    }

    private enum CodingKeys: String, CodingKey {
        case tag, hostPath, readOnly
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tag = try container.decode(String.self, forKey: .tag)
        hostPath = try container.decode(String.self, forKey: .hostPath)
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }
}

/// The first rule violated by a definition.
public enum VMDefinitionError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case emptyName
    case invalidCPUCount(Int)
    case insufficientMemory(Int)
    case noDisks
    case invalidDiskSize(Int)
    case invalidSharedFolderTag(String)
    case duplicateSharedFolderTag(String)
}

public struct VMDefinition: Codable, Equatable, Sendable {
    /// Maximum virtio-fs tag length in UTF-8 bytes.
    private static let maximumTagByteCount = 36

    /// Maximum disk size in GiB (64 TiB), keeping byte conversion inside 64-bit integers.
    private static let maximumDiskSizeGiB = 65536

    public var schemaVersion: Int
    public var name: String
    public var guest: GuestOS
    public var cpuCount: Int
    public var memoryMiB: Int
    public var disks: [DiskDefinition]
    public var network: NetworkDefinition
    public var sharedFolders: [SharedFolderDefinition]
    public var serialConsole: Bool

    public init(
        schemaVersion: Int = 1,
        name: String,
        guest: GuestOS,
        cpuCount: Int,
        memoryMiB: Int,
        disks: [DiskDefinition],
        network: NetworkDefinition = NetworkDefinition(mode: .nat),
        sharedFolders: [SharedFolderDefinition] = [],
        serialConsole: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.guest = guest
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.disks = disks
        self.network = network
        self.sharedFolders = sharedFolders
        self.serialConsole = serialConsole
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, name, guest, cpuCount, memoryMiB
        case disks, network, sharedFolders, serialConsole
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        name = try container.decode(String.self, forKey: .name)
        guest = try container.decode(GuestOS.self, forKey: .guest)
        cpuCount = try container.decode(Int.self, forKey: .cpuCount)
        memoryMiB = try container.decode(Int.self, forKey: .memoryMiB)
        disks = try container.decode([DiskDefinition].self, forKey: .disks)
        network = try container.decodeIfPresent(NetworkDefinition.self, forKey: .network)
            ?? NetworkDefinition(mode: .nat)
        sharedFolders = try container.decodeIfPresent([SharedFolderDefinition].self, forKey: .sharedFolders) ?? []
        serialConsole = try container.decodeIfPresent(Bool.self, forKey: .serialConsole) ?? false
    }

    /// Decodes a document and validates it in one step.
    public static func decode(from data: Data) throws -> VMDefinition {
        let definition = try JSONDecoder().decode(VMDefinition.self, from: data)
        try definition.validate()
        return definition
    }

    /// Encodes the definition deterministically, including defaulted keys.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Throws the first violated rule, in the order fixed by the schema.
    public func validate() throws {
        guard schemaVersion == 1 else {
            throw VMDefinitionError.unsupportedSchemaVersion(schemaVersion)
        }

        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VMDefinitionError.emptyName
        }

        guard cpuCount >= 1 else {
            throw VMDefinitionError.invalidCPUCount(cpuCount)
        }

        guard memoryMiB >= 1024 else {
            throw VMDefinitionError.insufficientMemory(memoryMiB)
        }

        guard !disks.isEmpty else {
            throw VMDefinitionError.noDisks
        }

        if let disk = disks.first(where: { $0.sizeGiB < 1 || $0.sizeGiB > Self.maximumDiskSizeGiB }) {
            throw VMDefinitionError.invalidDiskSize(disk.sizeGiB)
        }

        if let folder = sharedFolders.first(where: { folder in
            folder.tag.isEmpty || folder.tag.utf8.count > Self.maximumTagByteCount
        }) {
            throw VMDefinitionError.invalidSharedFolderTag(folder.tag)
        }

        var seenTags = Set<String>()
        for folder in sharedFolders {
            guard seenTags.insert(folder.tag).inserted else {
                throw VMDefinitionError.duplicateSharedFolderTag(folder.tag)
            }
        }
    }
}
