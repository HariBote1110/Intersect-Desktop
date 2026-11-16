import Foundation
import Testing
import IntersectCore
import IntersectVZ
import Virtualization

// MARK: - Helpers

/// 各テスト専用の一時ディレクトリ。テスト終了時に丸ごと消す。
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("VZConfigurationBuilderTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// `/var` と `/private/var` のような差異で比較が揺れないようにそろえる。
private func normalised(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
}

/// ファイルの同一性。`efi-vars.fd` が作り直されていないことを見るために使う。
private func fileIdentity(_ url: URL) throws -> (fileNumber: Int, modified: Date?) {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue ?? -1
    return (fileNumber, attributes[.modificationDate] as? Date)
}

/// 1 GiB の疎ファイルのディスクを持つバンドルを作る。
private func makeBundle(
    in base: URL,
    name: String = "win11",
    cpuCount: Int = 2,
    memoryMiB: Int = 2048,
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 1)],
    sharedFolders: [SharedFolderDefinition] = [],
    serialConsole: Bool = false
) throws -> VMBundle {
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    let definition = VMDefinition(
        name: name,
        guest: .windowsARM,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks,
        sharedFolders: sharedFolders,
        serialConsole: serialConsole
    )
    return try store.create(definition)
}

/// バンドル外に実在するディレクトリを作り、そのパスを返す（共有フォルダ用）。
private func makeSharedDirectory(_ base: URL, named name: String) throws -> String {
    let url = base.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
}

// MARK: - 構成の中身

@Suite("VZConfigurationBuilder contents")
struct VZConfigurationBuilderContentsTests {

