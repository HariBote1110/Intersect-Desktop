// Tests that the app asks for virtio-gpu graphics when a Secant VM's definition turns 3D on.

import Foundation
import Testing
import IntersectCore
import IntersectQEMU
import IntersectRuntime
@testable import IntersectAppModel

private func makeLaunchRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("SecantVirtioGPU3DLaunchTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func makeSecantLaunchDefinition(name: String, virtioGPU3D: Bool?) -> VMDefinition {
    var definition = VMDefinition(
        name: name,
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 4096,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 8)]
    )
    definition.virtioGPU3D = virtioGPU3D
    return definition
}

@Suite("LibraryModel Secant 3D launch graphics")
@MainActor
struct SecantVirtioGPU3DLaunchTests {

    @Test("a Secant VM with 3D on launches with virtio-gpu graphics")
    func threeDOnRequestsVirtioGPU() throws {
        let root = try makeLaunchRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantLaunchDefinition(name: "win11", virtioGPU3D: true))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: VMSessionFactory { request, _ in
            let session = FakeSession(name: request.name)
            recorder.record(session, request: request)
            return (session, [])
        })
        model.refresh()

        model.start("win11", allowBlankDisk: true)

        let request = try #require(recorder.requests.first)
        #expect(request.graphics == .virtioGPU)
    }

    @Test("a Secant VM with 3D off keeps the default graphics")
    func threeDOffKeepsDefault() throws {
        let root = try makeLaunchRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = VMStore(rootDirectory: root)
        _ = try store.create(makeSecantLaunchDefinition(name: "win11", virtioGPU3D: nil))
        let recorder = SessionRecorder()
        let model = LibraryModel(store: store, sessions: VMSessionFactory { request, _ in
            let session = FakeSession(name: request.name)
            recorder.record(session, request: request)
            return (session, [])
        })
        model.refresh()

        model.start("win11", allowBlankDisk: true)

        let request = try #require(recorder.requests.first)
        #expect(request.graphics == VMLaunchRequest(name: "win11").graphics)
        #expect(request.clipboard == true)
    }
}
