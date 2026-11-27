// The app cannot start a Secant VM yet; the factory says so instead of starting QEMU.

import Foundation
import Testing
import IntersectCore
import IntersectRuntime
@testable import IntersectAppModel

@Suite("VMSessionFactory for Secant VMs")
struct SecantSessionFactoryTests {

    @Test("a Secant VM cannot be started from the app yet")
    func secantVMIsUnavailable() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecantSessionFactoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = base.appendingPathComponent("SECANT_EFI.fd")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data("firmware".utf8).write(to: firmware)
        try VMStore(rootDirectory: root).create(VMDefinition(
            name: "win11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        ))
        let factory = VMSessionFactory.live(environment: VMLaunchEnvironment(
            environment: ["INTERSECT_SECANT_FIRMWARE": firmware.path],
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            userID: 501
        ))

        let error = #expect(throws: VMLaunchError.self) {
            _ = try factory.make(VMLaunchRequest(name: "win11"), VMStore(rootDirectory: root))
        }
        #expect(error == .unavailable("Secant VMs cannot be started from the app yet"))
    }
}
