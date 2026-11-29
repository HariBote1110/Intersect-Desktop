import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

/// The keys of the common valid document, in the order the spec lists them.
private let baseFields: [(String, String)] = [
    ("schemaVersion", "1"),
    ("name", "\"win11\""),
    ("guest", "\"windows-arm\""),
    ("cpuCount", "4"),
    ("memoryMiB", "8192"),
    ("disks", "[{ \"path\": \"disk.img\", \"sizeGiB\": 64, \"readOnly\": false }]"),
    ("network", "{ \"mode\": \"nat\" }"),
    ("sharedFolders", "[{ \"tag\": \"home\", \"hostPath\": \"/Users/me/Shared\", \"readOnly\": false }]"),
    ("serialConsole", "false")
]

/// Builds a valid document, replacing the raw JSON value of some keys and/or
/// dropping keys entirely. Every test changes one thing only.
private func json(
    overrides: [String: String] = [:],
    omitting: [String] = []
) -> String {
    let knownKeys = Set(baseFields.map { $0.0 })
    let fields = baseFields
        .filter { !omitting.contains($0.0) }
        .map { key, value in "\"\(key)\": \(overrides[key] ?? value)" }
    // Keys that are absent from the common document (such as `backend`) are appended.
    let extraFields = overrides.keys
        .filter { !knownKeys.contains($0) && !omitting.contains($0) }
        .sorted()
        .map { key in "\"\(key)\": \(overrides[key]!)" }
    return "{\n  \((fields + extraFields).joined(separator: ",\n  "))\n}"
}

private func decode(_ document: String) throws -> VMDefinition {
    try VMDefinition.decode(from: Data(document.utf8))
}

/// Decodes without validating, to observe the decoding-time rules on their own.
private func decodeOnly(_ document: String) throws -> VMDefinition {
    try JSONDecoder().decode(VMDefinition.self, from: Data(document.utf8))
}

// MARK: - Backend table

@Suite("VMDefinition backends")
struct VMDefinitionBackendTableTests {

    @Test("each guest has the documented default backend")
    func defaultBackends() {
        #expect(GuestOS.linuxARM.defaultBackend == .vz)
        #expect(GuestOS.windowsARM.defaultBackend == .qemu)
    }

    @Test("each guest supports the documented backends, preferred one first")
    func supportedBackends() {
        #expect(GuestOS.linuxARM.supportedBackends == [.vz, .intersect])
        #expect(GuestOS.windowsARM.supportedBackends == [.intersect, .qemu])
    }

    @Test("each guest prefers its backend for a new VM")
    func preferredBackends() {
        #expect(GuestOS.linuxARM.preferredBackend == .vz)
        #expect(GuestOS.windowsARM.preferredBackend == .intersect)
    }

    @Test("the preferred backend is offered first")
    func preferredBackendLeadsSupported() {
        for guest in [GuestOS.linuxARM, .windowsARM] {
            #expect(guest.supportedBackends.first == guest.preferredBackend)
        }
    }

    @Test("the decoding default stays QEMU for Windows, separate from the preferred backend")
    func decodingDefaultIsUnchangedForWindows() {
        #expect(GuestOS.windowsARM.defaultBackend == .qemu)
        #expect(GuestOS.windowsARM.preferredBackend != GuestOS.windowsARM.defaultBackend)
    }

    @Test("the backend raw values are the documented strings")
    func backendRawValues() {
        #expect(VMBackend.vz.rawValue == "vz")
        #expect(VMBackend.qemu.rawValue == "qemu")
        #expect(VMBackend.intersect.rawValue == "intersect")
        #expect(VMBackend.allCases == [.vz, .qemu, .intersect])
    }
}

// MARK: - Initialiser

@Suite("VMDefinition initialiser")
struct VMDefinitionInitialiserTests {

    @Test("omitting backend uses the guest default")
    func omittedBackendUsesGuestDefault() {
        let linux = VMDefinition(
            name: "linux",
            guest: .linuxARM,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        #expect(linux.backend == .vz)

        let windows = VMDefinition(
            name: "win11",
            guest: .windowsARM,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        #expect(windows.backend == .qemu)
    }

    @Test("schemaVersion defaults to 2")
    func schemaVersionDefaultsToTwo() {
        let definition = VMDefinition(
            name: "win11",
            guest: .windowsARM,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        #expect(definition.schemaVersion == 2)
    }

    @Test("backend is accepted directly after guest, before cpuCount")
    func backendArgumentFollowsGuest() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        #expect(definition.backend == .intersect)
    }

    @Test("an explicit backend overrides the guest default")
    func explicitBackendOverridesDefault() {
        let definition = VMDefinition(
            name: "linux",
            guest: .linuxARM,
            backend: .intersect,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        #expect(definition.backend == .intersect)
    }
}

// MARK: - Decoding

@Suite("VMDefinition v2 decoding")
struct VMDefinitionV2DecodingTests {

    @Test("a v1 document without backend uses the guest default")
    func v1WithoutBackendUsesDefault() throws {
        let windows = try decode(json(omitting: ["backend"]))
        #expect(windows.schemaVersion == 1)
        #expect(windows.backend == .qemu)

        let linux = try decode(json(overrides: ["guest": "\"linux-arm\""], omitting: ["backend"]))
        #expect(linux.backend == .vz)
    }

    @Test("a v1 document with a backend is rejected while decoding")
    func v1WithBackendIsRejectedWhileDecoding() {
        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try decodeOnly(json(overrides: ["backend": "\"qemu\""]))
        }
    }

    @Test("a v1 document with a backend is rejected by VMDefinition.decode")
    func v1WithBackendIsRejectedByDecode() {
        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try decode(json(overrides: ["backend": "\"qemu\""]))
        }
    }

    @Test("a v1 document with an unknown backend string still reports the version first")
    func v1WithUnknownBackendStringReportsVersion() {
        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try decodeOnly(json(overrides: ["backend": "\"bogus\""]))
        }
    }