    @Test("CPU count and memory size in bytes come from the definition")
    func cpuAndMemory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, cpuCount: 4, memoryMiB: 8192)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.cpuCount == 4)
        #expect(configuration.memorySize == 8192 * 1024 * 1024)

    }

    @Test("a generic platform's identifier is persisted to machine-id as its data representation")
    func platformAndMachineIdentifierFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        let platform = try #require(configuration.platform as? VZGenericPlatformConfiguration)
        let identifier = platform.machineIdentifier

        let idURL = bundle.url.appendingPathComponent("machine-id")
        #expect(exists(idURL))

        let saved = try Data(contentsOf: idURL)
        #expect(!saved.isEmpty)
        #expect(saved == identifier.dataRepresentation)
    }

    @Test("an EFI boot loader uses efi-vars.fd in the bundle, creating it on first build")
    func efiVariableStoreFile() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        let loader = try #require(configuration.bootLoader as? VZEFIBootLoader)
        let variableStore = try #require(loader.variableStore)

        let expectedURL = bundle.url.appendingPathComponent("efi-vars.fd")
        #expect(exists(expectedURL))
        #expect(normalised(variableStore.url) == normalised(expectedURL))
    }

    @Test("one virtio block device per disk, in definition order, honouring readOnly")
    func storageDevicesFollowDefinitionOrder() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let disks = [
            DiskDefinition(path: "disks/a.img", sizeGiB: 1),
            DiskDefinition(path: "disks/b.img", sizeGiB: 1, readOnly: true),
            DiskDefinition(path: "disks/c.img", sizeGiB: 1)
        ]
        let bundle = try makeBundle(in: base, disks: disks)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.storageDevices.count == disks.count)

        for (definition, device) in zip(disks, configuration.storageDevices) {
            let block = try #require(device as? VZVirtioBlockDeviceConfiguration)
            let attachment = try #require(block.attachment as? VZDiskImageStorageDeviceAttachment)

            let expectedURL = bundle.diskURL(for: definition)
            #expect(normalised(attachment.url) == normalised(expectedURL))
            #expect(attachment.isReadOnly == definition.readOnly)
        }
    }

    @Test("there is exactly one virtio network device attached to NAT")
    func singleNATNetworkDevice() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.networkDevices.count == 1)
        let device = try #require(configuration.networkDevices.first as? VZVirtioNetworkDeviceConfiguration)
        #expect(device.attachment is VZNATNetworkDeviceAttachment)
    }

    @Test("one file system device per shared folder, in definition order, with tag and readOnly")
    func sharedFoldersFollowDefinitionOrder() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let firstPath = try makeSharedDirectory(base, named: "first")
        let secondPath = try makeSharedDirectory(base, named: "second")
        let folders = [
            SharedFolderDefinition(tag: "alpha", hostPath: firstPath),
            SharedFolderDefinition(tag: "beta", hostPath: secondPath, readOnly: true)
        ]
        let bundle = try makeBundle(in: base, sharedFolders: folders)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.directorySharingDevices.count == folders.count)

        for (definition, device) in zip(folders, configuration.directorySharingDevices) {
            let fileSystem = try #require(device as? VZVirtioFileSystemDeviceConfiguration)
            #expect(fileSystem.tag == definition.tag)

            let share = try #require(fileSystem.share as? VZSingleDirectoryShare)
            let directory = share.directory
            #expect(normalised(directory.url) == normalised(URL(fileURLWithPath: definition.hostPath)))
            #expect(directory.isReadOnly == definition.readOnly)
        }
    }

    @Test("no serial port is configured when serialConsole is false")
    func noSerialPortWhenSerialConsoleIsFalse() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, serialConsole: false)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.serialPorts.isEmpty)
    }

    @Test("supplied file handles are ignored when serialConsole is false")
    func serialPortHandlesAreUnusedWhenSerialConsoleIsFalse() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }

        let bundle = try makeBundle(in: base, serialConsole: false)
        let options = VZBuildOptions(serialPort: (read: pipe.fileHandleForReading, write: pipe.fileHandleForWriting))
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle, options: options)

        #expect(configuration.serialPorts.isEmpty)
    }

    @Test("one serial port uses the pipe's file handles when serialConsole is true")
    func serialPortUsesSuppliedFileHandles() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let pipe = Pipe()
        let readingHandle = pipe.fileHandleForReading
        let writingHandle = pipe.fileHandleForWriting
        defer {
            try? readingHandle.close()
            try? writingHandle.close()
        }

        let bundle = try makeBundle(in: base, serialConsole: true)
        let options = VZBuildOptions(serialPort: (read: readingHandle, write: writingHandle))
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle, options: options)

        #expect(configuration.serialPorts.count == 1)
        let serial = try #require(configuration.serialPorts.first as? VZVirtioConsoleDeviceSerialPortConfiguration)
        let attachment = try #require(serial.attachment as? VZFileHandleSerialPortAttachment)

        #expect(attachment.fileHandleForReading === readingHandle)
        #expect(attachment.fileHandleForWriting === writingHandle)
    }

    @Test("a SPICE agent port named spiceAgentPortName shares the clipboard")
    func spiceConsoleSharesClipboard() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.consoleDevices.count == 1)
        let console = try #require(configuration.consoleDevices.first as? VZVirtioConsoleDeviceConfiguration)

        // ポート配列は添字で読む。maximumPortCount を超えた添字は nil を返す。
        let ports = (0..<Int(console.ports.maximumPortCount)).compactMap { console.ports[$0] }
        #expect(ports.count == 1)

        let port = try #require(ports.first)
        #expect(port.name == VZSpiceAgentPortAttachment.spiceAgentPortName)

        let attachment = try #require(port.attachment as? VZSpiceAgentPortAttachment)
        #expect(attachment.sharesClipboard)
    }

    @Test("there is a single virtio graphics device with one 1920x1080 scanout")
    func singleGraphicsScanoutAt1080p() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.graphicsDevices.count == 1)
        let graphics = try #require(configuration.graphicsDevices.first as? VZVirtioGraphicsDeviceConfiguration)

        #expect(graphics.scanouts.count == 1)
        let scanout = try #require(graphics.scanouts.first)
        #expect(scanout.widthInPixels == 1920)
        #expect(scanout.heightInPixels == 1080)
    }

    @Test("there is one USB keyboard and one USB screen coordinate pointing device")
    func usbKeyboardAndPointingDevice() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.keyboards.count == 1)
        #expect(configuration.keyboards.first is VZUSBKeyboardConfiguration)

        #expect(configuration.pointingDevices.count == 1)
        #expect(configuration.pointingDevices.first is VZUSBScreenCoordinatePointingDeviceConfiguration)
    }

    @Test("there is one entropy device, one memory balloon device and one socket device")
    func entropyBalloonAndSocketDevices() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.entropyDevices.count == 1)
        #expect(configuration.entropyDevices.first is VZVirtioEntropyDeviceConfiguration)

        #expect(configuration.memoryBalloonDevices.count == 1)
        #expect(configuration.memoryBalloonDevices.first is VZVirtioTraditionalMemoryBalloonDeviceConfiguration)

        #expect(configuration.socketDevices.count == 1)
        #expect(configuration.socketDevices.first is VZVirtioSocketDeviceConfiguration)
    }
}

