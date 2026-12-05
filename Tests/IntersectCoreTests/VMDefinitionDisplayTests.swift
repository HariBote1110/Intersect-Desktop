import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

private func makeDefinition(display: DisplayDefinition? = nil) -> VMDefinition {
    var definition = VMDefinition(
        name: "win11",
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 64)]
    )
    definition.display = display
    return definition
}

private func jsonObject(of definition: VMDefinition) throws -> [String: Any] {
    let data = try definition.encoded()
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

// MARK: - Coding

@Suite("VMDefinition display coding")
struct VMDefinitionDisplayCodingTests {

    @Test("a definition without display omits the key and re-encodes byte-identically")
    func absentDisplayRoundTripsByteIdentically() throws {
        let original = makeDefinition(display: nil)
        let data = try original.encoded()

        #expect(try jsonObject(of: original)["display"] == nil)

        let decoded = try VMDefinition.decode(from: data)
        #expect(decoded.display == nil)
        #expect(try decoded.encoded() == data)
    }

    @Test("a document written before display existed decodes with display nil")
    func legacyDocumentDecodes() throws {
        let legacy = """
        {
          "schemaVersion" : 2,
          "name" : "old",
          "guest" : "windows-arm",
          "backend" : "intersect",
          "cpuCount" : 2,
          "memoryMiB" : 4096,
          "disks" : [ { "path" : "disk.img", "sizeGiB" : 16 } ],
          "network" : { "mode" : "nat" },
          "sharedFolders" : [],
          "serialConsole" : false
        }
        """
        let decoded = try VMDefinition.decode(from: Data(legacy.utf8))
        #expect(decoded.display == nil)
        #expect(try jsonObject(of: decoded)["display"] == nil)
    }

    @Test("display round-trips through encoding and decoding")
    func displayRoundTrips() throws {
        let original = makeDefinition(display: DisplayDefinition(width: 1600, height: 900))
        let data = try original.encoded()

        let json = try jsonObject(of: original)
        let display = try #require(json["display"] as? [String: Any])
        #expect(display["width"] as? Int == 1600)
        #expect(display["height"] as? Int == 900)

        let decoded = try VMDefinition.decode(from: data)
        #expect(decoded == original)
        #expect(decoded.display == DisplayDefinition(width: 1600, height: 900))
    }

    @Test("retinaDisplay omits the key when nil and round-trips true/false")
    func retinaDisplayRoundTrips() throws {
        var def = makeDefinition(display: nil)
        #expect(try jsonObject(of: def)["retinaDisplay"] == nil)

        def.retinaDisplay = false
        let encodedFalse = try def.encoded()
        #expect(try jsonObject(of: def)["retinaDisplay"] as? Bool == false)
        #expect(try VMDefinition.decode(from: encodedFalse).retinaDisplay == false)

        def.retinaDisplay = true
        let encodedTrue = try def.encoded()
        #expect(try VMDefinition.decode(from: encodedTrue).retinaDisplay == true)
    }
}

// MARK: - Validation

@Suite("VMDefinition display validation")
struct VMDefinitionDisplayValidationTests {

    @Test("sizes inside the frame limits are accepted")
    func acceptedSizes() throws {
        let sizes = [(320, 240), (1280, 720), (1920, 1080), (3840, 2160), (7680, 4320)]
        for (width, height) in sizes {
            let definition = makeDefinition(display: DisplayDefinition(width: width, height: height))
            try definition.validate()
        }
    }

    @Test("sizes outside the frame limits are rejected")
    func rejectedSizes() {
        let sizes = [
            (0, 0),
            (319, 1080),      // width below 320
            (7688, 4320),     // width above 7680
            (1921, 1080),     // width not a multiple of 8
            (1920, 239),      // height below 240
            (1920, 4321),     // height above 4320
        ]
        for (width, height) in sizes {
            let definition = makeDefinition(display: DisplayDefinition(width: width, height: height))
            #expect(throws: VMDefinitionError.invalidDisplaySize(width: width, height: height)) {
                try definition.validate()
            }
        }
    }

    @Test("decode(from:) rejects a document whose display is out of range")
    func decodeRejectsInvalidDisplay() throws {
        let data = try makeDefinition(display: DisplayDefinition(width: 100, height: 100)).encoded()
        #expect(throws: VMDefinitionError.invalidDisplaySize(width: 100, height: 100)) {
            try VMDefinition.decode(from: data)
        }
    }
}
