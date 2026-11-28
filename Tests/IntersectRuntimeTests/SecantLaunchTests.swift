// Tests for the `.intersect` path of VMLauncher.prepare and the Secant firmware lookup.

import Foundation
import Testing
import IntersectCore
import IntersectQEMU
import IntersectSecant
@testable import IntersectRuntime

/// Writes a firmware image into `directory` and returns its URL.
private func makeFirmwareFile(in directory: URL) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("SECANT_EFI.fd")
    try Data("firmware".utf8).write(to: url)
    return url
}

/// The real file system, with `INTERSECT_SECANT_FIRMWARE` set to `firmware` when given.
private func secantEnvironment(firmware: String?) -> VMLaunchEnvironment {
    VMLaunchEnvironment(
        environment: firmware.map { ["INTERSECT_SECANT_FIRMWARE": $0] } ?? [:],
        fileExists: { FileManager.default.fileExists(atPath: $0) },
        userID: 501
    )
}

private let missingFirmwareText = "the Secant firmware is missing; set INTERSECT_SECANT_FIRMWARE to SECANT_EFI.fd"

@Suite("VMLaunchRequest answer media")
struct VMLaunchRequestAnswerMediaTests {
    @Test("the answer media defaults to none, so existing callers compile and mean the same")
    func defaultsToNone() {
        #expect(VMLaunchRequest(name: "win11").answerMedia == nil)
        #expect(VMLaunchRequest(name: "win11", installMedia: [URL(fileURLWithPath: "/a.iso")]).answerMedia == nil)
    }

    @Test("prepareSecant passes the answer media to the Secant configuration")
    func reachesConfiguration() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = try makeFirmwareFile(in: base.appendingPathComponent("fw", isDirectory: true))
        _ = try makeVM(in: root, backend: .intersect)
        let answer = base.appendingPathComponent("answer.iso")
        try Data("answer".utf8).write(to: answer)

        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11", answerMedia: answer),
            store: VMStore(rootDirectory: root),
            environment: secantEnvironment(firmware: firmware.path)
        )

        guard case .secant(let plan) = preparation.plan else {
            Issue.record("expected a Secant plan")
            return
        }
        #expect(plan.configuration.usbAnswerMediaPath == answer.path)
    }
}

@Suite("VMLauncher.prepare for the intersect backend")
struct VMLauncherSecantPrepareTests {

    @Test("an intersect VM is prepared into a Secant plan with its files")
    func secantPlan() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = try makeFirmwareFile(in: base.appendingPathComponent("fw", isDirectory: true))
        let bundle = try makeVM(in: root, backend: .intersect)
        let iso = base.appendingPathComponent("install.iso")
        try Data("iso".utf8).write(to: iso)

        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11", installMedia: [iso], graphics: .virtioGPU, clipboard: true),
            store: VMStore(rootDirectory: root),
            environment: secantEnvironment(firmware: firmware.path)
        )

        guard case .secant(let plan) = preparation.plan else {
            Issue.record("expected a Secant plan, got \(preparation.plan)")
            return
        }
        let secant = bundle.url.appendingPathComponent("secant", isDirectory: true)
        #expect(plan.configuration.firmwarePath == secant.appendingPathComponent("SECANT_EFI.fd").path)
        #expect(plan.configuration.varsPath == secant.appendingPathComponent("efi-vars.fd").path)
        #expect(plan.configuration.nvmePath == bundle.diskURL(for: bundle.definition.disks[0]).path)
        #expect(plan.configuration.memoryMiB == 2048)
        #expect(plan.configuration.cpuCount == 2)
        #expect(plan.configuration.usbCDROMPath == iso.path)
        #expect(plan.configuration.virtioGPUSize != nil)
        #expect(plan.configuration.gpuBootFramebuffer)
        #expect(plan.configuration.clipboard)
        #expect(preparation.warnings == plan.warnings)
        #expect(!preparation.warnings.contains { $0.contains("TPM") })
        #expect(plan.configuration.tpmStateURL?.lastPathComponent == "tpm-state.bin")
        #expect(FileManager.default.fileExists(atPath: plan.configuration.firmwarePath ?? ""))
    }

    @Test("ramfb graphics leave the virtio-gpu settings off")
    func ramfbGraphics() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = try makeFirmwareFile(in: base.appendingPathComponent("fw", isDirectory: true))
        try makeVM(in: root, backend: .intersect)

        let preparation = try VMLauncher.prepare(
            VMLaunchRequest(name: "win11", graphics: .ramfb),
            store: VMStore(rootDirectory: root),
            environment: secantEnvironment(firmware: firmware.path)
        )

        guard case .secant(let plan) = preparation.plan else {
            Issue.record("expected a Secant plan")
            return
        }
        #expect(plan.configuration.virtioGPUSize == nil)
        #expect(!plan.configuration.gpuBootFramebuffer)
        #expect(!plan.configuration.clipboard)
        #expect(plan.configuration.usbCDROMPath == nil)
    }

    @Test("without any firmware the Secant launch is unavailable and says how to fix it")
    func missingFirmware() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        try makeVM(in: root, backend: .intersect)

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: VMLaunchEnvironment(environment: [:], fileExists: { _ in false }, userID: 501)
            )
        }
        #expect(error == .unavailable(missingFirmwareText))
    }

    @Test("a second disk is a failed launch, worded as the planner words it")
    func tooManyDisks() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = try makeFirmwareFile(in: base.appendingPathComponent("fw", isDirectory: true))
        let definition = VMDefinition(
            name: "win11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 2,
            memoryMiB: 2048,
            disks: [
                DiskDefinition(path: "disk.img", sizeGiB: 1),
                DiskDefinition(path: "data.img", sizeGiB: 1)
            ]
        )
        try VMStore(rootDirectory: root).create(definition)

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: secantEnvironment(firmware: firmware.path)
            )
        }
        #expect(error == .failed(SecantBackendError.tooManyDisks(2).description))
    }

    @Test("a guest other than Windows is unavailable on Secant")
    func unsupportedGuest() throws {
        let base = try makeTemporaryBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root", isDirectory: true)
        let firmware = try makeFirmwareFile(in: base.appendingPathComponent("fw", isDirectory: true))
        try makeVM(in: root, guest: .linuxARM, backend: .intersect)

        let error = #expect(throws: VMLaunchError.self) {
            try VMLauncher.prepare(
                VMLaunchRequest(name: "win11"),
                store: VMStore(rootDirectory: root),
                environment: secantEnvironment(firmware: firmware.path)
            )
        }
        #expect(error == .unavailable(SecantBackendError.unsupportedGuest(GuestOS.linuxARM.rawValue).description))
    }
}

