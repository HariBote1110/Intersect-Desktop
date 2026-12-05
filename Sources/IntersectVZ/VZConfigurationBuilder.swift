// Builds a `VZVirtualMachineConfiguration` from a VM bundle.

import Foundation
import IntersectCore
import Virtualization

/// Options that cannot be expressed in the definition document.
public struct VZBuildOptions {
    /// Serial console input and output. Used only when `definition.serialConsole` is true.
    public var serialPort: (read: FileHandle, write: FileHandle)?

    public init(serialPort: (read: FileHandle, write: FileHandle)? = nil) {
        self.serialPort = serialPort
    }
}

/// The first check a definition fails.
public enum VZBuildError: Error, Equatable, Sendable {
    case cpuCountExceedsHost(requested: Int, maximum: Int)
    case memoryExceedsHost(requestedMiB: Int, maximumMiB: Int)
    case diskImageMissing(String)
    case sharedFolderMissing(String)
    case serialPortRequired
    case corruptMachineIdentifier
}

public enum VZConfigurationBuilder {

    /// File names the builder creates inside a bundle.
    private static let machineIdentifierFile = "machine-id"
    private static let efiVariableStoreFile = "efi-vars.fd"

    /// Builds and validates a configuration, throwing the first check that fails.
    public static func makeConfiguration(
        for bundle: VMBundle,
        options: VZBuildOptions = VZBuildOptions()
    ) throws -> VZVirtualMachineConfiguration {
        let definition = bundle.definition

        try definition.validate()
        try checkHostLimits(for: definition)
        try checkDiskImages(for: bundle)
        try checkSharedFolders(for: definition)
        if definition.serialConsole, options.serialPort == nil {
            throw VZBuildError.serialPortRequired
        }

        let configuration = VZVirtualMachineConfiguration()
        configuration.cpuCount = definition.cpuCount
        configuration.memorySize = UInt64(definition.memoryMiB) * 1024 * 1024
        configuration.platform = try makePlatform(for: bundle)
        configuration.bootLoader = try makeBootLoader(for: bundle)
        configuration.storageDevices = try makeStorageDevices(for: bundle)
        configuration.networkDevices = [makeNetworkDevice()]
        configuration.directorySharingDevices = makeDirectorySharingDevices(for: definition)
        configuration.consoleDevices = [makeConsoleDevice()]
        configuration.graphicsDevices = [makeGraphicsDevice()]
        configuration.audioDevices = [makeAudioDevice()]
        configuration.keyboards = [VZUSBKeyboardConfiguration()]
        configuration.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        configuration.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        if definition.serialConsole, let serialPort = options.serialPort {
            configuration.serialPorts = [makeSerialPort(read: serialPort.read, write: serialPort.write)]
        } else {
            configuration.serialPorts = []
        }

        return configuration
    }

    // MARK: - Checks

    private static func checkHostLimits(for definition: VMDefinition) throws {
        let maximumCPUCount = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        guard definition.cpuCount <= maximumCPUCount else {
            throw VZBuildError.cpuCountExceedsHost(requested: definition.cpuCount, maximum: maximumCPUCount)
        }

        let maximumMemorySize = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        // 64 ビットであふれる値でもクラッシュせず、ホスト超過として扱う。
        let (memorySize, overflowed) = UInt64(definition.memoryMiB).multipliedReportingOverflow(by: 1024 * 1024)
        guard !overflowed, memorySize <= maximumMemorySize else {
            throw VZBuildError.memoryExceedsHost(
                requestedMiB: definition.memoryMiB,
                maximumMiB: Int(maximumMemorySize / (1024 * 1024))
            )
        }
    }

