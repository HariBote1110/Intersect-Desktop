// Turns a VM bundle and launch options into the configuration Secant boots from.

import Foundation
import IntersectCore
import SecantMachine

/// The display device Secant is given.
public enum SecantGraphics: String, Sendable, Equatable {
    case ramfb
    case virtioGPU = "virtio-gpu"
}

/// Options that cannot be expressed in the definition document.
public struct SecantLaunchOptions: Sendable, Equatable {
    /// ISO images; Secant accepts at most one, attached as a USB CD-ROM.
    public var installMedia: [URL]
    /// The answer media: a read only image attached as a second USB CD-ROM, after the
    /// install medium. Nil when the VM has none.
    public var answerMedia: URL?
    public var graphics: SecantGraphics
    /// The frame size: the virtio-gpu preferred size, or the ramfb frame.
    public var displaySize: SecantDisplaySize
    public var clipboard: Bool

    public init(
        installMedia: [URL] = [],
        answerMedia: URL? = nil,
        graphics: SecantGraphics = .virtioGPU,
        displaySize: SecantDisplaySize = SecantDisplaySize(width: 1920, height: 1080),
        clipboard: Bool = false
    ) {
        self.installMedia = installMedia
        self.answerMedia = answerMedia
        self.graphics = graphics
        self.displaySize = displaySize
        self.clipboard = clipboard
    }
}

/// The configuration to boot, and the settings that were ignored, explained in English.
public struct SecantLaunchPlan: Sendable, Equatable {
    public var configuration: SecantMachineConfiguration
    public var warnings: [String]

    public init(configuration: SecantMachineConfiguration, warnings: [String]) {
        self.configuration = configuration
        self.warnings = warnings
    }
}

public enum SecantLaunchPlanner {

    private static let serialConsoleWarning =
        "Secant has no serial console; serialConsole is ignored."

    /// Builds the configuration without starting anything.
    ///
    /// - Parameters:
    ///   - environment: read for `INTERSECT_GPU_DEPS` when the definition asks for 3D.
    ///   - resourcesURL: the app's resources folder, searched for `gpu-deps` when 3D is on.
    ///   - fileExists: the existence check for the renderer library; injected by tests.
    ///
    /// - Throws: the first of `VMDefinitionError` (from `validate()`), `.wrongBackend`,
    ///   `.unsupportedGuest`, `.notPrepared("secant/SECANT_EFI.fd")`, the disk, install-media
    ///   and shared-folder count errors, `.virtioGPU3DNeedsVirtioGPU`, `.gpuDepsNotFound`,
    ///   or `.invalidConfiguration`.
    public static func makePlan(
        bundle: VMBundle,
        options: SecantLaunchOptions,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        resourcesURL: URL? = Bundle.main.resourceURL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws -> SecantLaunchPlan {
        let definition = bundle.definition

        // 1. Schema validation.
        try definition.validate()

        // 2. Backend and guest.
        guard definition.backend == .intersect else {
            throw SecantBackendError.wrongBackend(definition.backend.rawValue)
        }
        guard definition.guest == .windowsARM else {
            throw SecantBackendError.unsupportedGuest(definition.guest.rawValue)
        }

        // 3. Firmware must have been copied in by the preparer. Its kind is judged without following links.
        let secantDirectory = bundle.url.appendingPathComponent("secant", isDirectory: true)
        let firmware = secantDirectory.appendingPathComponent("SECANT_EFI.fd")
        guard SecantBundlePreparer.itemKind(at: firmware) == .typeRegular else {
            throw SecantBackendError.notPrepared("secant/SECANT_EFI.fd")
        }

        // 4. Disk: exactly one, read from the bundle or from its absolute path.
        let disk: DiskDefinition
        switch definition.disks.count {
        case 1:
            disk = definition.disks[0]
        case 0:
            throw SecantBackendError.noDisk
        case let count:
            throw SecantBackendError.tooManyDisks(count)
        }

        // 5. Install media and shared folders: at most one each.
        guard options.installMedia.count <= 1 else {
            throw SecantBackendError.tooManyInstallMedia(options.installMedia.count)
        }
        let folders = definition.sharedFolders
        guard folders.count <= 1 else {
            throw SecantBackendError.tooManySharedFolders(folders.count)
        }

        var warnings: [String] = []

        var configuration = SecantMachineConfiguration()
        configuration.firmwarePath = firmware.path
        configuration.varsPath = secantDirectory.appendingPathComponent("efi-vars.fd").path
        // Every launch has a TPM. A missing file means Secant manufactures one on first start.
        configuration.tpmStateURL = secantDirectory.appendingPathComponent("tpm-state.bin")
        configuration.memoryMiB = UInt64(definition.memoryMiB)
        configuration.cpuCount = definition.cpuCount
        configuration.nvmePath = bundle.diskURL(for: disk).path
        configuration.nvmeReadOnly = disk.readOnly
        configuration.usbCDROMPath = options.installMedia.first?.path
        configuration.usbAnswerMediaPath = options.answerMedia?.path
        configuration.usbInput = true
        configuration.audio = true

        // Exhaustive over NetworkMode, so a new mode fails to compile here.
        switch definition.network.mode {
        case .nat:
            configuration.usbNet = true
        }

        // The definition's display (when set) overrides the launch option's frame size.
        let frameSize = definition.display.map {
            SecantDisplaySize(width: UInt32($0.width), height: UInt32($0.height))
        } ?? options.displaySize

        switch options.graphics {
        case .ramfb:
            if definition.virtioGPU3D == true {
                throw SecantBackendError.virtioGPU3DNeedsVirtioGPU
            }
        case .virtioGPU:
            configuration.virtioGPUSize = frameSize
            configuration.gpuBootFramebuffer = true
            if definition.virtioGPU3D == true {
                configuration.virtioGPU3D = true
                configuration.gpuDepsPrefix = try GPUDepsResolver.resolve(
                    environment: environment,
                    resourcesURL: resourcesURL,
                    fileExists: fileExists
                )
            }
        }
        configuration.displaySize = frameSize
        configuration.retinaDisplay = definition.retinaDisplay ?? true
        configuration.clipboard = options.clipboard

        if let folder = folders.first {
            configuration.sharePath = folder.hostPath
            configuration.shareReadOnly = folder.readOnly
            if folder.tag != "share" {
                warnings.append(
                    "the guest sees the virtio-fs tag \"share\", not \"\(folder.tag)\""
                )
            }
        }

        if definition.serialConsole {
            warnings.append(serialConsoleWarning)
        }

        // 6. The mapped configuration must pass Secant's own rules.
        do {
            try configuration.validate()
        } catch {
            throw SecantBackendError.invalidConfiguration(String(describing: error))
        }

        return SecantLaunchPlan(configuration: configuration, warnings: warnings)
    }
}
