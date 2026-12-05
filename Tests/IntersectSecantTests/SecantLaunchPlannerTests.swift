// Tests for SecantLaunchPlanner: a VM bundle plus launch options becomes a SecantMachineConfiguration.

import Foundation
import Testing
import IntersectCore
import SecantMachine
@testable import IntersectSecant

// MARK: - Helpers

/// A throwaway directory that the test removes afterwards.
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("SecantLaunchPlannerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// The reference Windows VM: Intersect backend, 4 vCPUs, 8 GiB, one disk, NAT.
private func makeDefinition(
    name: String = "win11",
    guest: GuestOS = .windowsARM,
    backend: VMBackend = .intersect,
    cpuCount: Int = 4,
    memoryMiB: Int = 8192,
    disks: [DiskDefinition] = [DiskDefinition(path: "disks/system.img", sizeGiB: 64)],
    sharedFolders: [SharedFolderDefinition] = [],
    serialConsole: Bool = false
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: guest,
        backend: backend,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks,
        sharedFolders: sharedFolders,
        serialConsole: serialConsole
    )
}

/// A bundle created through `VMStore`. Its `secant/SECANT_EFI.fd` is written unless `firmware` is false.
private func makeBundle(
    in base: URL,
    definition: VMDefinition = makeDefinition(),
    firmware: Bool = true
) throws -> VMBundle {
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    let bundle = try store.create(definition)
    if firmware {
        let secant = bundle.url.appendingPathComponent("secant", isDirectory: true)
        try FileManager.default.createDirectory(at: secant, withIntermediateDirectories: true)
        try Data("firmware".utf8).write(to: secant.appendingPathComponent("SECANT_EFI.fd"))
    }
    return bundle
}

/// The configuration the reference Windows VM produces with default options, built field by field.
private func referenceConfiguration(for bundle: VMBundle) -> SecantMachineConfiguration {
    var expected = SecantMachineConfiguration()
    expected.firmwarePath = bundle.url.appendingPathComponent("secant/SECANT_EFI.fd").path
    expected.varsPath = bundle.url.appendingPathComponent("secant/efi-vars.fd").path
    expected.memoryMiB = 8192
    expected.cpuCount = 4
    expected.nvmePath = bundle.url.appendingPathComponent("disks/system.img").path
    expected.nvmeReadOnly = false
    expected.usbInput = true
    expected.audio = true
    expected.usbNet = true
    expected.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
    expected.gpuBootFramebuffer = true
    expected.displaySize = SecantDisplaySize(width: 1920, height: 1080)
    expected.tpmStateURL = bundle.url.appendingPathComponent("secant/tpm-state.bin")
    return expected
}

/// The error `makePlan` throws, or nil when it succeeds.
private func planError(bundle: VMBundle, options: SecantLaunchOptions = SecantLaunchOptions()) -> Error? {
    do {
        _ = try SecantLaunchPlanner.makePlan(bundle: bundle, options: options)
        return nil
    } catch {
        return error
    }
}

private func plan(bundle: VMBundle, options: SecantLaunchOptions = SecantLaunchOptions()) throws -> SecantLaunchPlan {
    try SecantLaunchPlanner.makePlan(bundle: bundle, options: options)
}

// MARK: - Tests

@Suite("SecantLaunchPlanner")
struct SecantLaunchPlannerTests {