    private static func checkDiskImages(for bundle: VMBundle) throws {
        for disk in bundle.definition.disks {
            let url = bundle.diskURL(for: disk)
            var isDirectory: ObjCBool = false
            // 存在しない、またはディレクトリなら通常ファイルとして無い。
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                throw VZBuildError.diskImageMissing(url.path)
            }
        }
    }

    private static func checkSharedFolders(for definition: VMDefinition) throws {
        for folder in definition.sharedFolders {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.hostPath, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw VZBuildError.sharedFolderMissing(folder.hostPath)
            }
        }
    }

    // MARK: - Platform and boot loader

    private static func makePlatform(for bundle: VMBundle) throws -> VZGenericPlatformConfiguration {
        let identifierURL = bundle.url.appendingPathComponent(machineIdentifierFile)

        let identifier: VZGenericMachineIdentifier
        if let data = try? Data(contentsOf: identifierURL) {
            guard let restored = VZGenericMachineIdentifier(dataRepresentation: data) else {
                // 黙って作り直すとゲストからは別のマシンに見えるため。
                throw VZBuildError.corruptMachineIdentifier
            }
            identifier = restored
        } else {
            let created = VZGenericMachineIdentifier()
            try created.dataRepresentation.write(to: identifierURL, options: .atomic)
            identifier = created
        }

        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = identifier
        return platform
    }

    private static func makeBootLoader(for bundle: VMBundle) throws -> VZEFIBootLoader {
        let variableStoreURL = bundle.url.appendingPathComponent(efiVariableStoreFile)

        let variableStore: VZEFIVariableStore
        if FileManager.default.fileExists(atPath: variableStoreURL.path) {
            variableStore = VZEFIVariableStore(url: variableStoreURL)
        } else {
            variableStore = try VZEFIVariableStore(creatingVariableStoreAt: variableStoreURL)
        }

        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = variableStore
        return bootLoader
    }

    // MARK: - Devices

    private static func makeStorageDevices(for bundle: VMBundle) throws -> [VZStorageDeviceConfiguration] {
        try bundle.definition.disks.map { disk in
            let attachment = try VZDiskImageStorageDeviceAttachment(
                url: bundle.diskURL(for: disk),
                readOnly: disk.readOnly
            )
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
    }

    private static func makeNetworkDevice() -> VZNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        device.attachment = VZNATNetworkDeviceAttachment()
        return device
    }

    private static func makeDirectorySharingDevices(for definition: VMDefinition) -> [VZDirectorySharingDeviceConfiguration] {
        definition.sharedFolders.map { folder in
            let sharedDirectory = VZSharedDirectory(
                url: URL(fileURLWithPath: folder.hostPath),
                readOnly: folder.readOnly
            )
            let device = VZVirtioFileSystemDeviceConfiguration(tag: folder.tag)
            device.share = VZSingleDirectoryShare(directory: sharedDirectory)
            return device
        }
    }

    private static func makeSerialPort(read: FileHandle, write: FileHandle) -> VZSerialPortConfiguration {
        let device = VZVirtioConsoleDeviceSerialPortConfiguration()
        device.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: read,
            fileHandleForWriting: write
        )
        return device
    }

    private static func makeConsoleDevice() -> VZConsoleDeviceConfiguration {
        let attachment = VZSpiceAgentPortAttachment()
        attachment.sharesClipboard = true

        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        port.attachment = attachment

        let console = VZVirtioConsoleDeviceConfiguration()
        console.ports[0] = port
        return console
    }

    private static func makeGraphicsDevice() -> VZGraphicsDeviceConfiguration {
        let scanout = VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1920, heightInPixels: 1080)
        let device = VZVirtioGraphicsDeviceConfiguration()
        device.scanouts = [scanout]
        return device
    }

    private static func makeAudioDevice() -> VZAudioDeviceConfiguration {
        let outputStream = VZVirtioSoundDeviceOutputStreamConfiguration()
        outputStream.sink = VZHostAudioOutputStreamSink()

        let inputStream = VZVirtioSoundDeviceInputStreamConfiguration()
        inputStream.source = VZHostAudioInputStreamSource()

        let device = VZVirtioSoundDeviceConfiguration()
        device.streams = [outputStream, inputStream]
        return device
    }
}
