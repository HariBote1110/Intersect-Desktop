// Declarative VM definition (schema v1) and its validation.

import Foundation

/// Supported guest operating systems.
public enum GuestOS: String, Codable, Sendable {
    case linuxARM = "linux-arm"
    case windowsARM = "windows-arm"

    /// The backend used when a definition leaves it out.
    public var defaultBackend: VMBackend {
        switch self {
        case .linuxARM: return .vz
        case .windowsARM: return .qemu
        }
    }

    /// The backend offered first for a NEW VM. Not a decoding default: a document that
    /// omits its backend still decodes to `defaultBackend`.
    public var preferredBackend: VMBackend {
        switch self {
        case .linuxARM: return .vz
        case .windowsARM: return .intersect
        }
    }

    /// The backends this guest may run on. The preferred backend comes first.
    public var supportedBackends: [VMBackend] {
        switch self {
        case .linuxARM: return [.vz, .intersect]
        case .windowsARM: return [.intersect, .qemu]
        }
    }
}

/// The virtualisation mechanism a VM runs on.
public enum VMBackend: String, Codable, Equatable, Sendable, CaseIterable {
    case vz
    case qemu
    /// Intersect's own VMM.
    case intersect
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

/// The frame size a VM's display uses. Only the Secant backend reads it; other backends ignore it.
public struct DisplayDefinition: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int

    /// The frame Secant uses when a definition has no display: 1920 x 1080.
    public static let defaultFrame = DisplayDefinition(width: 1920, height: 1080)

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// Whether the size lies in the frame limits: width 320...7680 in steps of 8, height 240...4320
    /// (the ramfb range, the stricter of the two Secant frame sizes).
    public var isWithinFrameLimits: Bool {
        (320...7680).contains(width) && width % 8 == 0 && (240...4320).contains(height)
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
    /// The display size is outside the frame limits (`width` 320...7680 and a multiple of 8,
    /// `height` 240...4320): the ranges the Secant launcher accepts for both its frame sizes.
    case invalidDisplaySize(width: Int, height: Int)
    /// A v1 document carries a backend, or a v1 definition names a non-default one.
    case backendRequiresSchemaVersion2
    case unsupportedBackend(guest: GuestOS, backend: VMBackend)
}

public struct VMDefinition: Codable, Equatable, Sendable {
    /// Maximum virtio-fs tag length in UTF-8 bytes.
    private static let maximumTagByteCount = 36

    /// Maximum disk size in GiB (64 TiB), keeping byte conversion inside 64-bit integers.
    private static let maximumDiskSizeGiB = 65536

    public var schemaVersion: Int
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var disks: [DiskDefinition]
    public var network: NetworkDefinition
    public var sharedFolders: [SharedFolderDefinition]
    public var serialConsole: Bool
    /// The display frame size. `nil` means the backend's default; absent from the JSON when `nil`.
    public var display: DisplayDefinition?
    /// Secant only: whether the virtio-gpu device runs 3D. `nil` means off; absent from the JSON when `nil`.
    public var virtioGPU3D: Bool?
    /// Secant only: whether Retina (HiDPI) display scaling multiplies window points by backingScaleFactor.
    /// `nil` means on (default); absent from the JSON when `nil`.
    public var retinaDisplay: Bool?

    public init(
        schemaVersion: Int = 2,
        name: String,
        guest: GuestOS,
        backend: VMBackend? = nil,
        cpuCount: Int,
        memoryMiB: Int,
        disks: [DiskDefinition],
        network: NetworkDefinition = NetworkDefinition(mode: .nat),
        sharedFolders: [SharedFolderDefinition] = [],
        serialConsole: Bool = false,
        display: DisplayDefinition? = nil,
        virtioGPU3D: Bool? = nil,
        retinaDisplay: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.guest = guest
        self.backend = backend ?? guest.defaultBackend
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.disks = disks
        self.network = network
        self.sharedFolders = sharedFolders
        self.serialConsole = serialConsole
        self.display = display
        self.virtioGPU3D = virtioGPU3D
        self.retinaDisplay = retinaDisplay
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, name, guest, backend, cpuCount, memoryMiB
        case disks, network, sharedFolders, serialConsole, display, virtioGPU3D, retinaDisplay
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        let decodedGuest = try container.decode(GuestOS.self, forKey: .guest)

        // v1 never carries a backend: the value is not even inspected.
        if version == 1, container.contains(.backend) {
            throw VMDefinitionError.backendRequiresSchemaVersion2
        }

        schemaVersion = version
        name = try container.decode(String.self, forKey: .name)
        guest = decodedGuest
        backend = try container.decodeIfPresent(VMBackend.self, forKey: .backend)
            ?? decodedGuest.defaultBackend
        cpuCount = try container.decode(Int.self, forKey: .cpuCount)
        memoryMiB = try container.decode(Int.self, forKey: .memoryMiB)
        disks = try container.decode([DiskDefinition].self, forKey: .disks)
        network = try container.decodeIfPresent(NetworkDefinition.self, forKey: .network)
            ?? NetworkDefinition(mode: .nat)
        sharedFolders = try container.decodeIfPresent([SharedFolderDefinition].self, forKey: .sharedFolders) ?? []
        serialConsole = try container.decodeIfPresent(Bool.self, forKey: .serialConsole) ?? false
        display = try container.decodeIfPresent(DisplayDefinition.self, forKey: .display)
        virtioGPU3D = try container.decodeIfPresent(Bool.self, forKey: .virtioGPU3D)
        retinaDisplay = try container.decodeIfPresent(Bool.self, forKey: .retinaDisplay)
    }

    /// Writes every key, except that v1 documents never carry a backend.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(name, forKey: .name)
        try container.encode(guest, forKey: .guest)
        if schemaVersion != 1 {
            try container.encode(backend, forKey: .backend)
        }
        try container.encode(cpuCount, forKey: .cpuCount)
        try container.encode(memoryMiB, forKey: .memoryMiB)
        try container.encode(disks, forKey: .disks)
        try container.encode(network, forKey: .network)
        try container.encode(sharedFolders, forKey: .sharedFolders)
        try container.encode(serialConsole, forKey: .serialConsole)
        try container.encodeIfPresent(display, forKey: .display)
        try container.encodeIfPresent(virtioGPU3D, forKey: .virtioGPU3D)
        try container.encodeIfPresent(retinaDisplay, forKey: .retinaDisplay)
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
        guard schemaVersion == 1 || schemaVersion == 2 else {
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

        if let display, !display.isWithinFrameLimits {
            throw VMDefinitionError.invalidDisplaySize(width: display.width, height: display.height)
        }

        if schemaVersion == 1, backend != guest.defaultBackend {
            throw VMDefinitionError.backendRequiresSchemaVersion2
        }

        guard guest.supportedBackends.contains(backend) else {
            throw VMDefinitionError.unsupportedBackend(guest: guest, backend: backend)
        }
    }
}