@Suite("Secant firmware lookup")
struct SecantFirmwareLookupTests {

    private func lookup(
        _ values: [String: String] = [:],
        existing: Set<String>
    ) throws -> URL {
        let environment = VMLaunchEnvironment(
            environment: values,
            fileExists: { existing.contains($0) },
            userID: 501
        )
        let tools = try VMLauncher.secantToolPaths(
            environment: environment,
            resourceDirectory: URL(fileURLWithPath: "/bundle/res"),
            executableDirectory: URL(fileURLWithPath: "/bin/dir")
        )
        return tools.firmware
    }

    @Test("INTERSECT_SECANT_FIRMWARE wins over the bundled copies")
    func environmentFirst() throws {
        let firmware = try lookup(
            ["INTERSECT_SECANT_FIRMWARE": "/opt/fw/SECANT_EFI.fd"],
            existing: ["/opt/fw/SECANT_EFI.fd", "/bundle/res/SECANT_EFI.fd", "/bin/dir/SECANT_EFI.fd"]
        )
        #expect(firmware.path == "/opt/fw/SECANT_EFI.fd")
    }

    @Test("an empty INTERSECT_SECANT_FIRMWARE is ignored")
    func emptyEnvironment() throws {
        let firmware = try lookup(
            ["INTERSECT_SECANT_FIRMWARE": ""],
            existing: ["/bundle/res/SECANT_EFI.fd"]
        )
        #expect(firmware.path == "/bundle/res/SECANT_EFI.fd")
    }

    @Test("a set INTERSECT_SECANT_FIRMWARE that does not exist falls through")
    func missingEnvironmentFile() throws {
        let firmware = try lookup(
            ["INTERSECT_SECANT_FIRMWARE": "/opt/gone/SECANT_EFI.fd"],
            existing: ["/bin/dir/SECANT_EFI.fd"]
        )
        #expect(firmware.path == "/bin/dir/SECANT_EFI.fd")
    }

    @Test("the resource bundle is searched before the executable's folder")
    func resourceBeforeExecutable() throws {
        let firmware = try lookup(
            existing: ["/bundle/res/SECANT_EFI.fd", "/bin/dir/SECANT_EFI.fd"]
        )
        #expect(firmware.path == "/bundle/res/SECANT_EFI.fd")
    }

    @Test("the executable's folder is used when nothing else has the firmware")
    func executableFolder() throws {
        let firmware = try lookup(existing: ["/bin/dir/SECANT_EFI.fd"])
        #expect(firmware.path == "/bin/dir/SECANT_EFI.fd")
    }

    @Test("no firmware anywhere is unavailable")
    func none() {
        let environment = VMLaunchEnvironment(environment: [:], fileExists: { _ in false }, userID: 501)
        let error = #expect(throws: VMLaunchError.self) {
            _ = try VMLauncher.secantToolPaths(
                environment: environment,
                resourceDirectory: URL(fileURLWithPath: "/bundle/res"),
                executableDirectory: URL(fileURLWithPath: "/bin/dir")
            )
        }
        #expect(error == .unavailable(missingFirmwareText))
    }
}