// MARK: - 永続化（2 回目の組み立て）

@Suite("VZConfigurationBuilder machine identity")
struct VZConfigurationBuilderIdentityTests {

    @Test("a second build yields the same machine identifier")
    func secondBuildReusesMachineIdentifier() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let first = try VZConfigurationBuilder.makeConfiguration(for: bundle)
        let second = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        let firstPlatform = try #require(first.platform as? VZGenericPlatformConfiguration)
        let secondPlatform = try #require(second.platform as? VZGenericPlatformConfiguration)

        let saved = try Data(contentsOf: bundle.url.appendingPathComponent("machine-id"))
        #expect(firstPlatform.machineIdentifier.dataRepresentation == saved)
        #expect(secondPlatform.machineIdentifier.dataRepresentation == saved)
    }

    @Test("a corrupt machine-id is reported and the file is left untouched")
    func corruptMachineIdentifierThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let idURL = bundle.url.appendingPathComponent("machine-id")
        let corrupt = Data([0x01, 0x02, 0x03])
        try corrupt.write(to: idURL)

        #expect(throws: VZBuildError.corruptMachineIdentifier) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }

        // 黙って作り直すとゲストからは別のマシンに見えるので、ファイルはそのまま。
        #expect(try Data(contentsOf: idURL) == corrupt)
    }

    @Test("a second build reuses the existing EFI variable store file")
    func secondBuildReusesEFIVariableStore() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let variableStoreURL = bundle.url.appendingPathComponent("efi-vars.fd")

        let first = try VZConfigurationBuilder.makeConfiguration(for: bundle)
        #expect(exists(variableStoreURL))
        let sizeAfterFirstBuild = try FileManager.default
            .attributesOfItem(atPath: variableStoreURL.path)[.size] as? NSNumber
        let identityAfterFirstBuild = try fileIdentity(variableStoreURL)

        let second = try VZConfigurationBuilder.makeConfiguration(for: bundle)
        let sizeAfterSecondBuild = try FileManager.default
            .attributesOfItem(atPath: variableStoreURL.path)[.size] as? NSNumber
        let identityAfterSecondBuild = try fileIdentity(variableStoreURL)

        let firstLoader = try #require(first.bootLoader as? VZEFIBootLoader)
        let secondLoader = try #require(second.bootLoader as? VZEFIBootLoader)
        let firstStore = try #require(firstLoader.variableStore)
        let secondStore = try #require(secondLoader.variableStore)

        #expect(normalised(firstStore.url) == normalised(variableStoreURL))
        #expect(normalised(secondStore.url) == normalised(variableStoreURL))
        // 上書きされず、既存のファイルがそのまま使われる。
        #expect(sizeAfterFirstBuild == sizeAfterSecondBuild)
        // 削除して作り直すと、大きさが同じでもファイルの同一性が変わる。
        // ゲスト OS から見たハードウェアの同一性を守るため、そこまで見る。
        #expect(identityAfterSecondBuild.fileNumber == identityAfterFirstBuild.fileNumber)
        #expect(identityAfterSecondBuild.modified == identityAfterFirstBuild.modified)
    }
}

// MARK: - 検査

@Suite("VZConfigurationBuilder checks")
struct VZConfigurationBuilderCheckTests {

    @Test("a CPU count above the host maximum is rejected")
    func cpuCountAboveHostMaximumThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximum = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let requested = maximum + 1
        let bundle = try makeBundle(in: base, cpuCount: requested)