    @Test("a v1 document with a backend rejects even the default value")
    func v1WithDefaultBackendIsRejected() {
        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try decodeOnly(
                json(overrides: ["guest": "\"linux-arm\"", "backend": "\"vz\""])
            )
        }
    }

    @Test("a v2 document without backend uses the guest default")
    func v2WithoutBackendUsesDefault() throws {
        let windows = try decode(json(overrides: ["schemaVersion": "2"], omitting: ["backend"]))
        #expect(windows.schemaVersion == 2)
        #expect(windows.backend == .qemu)

        let linux = try decode(json(
            overrides: ["schemaVersion": "2", "guest": "\"linux-arm\""],
            omitting: ["backend"]
        ))
        #expect(linux.backend == .vz)
    }

    @Test("a v2 document accepts intersect for either guest")
    func v2AcceptsIntersect() throws {
        let windows = try decode(json(overrides: ["schemaVersion": "2", "backend": "\"intersect\""]))
        #expect(windows.backend == .intersect)

        let linux = try decode(json(overrides: [
            "schemaVersion": "2", "guest": "\"linux-arm\"", "backend": "\"intersect\""
        ]))
        #expect(linux.backend == .intersect)
    }

    @Test("a v2 document accepts qemu for windows-arm and vz for linux-arm")
    func v2AcceptsSupportedBackends() throws {
        let windows = try decode(json(overrides: ["schemaVersion": "2", "backend": "\"qemu\""]))
        #expect(windows.backend == .qemu)

        let linux = try decode(json(overrides: [
            "schemaVersion": "2", "guest": "\"linux-arm\"", "backend": "\"vz\""
        ]))
        #expect(linux.backend == .vz)
    }

    @Test("an unknown backend string throws a DecodingError")
    func unknownBackendThrowsDecodingError() {
        #expect(throws: DecodingError.self) {
            try decodeOnly(json(overrides: ["schemaVersion": "2", "backend": "\"xen\""]))
        }
    }

    @Test("schemaVersion 3 decodes but fails validation with unsupportedSchemaVersion(3)")
    func schemaVersionThreeIsUnsupported() throws {
        let document = json(
            overrides: ["schemaVersion": "3", "backend": "\"intersect\""],
            omitting: []
        )
        let definition = try decodeOnly(document)
        #expect(definition.schemaVersion == 3)

        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(3)) {
            try decode(document)
        }
    }
}

// MARK: - Encoding

@Suite("VMDefinition v2 encoding")
struct VMDefinitionV2EncodingTests {

    /// The v1 example from the schema document.
    private let v1Example = """
    {
      "schemaVersion": 1,
      "name": "win11",
      "guest": "windows-arm",
      "cpuCount": 4,
      "memoryMiB": 8192,
      "disks": [{ "path": "disk.img", "sizeGiB": 64 }],
      "network": { "mode": "nat" },
      "sharedFolders": [{ "tag": "home", "hostPath": "/Users/me/Shared" }],
      "serialConsole": false
    }
    """

    @Test("a v1 document does not write the backend key")
    func v1DoesNotWriteBackend() throws {
        let definition = try decode(v1Example)
        let text = String(decoding: try definition.encoded(), as: UTF8.self)
        #expect(!text.contains("\"backend\""))
    }

    @Test("reading and writing a v1 document round-trips to an equal value")
    func v1RoundTripIsUnchanged() throws {
        let original = try decode(v1Example)
        let written = try original.encoded()
        let restored = try VMDefinition.decode(from: written)

        #expect(restored == original)
        #expect(restored.schemaVersion == 1)
        #expect(restored.backend == .qemu)
    }

    @Test("a v2 document writes the backend even when it is the default")
    func v2WritesDefaultBackend() throws {
        let definition = try decode(json(overrides: ["schemaVersion": "2"], omitting: ["backend"]))
        #expect(definition.backend == .qemu)

        let text = String(decoding: try definition.encoded(), as: UTF8.self)
        #expect(text.contains("\"backend\""))
        #expect(text.contains("\"qemu\""))
    }

