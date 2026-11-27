// The factory makes a SecantVMSession for a Secant VM, with the display the app supplies.

import Foundation
import Testing
import IntersectCore
import IntersectRuntime
@testable import IntersectAppModel

/// Records the names of the bundles the display closure was asked for.
private final class NameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(name)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@Suite("VMSessionFactory for Secant VMs")
struct SecantSessionFactoryTests {

    @Test("a Secant VM gets a SecantVMSession")
    func secantVMGetsSession() throws {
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
        let names = NameBox()
        let factory = VMSessionFactory.live(
            environment: VMLaunchEnvironment(
                environment: ["INTERSECT_SECANT_FIRMWARE": firmware.path],
                fileExists: { FileManager.default.fileExists(atPath: $0) },
                userID: 501
            ),
            secantDisplay: { bundle in
                names.append(bundle.definition.name)
                return nil
            }
        )

        let made = try factory.make(VMLaunchRequest(name: "win11"), VMStore(rootDirectory: root))
        #expect(made.session is SecantVMSession)
        #expect(made.session.name == "win11")
        #expect(names.values == ["win11"])
    }
}