        #expect(throws: VZBuildError.cpuCountExceedsHost(requested: requested, maximum: maximum)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a memory size above the host maximum is rejected with the maximum in whole MiB")
    func memoryAboveHostMaximumThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximumMiB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024))
        let requested = maximumMiB + 1
        let bundle = try makeBundle(in: base, memoryMiB: requested)

        #expect(throws: VZBuildError.memoryExceedsHost(requestedMiB: requested, maximumMiB: maximumMiB)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a missing disk image is reported with its resolved bundle path")
    func missingDiskImageThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        try FileManager.default.removeItem(at: diskURL)

        #expect(throws: VZBuildError.diskImageMissing(diskURL.path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("an invalid definition is rejected by validate() before any host check")
    func invalidDefinitionThrowsFromValidate() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // VMStore は検証を通った定義しか作らないので、バンドルを手で組み立てる。
        let url = base.appendingPathComponent("handmade.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let definition = VMDefinition(
            name: "handmade",
            guest: .windowsARM,
            cpuCount: 0,
            memoryMiB: 2048,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 1)]
        )
        let bundle = VMBundle(url: url, definition: definition)

        #expect(throws: VMDefinitionError.invalidCPUCount(0)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a memory size whose byte conversion overflows is reported as exceeding the host")
    func memoryOverflowThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // 1024 で割った値は定義の検証を通るが、バイト換算が 64 ビットであふれる。
        let requested = Int.max / 1024
        let maximumMiB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024))
        let bundle = try makeBundle(in: base, memoryMiB: requested)

        #expect(throws: VZBuildError.memoryExceedsHost(requestedMiB: requested, maximumMiB: maximumMiB)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a disk path that is a directory is reported as a missing disk image")
    func diskThatIsADirectoryThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        try FileManager.default.removeItem(at: diskURL)
        try FileManager.default.createDirectory(at: diskURL, withIntermediateDirectories: true)

        #expect(throws: VZBuildError.diskImageMissing(diskURL.path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a missing absolute disk image is reported with that path")
    func missingAbsoluteDiskImageThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let missing = base.appendingPathComponent("external/missing.img", isDirectory: false)
        let bundle = try makeBundle(in: base, disks: [DiskDefinition(path: missing.path, sizeGiB: 1)])

        #expect(throws: VZBuildError.diskImageMissing(missing.path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("the first missing disk image is the one reported")
    func reportsFirstMissingDiskImage() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, disks: [
            DiskDefinition(path: "disks/present.img", sizeGiB: 1),
            DiskDefinition(path: "disks/first-missing.img", sizeGiB: 1),
            DiskDefinition(path: "disks/second-missing.img", sizeGiB: 1)
        ])
        // VMStore は相対ディスクをすべて作るので、2 つ目以降を消して「無い」状態にする。
        let firstMissing = bundle.definition.disks[1]
        let secondMissing = bundle.definition.disks[2]
        try FileManager.default.removeItem(at: bundle.diskURL(for: firstMissing))
        try FileManager.default.removeItem(at: bundle.diskURL(for: secondMissing))
        #expect(exists(bundle.diskURL(for: bundle.definition.disks[0])))

        #expect(throws: VZBuildError.diskImageMissing(bundle.diskURL(for: firstMissing).path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a missing shared folder is reported with its host path")
    func missingSharedFolderThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let missingPath = base.appendingPathComponent("no-such-folder", isDirectory: true).path
        let bundle = try makeBundle(in: base, sharedFolders: [
            SharedFolderDefinition(tag: "share", hostPath: missingPath)
        ])

        #expect(throws: VZBuildError.sharedFolderMissing(missingPath)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a shared folder path that is a regular file is rejected")
    func sharedFolderThatIsAFileThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let fileURL = base.appendingPathComponent("a-file")
        try Data("hello".utf8).write(to: fileURL)
        let bundle = try makeBundle(in: base, sharedFolders: [
            SharedFolderDefinition(tag: "share", hostPath: fileURL.path)
        ])

        #expect(throws: VZBuildError.sharedFolderMissing(fileURL.path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("the first missing shared folder is the one reported")
    func reportsFirstMissingSharedFolder() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let present = try makeSharedDirectory(base, named: "present")
        let firstMissing = base.appendingPathComponent("first-missing", isDirectory: true).path
        let secondMissing = base.appendingPathComponent("second-missing", isDirectory: true).path
        let bundle = try makeBundle(in: base, sharedFolders: [
            SharedFolderDefinition(tag: "present", hostPath: present),
            SharedFolderDefinition(tag: "first", hostPath: firstMissing),
            SharedFolderDefinition(tag: "second", hostPath: secondMissing)
        ])

        #expect(throws: VZBuildError.sharedFolderMissing(firstMissing)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("serialConsole true without a serial port is rejected")
    func serialConsoleWithoutPortThrows() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, serialConsole: true)

        #expect(throws: VZBuildError.serialPortRequired) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("a rejected definition writes neither machine-id nor efi-vars.fd")
    func failedCheckWritesNothing() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let requested = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount) + 1
        let bundle = try makeBundle(in: base, cpuCount: requested)

        #expect(throws: VZBuildError.self) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
        #expect(!exists(bundle.url.appendingPathComponent("machine-id")))
        #expect(!exists(bundle.url.appendingPathComponent("efi-vars.fd")))
    }

    @Test("a CPU count of exactly the host maximum is accepted")
    func cpuCountAtHostMaximumIsAccepted() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximum = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let bundle = try makeBundle(in: base, cpuCount: maximum)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.cpuCount == UInt(maximum))
    }

    @Test("a memory size of exactly the host maximum in whole MiB is accepted")
    func memoryAtHostMaximumIsAccepted() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximumMiB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024))
        let bundle = try makeBundle(in: base, memoryMiB: maximumMiB)
        let configuration = try VZConfigurationBuilder.makeConfiguration(for: bundle)

        #expect(configuration.memorySize == UInt64(maximumMiB) * 1024 * 1024)
    }
}