    @Test("the reference Windows VM maps every field to the configuration")
    func referenceMapping() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)

        let result = try plan(bundle: bundle)

        #expect(result.configuration == referenceConfiguration(for: bundle))
        #expect(result.warnings.isEmpty)
    }

    @Test("the TPM state path is the bundle's secant/tpm-state.bin, even before the file exists")
    func tpmStatePath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.tpmStateURL?.path == bundle.url.appendingPathComponent("secant/tpm-state.bin").path)
        #expect(!FileManager.default.fileExists(atPath: bundle.url.appendingPathComponent("secant/tpm-state.bin").path))
    }

    @Test("a relative disk path resolves inside the bundle")
    func relativeDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.nvmePath == bundle.url.appendingPathComponent("disks/system.img").path)
    }

    @Test("an absolute disk path is used as it is")
    func absoluteDiskPath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let definition = makeDefinition(disks: [DiskDefinition(path: "/Volumes/Data/win.img", sizeGiB: 64)])
        let bundle = try makeBundle(in: base, definition: definition)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.nvmePath == "/Volumes/Data/win.img")
    }

    @Test("a read-only disk sets nvmeReadOnly")
    func readOnlyDisk() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let definition = makeDefinition(
            disks: [DiskDefinition(path: "disks/system.img", sizeGiB: 64, readOnly: true)]
        )
        let bundle = try makeBundle(in: base, definition: definition)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.nvmeReadOnly)
    }

    @Test("ramfb sets neither virtio-gpu nor the boot framebuffer, and keeps the display size")
    func ramfbGraphics() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.graphics = .ramfb
        options.displaySize = SecantDisplaySize(width: 1280, height: 720)

        let result = try plan(bundle: bundle, options: options)

        var expected = referenceConfiguration(for: bundle)
        expected.virtioGPUSize = nil
        expected.gpuBootFramebuffer = false
        expected.displaySize = SecantDisplaySize(width: 1280, height: 720)
        #expect(result.configuration == expected)
    }

    @Test("virtio-gpu uses the requested display size for both the device and the frame")
    func virtioGPUCustomSize() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.displaySize = SecantDisplaySize(width: 2560, height: 1440)

        let result = try plan(bundle: bundle, options: options)

        #expect(result.configuration.virtioGPUSize == SecantDisplaySize(width: 2560, height: 1440))
        #expect(result.configuration.displaySize == SecantDisplaySize(width: 2560, height: 1440))
        #expect(result.configuration.gpuBootFramebuffer)
    }

    @Test("one install medium becomes the USB CD-ROM")
    func installMedia() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.installMedia = [URL(fileURLWithPath: "/Volumes/ISO/Win11.iso")]

        let result = try plan(bundle: bundle, options: options)

        #expect(result.configuration.usbCDROMPath == "/Volumes/ISO/Win11.iso")
    }

    @Test("the answer media becomes a second USB CD-ROM, after the install medium")
    func answerMedia() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.installMedia = [URL(fileURLWithPath: "/Volumes/ISO/Win11.iso")]
        options.answerMedia = URL(fileURLWithPath: "/tmp/answer.iso")

        let result = try plan(bundle: bundle, options: options)

        #expect(result.configuration.usbCDROMPath == "/Volumes/ISO/Win11.iso")
        #expect(result.configuration.usbAnswerMediaPath == "/tmp/answer.iso")
    }

    @Test("no answer media leaves the second CD-ROM out")
    func noAnswerMedia() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.usbAnswerMediaPath == nil)
    }

    @Test("the clipboard option is passed through")
    func clipboard() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.clipboard = true

        let result = try plan(bundle: bundle, options: options)

        #expect(result.configuration.clipboard)
    }

    @Test("a shared folder tagged share maps to the share path without a tag warning")
    func sharedFolderWithShareTag() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let definition = makeDefinition(
            sharedFolders: [SharedFolderDefinition(tag: "share", hostPath: "/Users/yuki/Shared", readOnly: true)]
        )
        let bundle = try makeBundle(in: base, definition: definition)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.sharePath == "/Users/yuki/Shared")
        #expect(result.configuration.shareReadOnly)
        #expect(result.warnings.isEmpty)
    }

    @Test("a shared folder with another tag warns that the guest sees the tag share")
    func sharedFolderWithOtherTagWarns() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let definition = makeDefinition(
            sharedFolders: [SharedFolderDefinition(tag: "docs", hostPath: "/Users/yuki/Docs")]
        )
        let bundle = try makeBundle(in: base, definition: definition)

        let result = try plan(bundle: bundle)

        #expect(result.configuration.sharePath == "/Users/yuki/Docs")
        #expect(result.warnings.count == 1)
        #expect(result.warnings.contains { $0.contains("docs") && $0.contains("share") })
    }

    @Test("a serial console has no Secant equivalent and is reported as a warning")
    func serialConsoleWarns() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, definition: makeDefinition(serialConsole: true))

        let result = try plan(bundle: bundle)

        #expect(result.warnings.count == 1)
    }

    @Test("a plan made after prepare starts from the prepared firmware")
    func planAfterPrepare() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, firmware: false)
        let source = base.appendingPathComponent("SECANT_EFI.fd")
        try Data("firmware".utf8).write(to: source)
        try SecantBundlePreparer.prepare(bundle: bundle, tools: SecantToolPaths(firmware: source))

        let result = try plan(bundle: bundle)

        #expect(result.configuration.firmwarePath == bundle.url.appendingPathComponent("secant/SECANT_EFI.fd").path)
    }

    // MARK: errors

    @Test("a backend other than intersect is refused, naming the backend")
    func wrongBackend() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, definition: makeDefinition(backend: .qemu))

        #expect(planError(bundle: bundle) as? SecantBackendError == .wrongBackend("qemu"))
    }

    @Test("a Linux guest is refused until Linux runs on Secant")
    func unsupportedGuest() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, definition: makeDefinition(guest: .linuxARM))

        #expect(planError(bundle: bundle) as? SecantBackendError == .unsupportedGuest("linux-arm"))
    }

    @Test("the backend is checked before the firmware")
    func backendComesFirst() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, definition: makeDefinition(backend: .qemu), firmware: false)

        #expect(planError(bundle: bundle) as? SecantBackendError == .wrongBackend("qemu"))
    }

    @Test("a missing secant/SECANT_EFI.fd is reported as not prepared")
    func firmwareNotPrepared() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, firmware: false)

        #expect(planError(bundle: bundle) as? SecantBackendError == .notPrepared("secant/SECANT_EFI.fd"))
    }

    @Test("a definition with no disks is refused by schema validation, already when the store creates it")
    func noDisks() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        #expect(throws: VMDefinitionError.noDisks) {
            try makeBundle(in: base, definition: makeDefinition(disks: []))
        }
    }

    @Test("two disks are refused, naming the count")
    func tooManyDisks() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let disks = [
            DiskDefinition(path: "disks/a.img", sizeGiB: 64),
            DiskDefinition(path: "disks/b.img", sizeGiB: 64)
        ]
        let bundle = try makeBundle(in: base, definition: makeDefinition(disks: disks))

        #expect(planError(bundle: bundle) as? SecantBackendError == .tooManyDisks(2))
    }

    @Test("two install media are refused, naming the count")
    func tooManyInstallMedia() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base)
        var options = SecantLaunchOptions()
        options.installMedia = [URL(fileURLWithPath: "/a.iso"), URL(fileURLWithPath: "/b.iso")]

        #expect(planError(bundle: bundle, options: options) as? SecantBackendError == .tooManyInstallMedia(2))
    }

    @Test("two shared folders are refused, naming the count")
    func tooManySharedFolders() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let folders = [
            SharedFolderDefinition(tag: "share", hostPath: "/a"),
            SharedFolderDefinition(tag: "share2", hostPath: "/b")
        ]
        let bundle = try makeBundle(in: base, definition: makeDefinition(sharedFolders: folders))

        #expect(planError(bundle: bundle) as? SecantBackendError == .tooManySharedFolders(2))
    }

    @Test("a configuration Secant refuses is reported as invalid, with Secant's own text")
    func invalidConfiguration() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, definition: makeDefinition(cpuCount: 9))

        #expect(
            planError(bundle: bundle) as? SecantBackendError
                == .invalidConfiguration(String(describing: SecantConfigurationError.cpuCountOutOfRange(9)))
        )
    }

    @Test("not-prepared errors name the bundle path relative to secant")
    func notPreparedDescription() {
        let text = SecantBackendError.notPrepared("secant/SECANT_EFI.fd").description
        #expect(text.contains("secant/SECANT_EFI.fd"))
    }
}
