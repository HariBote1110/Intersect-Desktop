import Foundation
import Testing
import IntersectCore

// MARK: - Helpers

private func makeGPUDefinition(virtioGPU3D: Bool? = nil) -> VMDefinition {
    var definition = VMDefinition(
        name: "win11",
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 64)]
    )
    definition.virtioGPU3D = virtioGPU3D
    return definition
}

private func gpuJSONObject(of definition: VMDefinition) throws -> [String: Any] {
    let data = try definition.encoded()
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

// MARK: - Coding

@Suite("VMDefinition virtio-gpu 3D coding")
struct VMDefinitionVirtioGPU3DTests {

    @Test("a definition without virtioGPU3D omits the key and re-encodes byte-identically")
    func absentKeyRoundTripsIdentically() throws {
        let original = makeGPUDefinition(virtioGPU3D: nil)
        let data = try original.encoded()
        let decoded = try VMDefinition.decode(from: data)

        #expect(decoded.virtioGPU3D == nil)
        #expect(try gpuJSONObject(of: original)["virtioGPU3D"] == nil)
        #expect(try decoded.encoded() == data)
    }

    @Test("a document written before virtioGPU3D existed decodes with the flag nil")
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
        #expect(decoded.virtioGPU3D == nil)
        #expect(try gpuJSONObject(of: decoded)["virtioGPU3D"] == nil)
    }

    @Test("virtioGPU3D round-trips through encoding and decoding")
    func flagRoundTrips() throws {
        let original = makeGPUDefinition(virtioGPU3D: true)
        let json = try gpuJSONObject(of: original)
        #expect(json["virtioGPU3D"] as? Bool == true)

        let decoded = try VMDefinition.decode(from: try original.encoded())
        #expect(decoded.virtioGPU3D == true)
    }

    @Test("an explicit false is kept in the document")
    func explicitFalseRoundTrips() throws {
        let original = makeGPUDefinition(virtioGPU3D: false)
        let decoded = try VMDefinition.decode(from: try original.encoded())
        #expect(decoded.virtioGPU3D == false)
    }
}