// MARK: - 検査の順序

@Suite("VZConfigurationBuilder check order")
struct VZConfigurationBuilderOrderTests {

    @Test("the CPU count is checked before the memory size")
    func cpuIsCheckedBeforeMemory() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximumCPU = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let maximumMiB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024))
        let requested = maximumCPU + 1
        let bundle = try makeBundle(in: base, cpuCount: requested, memoryMiB: maximumMiB + 1)

        #expect(throws: VZBuildError.cpuCountExceedsHost(requested: requested, maximum: maximumCPU)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("the memory size is checked before the disk images")
    func memoryIsCheckedBeforeDisk() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let maximumMiB = Int(VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024))
        let requested = maximumMiB + 1
        // ディスクは VMStore が作るので、検査の順序を見るには後から消す。
        let bundle = try makeBundle(in: base, memoryMiB: requested)
        try FileManager.default.removeItem(at: bundle.diskURL(for: bundle.definition.disks[0]))

        #expect(throws: VZBuildError.memoryExceedsHost(requestedMiB: requested, maximumMiB: maximumMiB)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("the disk images are checked before the shared folders")
    func diskIsCheckedBeforeSharedFolder() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let missingFolder = base.appendingPathComponent("no-such-folder", isDirectory: true).path
        let bundle = try makeBundle(
            in: base,
            sharedFolders: [SharedFolderDefinition(tag: "share", hostPath: missingFolder)]
        )
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        try FileManager.default.removeItem(at: diskURL)

        #expect(throws: VZBuildError.diskImageMissing(diskURL.path)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }

    @Test("the shared folders are checked before the serial port")
    func sharedFolderIsCheckedBeforeSerialPort() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let missingFolder = base.appendingPathComponent("no-such-folder", isDirectory: true).path
        let bundle = try makeBundle(
            in: base,
            sharedFolders: [SharedFolderDefinition(tag: "share", hostPath: missingFolder)],
            serialConsole: true
        )

        #expect(throws: VZBuildError.sharedFolderMissing(missingFolder)) {
            try VZConfigurationBuilder.makeConfiguration(for: bundle)
        }
    }
}
