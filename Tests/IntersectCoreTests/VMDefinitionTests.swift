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
    let fields = baseFields
        .filter { !omitting.contains($0.0) }
        .map { key, value in "\"\(key)\": \(overrides[key] ?? value)" }
    return "{\n  \(fields.joined(separator: ",\n  "))\n}"
}

private func decode(_ document: String) throws -> VMDefinition {
    try VMDefinition.decode(from: Data(document.utf8))
}

private func tag(ofBytes count: Int) -> String {
    String(repeating: "a", count: count)
}

// MARK: - Decoding

@Suite("VMDefinition")
struct VMDefinitionTests {

    @Test("the spec example decodes into every expected value")
    func specExampleDecodes() throws {
        let document = """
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

        let definition = try decode(document)

        #expect(definition.schemaVersion == 1)
        #expect(definition.name == "win11")
        #expect(definition.guest == .windowsARM)
        #expect(definition.cpuCount == 4)
        #expect(definition.memoryMiB == 8192)

        #expect(definition.disks.count == 1)
        #expect(definition.disks[0].path == "disk.img")
        #expect(definition.disks[0].sizeGiB == 64)
        #expect(definition.disks[0].readOnly == false)

        #expect(definition.network.mode == .nat)

        #expect(definition.sharedFolders.count == 1)
        #expect(definition.sharedFolders[0].tag == "home")
        #expect(definition.sharedFolders[0].hostPath == "/Users/me/Shared")
        #expect(definition.sharedFolders[0].readOnly == false)

        #expect(definition.serialConsole == false)
    }

    @Test("a linux-arm guest decodes")
    func linuxGuestDecodes() throws {
        let definition = try decode(json(overrides: ["guest": "\"linux-arm\""]))
        #expect(definition.guest == .linuxARM)
    }

    @Test("omitted optional keys fall back to their defaults")
    func omittedOptionalKeysUseDefaults() throws {
        // network, serialConsole, disks[].readOnly and sharedFolders[].readOnly are absent.
        let definition = try decode(
            json(
                overrides: [
                    "disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 64 }]",
                    "sharedFolders": "[{ \"tag\": \"home\", \"hostPath\": \"/Users/me/Shared\" }]"
                ],
                omitting: ["network", "serialConsole"]
            )
        )

        #expect(definition.network.mode == .nat)
        #expect(definition.serialConsole == false)
        #expect(definition.disks[0].readOnly == false)
    }

    @Test("omitted sharedFolders becomes an empty array")
    func omittedSharedFoldersBecomesEmpty() throws {
        let definition = try decode(json(omitting: ["sharedFolders"]))
        #expect(definition.sharedFolders.isEmpty)
    }

    @Test("omitted sharedFolders[].readOnly defaults to false")
    func omittedSharedFolderReadOnlyDefaultsToFalse() throws {
        let definition = try decode(
            json(overrides: [
                "sharedFolders": "[{ \"tag\": \"home\", \"hostPath\": \"/Users/me/Shared\" }]"
            ])
        )

        #expect(definition.sharedFolders[0].readOnly == false)
    }

    @Test("explicit readOnly values are preserved")
    func explicitReadOnlyValuesArePreserved() throws {
        let definition = try decode(
            json(overrides: [
                "disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 64, \"readOnly\": true }]",
                "sharedFolders": "[{ \"tag\": \"home\", \"hostPath\": \"/Users/me/Shared\", \"readOnly\": true }]"
            ])
        )

        #expect(definition.disks[0].readOnly == true)
        #expect(definition.sharedFolders[0].readOnly == true)
    }

    @Test("an unknown guest value throws a DecodingError")
    func unknownGuestThrowsDecodingError() {
        #expect(throws: DecodingError.self) {
            try decode(json(overrides: ["guest": "\"x86\""]))
        }
    }

    // MARK: - Encoding

    @Test("encoding then decoding round-trips to an equal value")
    func encodedRoundTrips() throws {
        let original = try decode(json())

        let data = try original.encoded()
        let restored = try VMDefinition.decode(from: data)

        #expect(restored == original)
    }

    @Test("encoding is deterministic and includes the defaulted keys")
    func encodedIsDeterministicAndComplete() throws {
        let definition = try decode(json(omitting: ["network", "sharedFolders", "serialConsole"]))

        let first = try definition.encoded()
        let second = try definition.encoded()
        #expect(first == second)

        let restored = try VMDefinition.decode(from: first)
        #expect(restored == definition)

        let text = String(decoding: first, as: UTF8.self)
        #expect(text.contains("\"network\""))
        #expect(text.contains("\"sharedFolders\""))
        #expect(text.contains("\"serialConsole\""))
    }
}

// MARK: - Validation errors

@Suite("VMDefinition validation")
struct VMDefinitionValidationTests {

    @Test("a spec-conforming document validates")
    func validDocumentValidates() throws {
        let definition = try decode(json())
        try definition.validate()
    }

    @Test("schemaVersion other than 1 is rejected")
    func unsupportedSchemaVersion() {
        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(3)) {
            try decode(json(overrides: ["schemaVersion": "3"]))
        }
        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(0)) {
            try decode(json(overrides: ["schemaVersion": "0"]))
        }
    }

    @Test("an empty or whitespace-only name is rejected")
    func emptyName() {
        #expect(throws: VMDefinitionError.emptyName) {
            try decode(json(overrides: ["name": "\"\""]))
        }
        #expect(throws: VMDefinitionError.emptyName) {
            try decode(json(overrides: ["name": "\"   \""]))
        }
    }

    @Test("a name that is only padded with whitespace is accepted")
    func paddedNameIsAccepted() throws {
        let definition = try decode(json(overrides: ["name": "\"  win11  \""]))
        try definition.validate()
    }

    @Test("cpuCount below 1 is rejected, 1 is accepted")
    func invalidCPUCount() throws {
        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try decode(json(overrides: ["cpuCount": "0"]))
        }
        #expect(throws: VMDefinitionError.invalidCPUCount(-3)) {
            try decode(json(overrides: ["cpuCount": "-3"]))
        }

        let accepted = try decode(json(overrides: ["cpuCount": "1"]))
        try accepted.validate()
    }

    @Test("memoryMiB below 1024 is rejected, 1024 is accepted")
    func insufficientMemory() throws {
        #expect(throws: VMDefinitionError.insufficientMemory(1023)) {
            try decode(json(overrides: ["memoryMiB": "1023"]))
        }
        #expect(throws: VMDefinitionError.insufficientMemory(512)) {
            try decode(json(overrides: ["memoryMiB": "512"]))
        }

        let accepted = try decode(json(overrides: ["memoryMiB": "1024"]))
        try accepted.validate()
    }

    @Test("an empty disks array is rejected")
    func noDisks() {
        #expect(throws: VMDefinitionError.noDisks) {
            try decode(json(overrides: ["disks": "[]"]))
        }
    }

    @Test("a disk with sizeGiB below 1 is rejected, 1 is accepted")
    func invalidDiskSize() throws {
        #expect(throws: VMDefinitionError.invalidDiskSize(0)) {
            try decode(json(overrides: ["disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 0 }]"]))
        }
        #expect(throws: VMDefinitionError.invalidDiskSize(-5)) {
            try decode(json(overrides: ["disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": -5 }]"]))
        }

        let accepted = try decode(json(overrides: ["disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 1 }]"]))
        try accepted.validate()
    }

    @Test("a disk size of 65536 GiB is accepted, 65537 GiB is rejected")
    func diskSizeUpperBound() throws {
        let accepted = try decode(json(overrides: ["disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 65536 }]"]))
        try accepted.validate()
        #expect(accepted.disks[0].sizeGiB == 65536)

        #expect(throws: VMDefinitionError.invalidDiskSize(65537)) {
            try decode(json(overrides: ["disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 65537 }]"]))
        }
    }

    @Test("a disk size that would overflow 64-bit byte arithmetic is rejected without crashing")
    func diskSizeThatOverflowsByteArithmetic() {
        // 2^34 GiB × 1024³ bytes overflows Int64/Int on a 64-bit platform.
        #expect(throws: VMDefinitionError.invalidDiskSize(17_179_869_184)) {
            try decode(json(overrides: [
                "disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 17179869184 }]"
            ]))
        }
    }

    @Test("the first invalid disk size is reported")
    func firstInvalidDiskSizeIsReported() {
        #expect(throws: VMDefinitionError.invalidDiskSize(0)) {
            try decode(json(overrides: [
                "disks": "[{ \"path\": \"a.img\", \"sizeGiB\": 3 }, { \"path\": \"b.img\", \"sizeGiB\": 0 }, { \"path\": \"c.img\", \"sizeGiB\": -5 }]"
            ]))
        }
    }

    @Test("an empty shared folder tag is rejected")
    func emptySharedFolderTag() {
        #expect(throws: VMDefinitionError.invalidSharedFolderTag("")) {
            try decode(json(overrides: [
                "sharedFolders": "[{ \"tag\": \"\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }

    @Test("a shared folder tag of 36 UTF-8 bytes is accepted")
    func tagOf36BytesIsAccepted() throws {
        let acceptedTag = tag(ofBytes: 36)
        let definition = try decode(json(overrides: [
            "sharedFolders": "[{ \"tag\": \"\(acceptedTag)\", \"hostPath\": \"/Users/me/Shared\" }]"
        ]))
        try definition.validate()
        #expect(definition.sharedFolders[0].tag == acceptedTag)
    }

    @Test("a shared folder tag of 37 UTF-8 bytes is rejected")
    func tagOf37BytesIsRejected() {
        let rejectedTag = tag(ofBytes: 37)
        #expect(throws: VMDefinitionError.invalidSharedFolderTag(rejectedTag)) {
            try decode(json(overrides: [
                "sharedFolders": "[{ \"tag\": \"\(rejectedTag)\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }

    @Test("tag length is counted in bytes, not characters")
    func tagLengthIsCountedInBytes() throws {
        // "あ" is 3 bytes in UTF-8: 12 characters = 36 bytes, 13 characters = 39 bytes.
        let acceptedTag = String(repeating: "あ", count: 12)
        #expect(acceptedTag.utf8.count == 36)
        let accepted = try decode(json(overrides: [
            "sharedFolders": "[{ \"tag\": \"\(acceptedTag)\", \"hostPath\": \"/Users/me/Shared\" }]"
        ]))
        try accepted.validate()

        let rejectedTag = String(repeating: "あ", count: 13)
        #expect(rejectedTag.utf8.count == 39)
        #expect(throws: VMDefinitionError.invalidSharedFolderTag(rejectedTag)) {
            try decode(json(overrides: [
                "sharedFolders": "[{ \"tag\": \"\(rejectedTag)\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }

    @Test("the first invalid shared folder tag is reported")
    func firstInvalidSharedFolderTagIsReported() {
        #expect(throws: VMDefinitionError.invalidSharedFolderTag("")) {
            try decode(json(overrides: [
                "sharedFolders": """
                [
                  { "tag": "", "hostPath": "/Users/me/A" },
                  { "tag": "\(tag(ofBytes: 37))", "hostPath": "/Users/me/B" }
                ]
                """
            ]))
        }
    }

    @Test("duplicate shared folder tags are rejected")
    func duplicateSharedFolderTag() {
        #expect(throws: VMDefinitionError.duplicateSharedFolderTag("home")) {
            try decode(json(overrides: [
                "sharedFolders": """
                [
                  { "tag": "home", "hostPath": "/Users/me/A" },
                  { "tag": "home", "hostPath": "/Users/me/B" }
                ]
                """
            ]))
        }
    }

    @Test("distinct shared folder tags are accepted")
    func distinctSharedFolderTagsAreAccepted() throws {
        let definition = try decode(json(overrides: [
            "sharedFolders": """
            [
              { "tag": "home", "hostPath": "/Users/me/A" },
              { "tag": "work", "hostPath": "/Users/me/B" }
            ]
            """
        ]))
        try definition.validate()
        #expect(definition.sharedFolders.count == 2)
    }

    @Test("a definition can be built without shared folders and validate")
    func noSharedFoldersValidates() throws {
        let definition = try decode(json(omitting: ["sharedFolders"]))
        try definition.validate()
        #expect(definition.sharedFolders.isEmpty)
    }
}

// MARK: - Validation order

@Suite("VMDefinition validation order")
struct VMDefinitionValidationOrderTests {

    @Test("schemaVersion is checked before the name")
    func schemaVersionBeforeName() {
        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(3)) {
            try decode(json(overrides: ["schemaVersion": "3", "name": "\"\""]))
        }
    }

    @Test("the name is checked before cpuCount")
    func nameBeforeCPUCount() {
        #expect(throws: VMDefinitionError.emptyName) {
            try decode(json(overrides: ["name": "\"  \"", "cpuCount": "0"]))
        }
    }

    @Test("cpuCount is checked before memoryMiB")
    func cpuCountBeforeMemory() {
        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try decode(json(overrides: ["cpuCount": "0", "memoryMiB": "100"]))
        }
    }

    @Test("memoryMiB is checked before disks")
    func memoryBeforeDisks() {
        #expect(throws: VMDefinitionError.insufficientMemory(100)) {
            try decode(json(overrides: ["memoryMiB": "100", "disks": "[]"]))
        }
    }

    @Test("the disks array is checked before disk sizes")
    func noDisksBeforeDiskSize() {
        #expect(throws: VMDefinitionError.noDisks) {
            try decode(json(overrides: [
                "disks": "[]",
                "sharedFolders": "[{ \"tag\": \"\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }

    @Test("disk sizes are checked before shared folder tags")
    func diskSizeBeforeSharedFolderTag() {
        #expect(throws: VMDefinitionError.invalidDiskSize(0)) {
            try decode(json(overrides: [
                "disks": "[{ \"path\": \"disk.img\", \"sizeGiB\": 0 }]",
                "sharedFolders": "[{ \"tag\": \"\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }

    @Test("invalid shared folder tags are checked before duplicates")
    func invalidTagBeforeDuplicateTag() {
        #expect(throws: VMDefinitionError.invalidSharedFolderTag("")) {
            try decode(json(overrides: [
                "sharedFolders": """
                [
                  { "tag": "home", "hostPath": "/Users/me/A" },
                  { "tag": "", "hostPath": "/Users/me/B" },
                  { "tag": "home", "hostPath": "/Users/me/C" }
                ]
                """
            ]))
        }
    }

    @Test("every violation at once reports the schema version first")
    func allViolationsReportSchemaVersion() {
        #expect(throws: VMDefinitionError.unsupportedSchemaVersion(9)) {
            try decode(json(overrides: [
                "schemaVersion": "9",
                "name": "\"\"",
                "cpuCount": "0",
                "memoryMiB": "1",
                "disks": "[]",
                "sharedFolders": "[{ \"tag\": \"\", \"hostPath\": \"/Users/me/Shared\" }]"
            ]))
        }
    }
}