    @Test("a v2 document writes a non-default backend")
    func v2WritesChosenBackend() throws {
        let definition = try decode(json(overrides: ["schemaVersion": "2", "backend": "\"intersect\""]))
        let text = String(decoding: try definition.encoded(), as: UTF8.self)
        #expect(text.contains("\"backend\""))
        #expect(text.contains("\"intersect\""))
    }

    @Test("a v2 document round-trips to an equal value")
    func v2RoundTripIsEqual() throws {
        for backend in ["\"qemu\"", "\"intersect\""] {
            let original = try decode(json(overrides: ["schemaVersion": "2", "backend": backend]))
            let restored = try VMDefinition.decode(from: original.encoded())
            #expect(restored == original)
            #expect(restored.backend == original.backend)
        }
    }
}

// MARK: - Validation

@Suite("VMDefinition v2 validation")
struct VMDefinitionV2ValidationTests {

    @Test("a v1 definition with a non-default backend is rejected")
    func v1WithNonDefaultBackendIsRejected() {
        let definition = VMDefinition(
            schemaVersion: 1,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try definition.validate()
        }
    }

    @Test("a v1 definition with the guest default backend validates")
    func v1WithDefaultBackendValidates() throws {
        let definition = try decode(json(omitting: ["backend"]))
        try definition.validate()
    }

    @Test("windows-arm with vz is rejected")
    func windowsWithVZIsRejected() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.unsupportedBackend(guest: .windowsARM, backend: .vz)) {
            try definition.validate()
        }
    }

    @Test("linux-arm with qemu is rejected")
    func linuxWithQEMUIsRejected() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "linux",
            guest: .linuxARM,
            backend: .qemu,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.unsupportedBackend(guest: .linuxARM, backend: .qemu)) {
            try definition.validate()
        }
    }

    @Test("every supported pairing validates")
    func supportedPairingsValidate() throws {
        for guest in [GuestOS.linuxARM, .windowsARM] {
            for backend in guest.supportedBackends {
                let definition = VMDefinition(
                    schemaVersion: 2,
                    name: "vm",
                    guest: guest,
                    backend: backend,
                    cpuCount: 2,
                    memoryMiB: 2048,
                    disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
                )
                try definition.validate()
            }
        }
    }
}

// MARK: - Validation order

@Suite("VMDefinition v2 validation order")
struct VMDefinitionV2ValidationOrderTests {

    @Test("schemaVersion is checked before the backend rules")
    func schemaVersionBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 3,
            name: "linux",
            guest: .linuxARM,
            backend: .qemu,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(3)) {
            try definition.validate()
        }
    }

    @Test("the name is checked before the backend rules")
    func nameBeforeBackendRules() {
        #expect(throws: VMDefinitionError.emptyName) {
            try decode(json(overrides: [
                "schemaVersion": "2", "name": "\"  \"", "backend": "\"vz\""
            ]))
        }
    }

    @Test("cpuCount is checked before the backend rules")
    func cpuCountBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 0,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try definition.validate()
        }
    }

    @Test("memoryMiB is checked before the backend rules")
    func memoryBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 512,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.insufficientMemory(512)) {
            try definition.validate()
        }
    }

    @Test("the disks array is checked before the backend rules")
    func noDisksBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: []
        )

        #expect(throws: VMDefinitionError.noDisks) {
            try definition.validate()
        }
    }

    @Test("disk sizes are checked before the backend rules")
    func diskSizeBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 0)]
        )

        #expect(throws: VMDefinitionError.invalidDiskSize(0)) {
            try definition.validate()
        }
    }

    @Test("shared folder tags are checked before the backend rules")
    func tagBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)],
            sharedFolders: [SharedFolderDefinition(tag: "", hostPath: "/Users/me/Shared")]
        )

        #expect(throws: VMDefinitionError.invalidSharedFolderTag("")) {
            try definition.validate()
        }
    }

    @Test("duplicate tags are checked before the backend rules")
    func duplicateTagBeforeBackendRules() {
        let definition = VMDefinition(
            schemaVersion: 2,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)],
            sharedFolders: [
                SharedFolderDefinition(tag: "home", hostPath: "/Users/me/A"),
                SharedFolderDefinition(tag: "home", hostPath: "/Users/me/B")
            ]
        )

        #expect(throws: VMDefinitionError.duplicateSharedFolderTag("home")) {
            try definition.validate()
        }
    }

    @Test("the v1 backend rule is checked before the supported-backend rule")
    func versionRuleBeforeSupportedBackendRule() {
        let definition = VMDefinition(
            schemaVersion: 1,
            name: "win11",
            guest: .windowsARM,
            backend: .vz,
            cpuCount: 4,
            memoryMiB: 8192,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )

        #expect(throws: VMDefinitionError.backendRequiresSchemaVersion2) {
            try definition.validate()
        }
    }
}
