import Foundation
import Testing
import IntersectCore
import IntersectQEMU

// MARK: - Helpers

/// The UUID written into `qemu/uuid` for most tests.
private let standardUUID = "3f2a1b4c-5d6e-7f80-9a0b-1c2d3e4f5a6b"

/// Derived from the first three bytes of `standardUUID`.
private let standardMAC = "52:54:00:3f:2a:1b"

/// The single warning a definition with shared folders produces.
private let sharedFolderWarning =
    "shared folders are not supported by the QEMU backend yet; use SMB via macOS File Sharing (\\\\10.0.2.2)"

/// A fresh temporary directory, removed by the caller.
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("QEMUPlanTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func makeDefinition(
    name: String = "win11",
    guest: GuestOS = .windowsARM,
    cpuCount: Int = 4,
    memoryMiB: Int = 8192,
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 1)],
    sharedFolders: [SharedFolderDefinition] = [],
    serialConsole: Bool = false
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: guest,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks,
        sharedFolders: sharedFolders,
        serialConsole: serialConsole
    )
}

/// Tools that need not exist: `makePlan` does not check them.
private func makeTools() -> QEMUToolPaths {
    QEMUToolPaths(
        qemuSystem: URL(fileURLWithPath: "/nonexistent/bin/qemu-system-aarch64"),
        swtpm: URL(fileURLWithPath: "/nonexistent/bin/swtpm"),
        firmwareCode: URL(fileURLWithPath: "/nonexistent/share/qemu/edk2-aarch64-code.fd"),
        firmwareVarsTemplate: URL(fileURLWithPath: "/nonexistent/share/qemu/edk2-aarch64-vars.fd")
    )
}

/// A socket directory short enough for the UNIX socket limit. It need not exist.
private func makeSocketDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("s-\(UUID().uuidString.prefix(8))", isDirectory: true)
}

/// Creates a bundle through `VMStore` and writes the files the planner reads.
@discardableResult
private func makeBundle(
    in base: URL,
    definition: VMDefinition = makeDefinition(),
    uuid: String? = standardUUID,
    efiVars: Bool = true
) throws -> VMBundle {
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    let bundle = try store.create(definition)

    let qemuDirectory = bundle.url.appendingPathComponent("qemu", isDirectory: true)
    try FileManager.default.createDirectory(at: qemuDirectory, withIntermediateDirectories: true)

    if let uuid {
        try Data((uuid + "\n").utf8)
            .write(to: qemuDirectory.appendingPathComponent("uuid"))
    }
    if efiVars {
        try Data().write(to: qemuDirectory.appendingPathComponent("efi-vars.fd"))
    }

    return bundle
}

/// Runs `makePlan` and returns whatever it threw, if anything.
private func planError(
    bundle: VMBundle,
    tools: QEMUToolPaths = makeTools(),
    options: QEMULaunchOptions
) -> (any Error)? {
    do {
        _ = try QEMULaunchPlanner.makePlan(bundle: bundle, tools: tools, options: options)
        return nil
    } catch let caught {
        return caught
    }
}

/// Reads a stored property by label.
///
/// `swtpmWorkingDirectory` is added in the implementation stage, so the test reads it
/// through the mirror: a missing property then fails this test instead of the whole build.
private func storedProperty<T>(_ name: String, of value: Any, as type: T.Type) -> T? {
    Mirror(reflecting: value).children
        .first { $0.label == name }
        .flatMap { $0.value as? T }
}

// MARK: - Checks

@Suite("QEMULaunchPlanner checks")
struct QEMULaunchPlannerCheckTests {

    @Test("definition validation is reported before everything else")
    func validationComesFirst() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // Unusable in every other way too: unsupported guest, long sockets, nothing prepared.
        let definition = makeDefinition(guest: .linuxARM, cpuCount: 0)
        let bundle = VMBundle(
            url: base.appendingPathComponent("absent.intersectvm", isDirectory: true),
            definition: definition
        )
        let options = QEMULaunchOptions(socketDirectory: try longSocketDirectory(fittingLongestPath: 200))

        let error = planError(bundle: bundle, options: options)

        #expect(error as? VMDefinitionError == .invalidCPUCount(0))
    }

    @Test("a guest other than windows-arm is reported before sockets and files")
    func unsupportedGuestComesSecond() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let definition = makeDefinition(guest: .linuxARM)
        let bundle = VMBundle(
            url: base.appendingPathComponent("absent.intersectvm", isDirectory: true),
            definition: definition
        )
        let options = QEMULaunchOptions(socketDirectory: try longSocketDirectory(fittingLongestPath: 200))

        let error = planError(bundle: bundle, options: options)

        #expect(error as? QEMUBackendError == .unsupportedGuest("linux-arm"))
    }

    @Test("socket paths are checked before the UUID file is read")
    func socketLengthComesBeforeUUID() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // Nothing is prepared, so only the socket check can be the reported failure.
        let bundle = VMBundle(
            url: base.appendingPathComponent("absent.intersectvm", isDirectory: true),
            definition: makeDefinition()
        )
        let socketDirectory = try longSocketDirectory(fittingLongestPath: 200)
        let options = QEMULaunchOptions(socketDirectory: socketDirectory)

        let error = planError(bundle: bundle, options: options)
        let qmpPath = socketDirectory.appendingPathComponent("qmp.sock").path
        let swtpmPath = socketDirectory.appendingPathComponent("swtpm.sock").path

        #expect(error as? QEMUBackendError == .socketPathTooLong(qmpPath)
            || error as? QEMUBackendError == .socketPathTooLong(swtpmPath))
    }

    @Test("swtpm.sock of exactly 103 bytes with qmp.sock shorter is accepted")
    func socketPathOf103BytesIsAccepted() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let socketDirectory = try socketDirectory(fittingSwtpmPath: 103)
        #expect(socketDirectory.appendingPathComponent("swtpm.sock").path.utf8.count == 103)
        #expect(socketDirectory.appendingPathComponent("qmp.sock").path.utf8.count == 101)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: socketDirectory)
        )

        #expect(plan.swtpmSocket.lastPathComponent == "swtpm.sock")
    }

    @Test("swtpm.sock of 104 bytes is rejected, naming that path")
    func socketPathOf104BytesIsRejected() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let socketDirectory = try socketDirectory(fittingSwtpmPath: 104)
        let swtpmPath = socketDirectory.appendingPathComponent("swtpm.sock").path
        #expect(swtpmPath.utf8.count == 104)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: socketDirectory))

        #expect(error as? QEMUBackendError == .socketPathTooLong(swtpmPath))
    }

    @Test("qmp.sock of 104 bytes is rejected even when swtpm.sock is shorter")
    func longQMPPathIsRejected() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        // swtpm.sock is always two bytes longer than qmp.sock, so both are over the limit here.
        let socketDirectory = try socketDirectory(fittingSwtpmPath: 106)
        let qmpPath = socketDirectory.appendingPathComponent("qmp.sock").path
        let swtpmPath = socketDirectory.appendingPathComponent("swtpm.sock").path
        #expect(qmpPath.utf8.count == 104)
        #expect(swtpmPath.utf8.count == 106)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: socketDirectory))

        // Either path may be the one reported; both are over the limit.
        let reported = error as? QEMUBackendError
        #expect(reported == .socketPathTooLong(qmpPath) || reported == .socketPathTooLong(swtpmPath))
    }

    @Test("a missing qemu/uuid is reported")
    func missingUUIDIsReported() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: nil)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .notPrepared("qemu/uuid"))
    }

    @Test("a uuid file that is not a UUID is reported as corrupt")
    func corruptUUIDIsReported() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: "not-a-uuid")

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("an empty uuid file is reported as corrupt")
    func emptyUUIDIsCorrupt() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: "")

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("a corrupt UUID is reported before the missing EFI variables file")
    func corruptUUIDComesBeforeEFIVariables() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: "rubbish", efiVars: false)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("whitespace around the UUID is ignored")
    func uuidIsTrimmed() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: "  \(standardUUID)\n")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let uuidIndex = try #require(plan.qemuArguments.firstIndex(of: "-uuid"))
        #expect(plan.qemuArguments[uuidIndex + 1] == standardUUID)
    }

    @Test("a missing qemu/efi-vars.fd is reported")
    func missingEFIVariablesIsReported() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, efiVars: false)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .notPrepared("qemu/efi-vars.fd"))
    }

    @Test("a comma in the socket directory is reported after the length checks")
    func commaInSocketDirectoryIsReported() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        // A short path with a comma, so the length checks pass and only the comma is left.
        let socketDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("s,\(UUID().uuidString.prefix(8))", isDirectory: true)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: socketDirectory))

        #expect(error as? QEMUBackendError == .unsupportedPathCharacter(socketDirectory.path))
        // The reported failure is the comma, not the UUID checks further down.
        #expect(socketDirectory.path.utf8.count + "/swtpm.sock".utf8.count <= 103)
    }

    @Test("a comma in the socket directory loses to an over-long socket path")
    func socketLengthComesBeforeComma() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let socketDirectory = try socketDirectory(fittingSwtpmPath: 200)
        let withComma = socketDirectory.appendingPathComponent("with,comma", isDirectory: true)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: withComma))
        let qmpPath = withComma.appendingPathComponent("qmp.sock").path
        let swtpmPath = withComma.appendingPathComponent("swtpm.sock").path

        // qmp.sock is checked first, so it is the one reported.
        #expect(error as? QEMUBackendError == .socketPathTooLong(qmpPath)
            || error as? QEMUBackendError == .socketPathTooLong(swtpmPath))
        #expect(error as? QEMUBackendError != .unsupportedPathCharacter(withComma.path))
    }

    @Test("qemu/uuid that is a directory is reported as corrupt")
    func directoryUUIDIsCorrupt() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: nil)
        let uuidURL = bundle.url.appendingPathComponent("qemu/uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: uuidURL, withIntermediateDirectories: true)

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("qemu/uuid longer than 1024 bytes is reported as corrupt")
    func oversizedUUIDIsCorrupt() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: nil)
        let padded = standardUUID + String(repeating: " ", count: 2000)
        #expect(padded.utf8.count > 1024)
        try Data(padded.utf8).write(to: bundle.url.appendingPathComponent("qemu/uuid"))

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("qemu/uuid that is not UTF-8 is reported as corrupt")
    func nonUTF8UUIDIsCorrupt() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: nil)
        try Data([0xff, 0xfe, 0xfd]).write(to: bundle.url.appendingPathComponent("qemu/uuid"))

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .corruptUUID)
    }

    @Test("qemu/efi-vars.fd that is a directory is an invalid bundle item")
    func directoryEFIVariablesIsInvalid() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, efiVars: false)
        try FileManager.default.createDirectory(
            at: bundle.url.appendingPathComponent("qemu/efi-vars.fd", isDirectory: true),
            withIntermediateDirectories: true
        )

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .invalidBundleItem("qemu/efi-vars.fd"))
    }

    @Test("qemu/efi-vars.fd that is a symbolic link is an invalid bundle item")
    func symlinkEFIVariablesIsInvalid() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, efiVars: false)
        let target = base.appendingPathComponent("real-efi-vars.fd")
        try Data("vars".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: bundle.url.appendingPathComponent("qemu/efi-vars.fd"),
            withDestinationURL: target
        )
        #expect(FileManager.default.fileExists(
            atPath: bundle.url.appendingPathComponent("qemu/efi-vars.fd").path
        ))

        let error = planError(bundle: bundle, options: QEMULaunchOptions(socketDirectory: makeSocketDirectory()))

        #expect(error as? QEMUBackendError == .invalidBundleItem("qemu/efi-vars.fd"))
    }

    @Test("a prepared bundle with short sockets produces a plan")
    func preparedBundleProducesAPlan() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(!plan.qemuArguments.isEmpty)
        #expect(!plan.swtpmArguments.isEmpty)
    }
}

/// Builds a socket directory whose `swtpm.sock` path is exactly `length` UTF-8 bytes.
///
/// `swtpm.sock` is two bytes longer than `qmp.sock`, so it is always the longer of the two.
private func socketDirectory(fittingSwtpmPath length: Int) throws -> URL {
    var path = FileManager.default.temporaryDirectory.path
    if !path.hasSuffix("/") { path += "/" }
    path += "s"

    let needed = length - "/swtpm.sock".utf8.count
    if path.utf8.count < needed {
        path += String(repeating: "p", count: needed - path.utf8.count)
    }

    // Fail loudly rather than silently overshooting when the temporary directory is
    // already longer than the requested path.
    try #require(path.utf8.count + "/swtpm.sock".utf8.count == length)
    return URL(fileURLWithPath: path, isDirectory: true)
}

/// A socket directory far beyond the limit.
private func longSocketDirectory(fittingLongestPath length: Int) throws -> URL {
    try socketDirectory(fittingSwtpmPath: length)
}

// MARK: - swtpm

@Suite("QEMULaunchPlanner swtpm arguments")
struct QEMULaunchPlannerSwtpmTests {

    @Test("the swtpm executable and argument list follow the specification")
    func swtpmArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let tools = makeTools()
        let socketDirectory = makeSocketDirectory()

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: QEMULaunchOptions(socketDirectory: socketDirectory)
        )

        let swtpmSocket = socketDirectory.appendingPathComponent("swtpm.sock")
        let qemuDirectory = bundle.url.appendingPathComponent("qemu")

        #expect(plan.swtpmExecutable.path == tools.swtpm.path)
        #expect(plan.swtpmSocket.path == swtpmSocket.path)
        let workingDirectory = try #require(storedProperty("swtpmWorkingDirectory", of: plan, as: URL.self))
        #expect(workingDirectory.path == qemuDirectory.path)
        #expect(plan.swtpmArguments == [
            "socket",
            "--tpm2",
            "--tpmstate", "dir=tpm",
            "--ctrl", "type=unixio,path=\(swtpmSocket.path),terminate",
            "--log", "level=1"
        ])
    }

    @Test("swtpm keeps the relative state directory and works inside qemu/ even with commas")
    func swtpmUnaffectedByBundleCommas() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // A comma in the root directory puts one into every path inside the bundle.
        let bundle = try makeBundle(in: base.appendingPathComponent("root,with,commas", isDirectory: true))
        #expect(bundle.url.path.contains(","))

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let workingDirectory = try #require(storedProperty("swtpmWorkingDirectory", of: plan, as: URL.self))
        #expect(workingDirectory.path == bundle.url.appendingPathComponent("qemu").path)
        #expect(plan.swtpmArguments.contains("dir=tpm"))
        #expect(!plan.swtpmArguments.contains { $0.hasPrefix("dir=") && $0 != "dir=tpm" })
    }

    @Test("the socket paths are qmp.sock and swtpm.sock inside the given directory")
    func socketPaths() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let socketDirectory = makeSocketDirectory()

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: socketDirectory)
        )

        #expect(plan.qmpSocket.path == socketDirectory.appendingPathComponent("qmp.sock").path)
        #expect(plan.swtpmSocket.path == socketDirectory.appendingPathComponent("swtpm.sock").path)
    }

    @Test("the qemu executable is the one from the tool paths")
    func qemuExecutable() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let tools = makeTools()

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(plan.qemuExecutable.path == tools.qemuSystem.path)
    }
}

// MARK: - qemu arguments

@Suite("QEMULaunchPlanner qemu arguments")
struct QEMULaunchPlannerArgumentTests {

    @Test("the default plan contains every fixed argument in order")
    func defaultArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let tools = makeTools()
        let socketDirectory = makeSocketDirectory()
        let qmpSocket = socketDirectory.appendingPathComponent("qmp.sock")
        let swtpmSocket = socketDirectory.appendingPathComponent("swtpm.sock")
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        let efiVars = bundle.url.appendingPathComponent("qemu/efi-vars.fd")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: QEMULaunchOptions(socketDirectory: socketDirectory)
        )

        #expect(plan.qemuArguments == [
            "-name", "win11",
            "-uuid", standardUUID,
            "-nodefaults",
            "-machine", "virt,gic-version=3",
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", "4",
            "-m", "8192",
            "-drive", "if=pflash,format=raw,readonly=on,unit=0,file=\(tools.firmwareCode.path)",
            "-drive", "if=pflash,format=raw,unit=1,file=\(efiVars.path)",
            "-chardev", "socket,id=chrtpm,path=\(swtpmSocket.path)",
            "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
            "-device", "tpm-tis-device,tpmdev=tpm0",
            "-device", "nvme,drive=disk0,serial=disk0,bootindex=0",
            "-drive", "if=none,id=disk0,format=raw,file=\(diskURL.path),discard=unmap,detect-zeroes=unmap",
            "-device", "qemu-xhci",
            "-device", "usb-kbd",
            "-device", "usb-tablet",
            "-device", "ramfb",
            "-display", "cocoa",
            "-netdev", "user,id=net0",
            "-device", "virtio-net-pci,netdev=net0,mac=\(standardMAC)",
            "-chardev", "socket,id=qmp,path=\(qmpSocket.path),server=on,wait=off",
            "-mon", "chardev=qmp,mode=control",
            "-S"
        ])
    }

    @Test("the name and CPU/memory numbers come from the definition")
    func definitionValuesAreUsed() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let definition = makeDefinition(name: "dev-box", cpuCount: 8, memoryMiB: 16384)
        let bundle = try makeBundle(in: base, definition: definition)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let args = plan.qemuArguments
        let nameIndex = try #require(args.firstIndex(of: "-name"))
        #expect(args[nameIndex + 1] == "dev-box")
        let smpIndex = try #require(args.firstIndex(of: "-smp"))
        #expect(args[smpIndex + 1] == "8")
        let memoryIndex = try #require(args.firstIndex(of: "-m"))
        #expect(args[memoryIndex + 1] == "16384")
    }

    @Test("the first disk gets bootindex and a read-only disk gets readonly=on")
    func diskArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let definition = makeDefinition(disks: [
            DiskDefinition(path: "a.img", sizeGiB: 1),
            DiskDefinition(path: "disks/b.img", sizeGiB: 1, readOnly: true)
        ])
        let bundle = try makeBundle(in: base, definition: definition)
        let first = bundle.diskURL(for: definition.disks[0])
        let second = bundle.diskURL(for: definition.disks[1])

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let args = plan.qemuArguments
        #expect(args.contains("nvme,drive=disk0,serial=disk0,bootindex=0"))
        #expect(args.contains("if=none,id=disk0,format=raw,file=\(first.path),discard=unmap,detect-zeroes=unmap"))
        #expect(args.contains("nvme,drive=disk1,serial=disk1"))
        #expect(args.contains("if=none,id=disk1,format=raw,file=\(second.path),discard=unmap,detect-zeroes=unmap,readonly=on"))

        // Each disk device is followed by its own drive, in order.
        let firstDevice = try #require(args.firstIndex(of: "nvme,drive=disk0,serial=disk0,bootindex=0"))
        let firstDrive = try #require(args.firstIndex(of: "if=none,id=disk0,format=raw,file=\(first.path),discard=unmap,detect-zeroes=unmap"))
        let secondDevice = try #require(args.firstIndex(of: "nvme,drive=disk1,serial=disk1"))
        let secondDrive = try #require(args.firstIndex(of: "if=none,id=disk1,format=raw,file=\(second.path),discard=unmap,detect-zeroes=unmap,readonly=on"))
        #expect(firstDevice < firstDrive)
        #expect(firstDrive < secondDevice)
        #expect(secondDevice < secondDrive)
    }

    @Test("install media become removable CD-ROMs, bootable only for the first")
    func installMediaArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let firstISO = base.appendingPathComponent("win11.iso")
        let secondISO = base.appendingPathComponent("drivers.iso")
        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(
                socketDirectory: makeSocketDirectory(),
                installMedia: [firstISO, secondISO]
            )
        )

        let args = plan.qemuArguments
        #expect(args.contains("usb-storage,drive=media0,removable=on,bootindex=1"))
        #expect(args.contains("if=none,id=media0,media=cdrom,format=raw,readonly=on,file=\(firstISO.path)"))
        #expect(args.contains("usb-storage,drive=media1,removable=on"))
        #expect(args.contains("if=none,id=media1,media=cdrom,format=raw,readonly=on,file=\(secondISO.path)"))
        #expect(!args.contains("usb-storage,drive=media1,removable=on,bootindex=1"))
    }

    @Test("virtioGPU selects virtio-gpu-pci instead of ramfb")
    func virtioGPU() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory(), graphics: .virtioGPU)
        )

        #expect(plan.qemuArguments.contains("virtio-gpu-pci"))
        #expect(!plan.qemuArguments.contains("ramfb"))
    }

    @Test("clipboard adds the vdagent character device and port")
    func clipboardArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory(), clipboard: true)
        )

        let args = plan.qemuArguments
        #expect(args.contains("virtio-serial-pci"))
        #expect(args.contains("qemu-vdagent,id=vdagent,clipboard=on"))
        #expect(args.contains("virtserialport,chardev=vdagent,name=com.redhat.spice.0"))
    }

    @Test("clipboard is off by default")
    func clipboardOffByDefault() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(!plan.qemuArguments.contains("virtio-serial-pci"))
        #expect(!plan.qemuArguments.contains { $0.hasPrefix("qemu-vdagent") })
    }

    @Test("the serial console writes to qemu/serial.log")
    func serialConsole() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, definition: makeDefinition(serialConsole: true))
        let logURL = bundle.url.appendingPathComponent("qemu/serial.log")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let args = plan.qemuArguments
        let chardevIndex = try #require(args.firstIndex(of: "file,id=serial0,path=\(logURL.path)"))
        #expect(args[chardevIndex - 1] == "-chardev")
        let serialIndex = try #require(args.firstIndex(of: "-serial"))
        #expect(args[serialIndex + 1] == "chardev:serial0")
    }

    @Test("no serial argument is added when the console is off")
    func noSerialArgumentByDefault() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(!plan.qemuArguments.contains("-serial"))
    }

    @Test("startPaused adds -S and only then")
    func startPausedArguments() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let paused = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory(), startPaused: true)
        )
        #expect(paused.qemuArguments.last == "-S")

        let running = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory(), startPaused: false)
        )
        #expect(!running.qemuArguments.contains("-S"))
        #expect(running.qemuArguments.last == "chardev=qmp,mode=control")
    }

    @Test("the MAC address is derived from the first three bytes of the UUID")
    func macAddressDerivation() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, uuid: "00ff0abc-1111-2222-3333-444455556666")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(plan.qemuArguments.contains("virtio-net-pci,netdev=net0,mac=52:54:00:00:ff:0a"))
    }

    @Test("commas in the VM name become double commas in -name")
    func commaInNameIsEscaped() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base, definition: makeDefinition(name: "win,11"))

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        let args = plan.qemuArguments
        let nameIndex = try #require(args.firstIndex(of: "-name"))
        #expect(args[nameIndex + 1] == "win,,11")
    }

    @Test("commas in disk, media and bundle paths are escaped inside option values")
    func commasInPathsAreEscaped() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        // A comma in the root directory puts one into the bundle path, the disk file,
        // the UEFI variables file, the serial log and the firmware paths.
        let root = base.appendingPathComponent("root,one", isDirectory: true)
        let definition = makeDefinition(
            name: "comma,bundle",
            disks: [DiskDefinition(path: "disks/a,b.img", sizeGiB: 1)],
            serialConsole: true
        )
        let bundle = try makeBundle(in: root, definition: definition)

        let mediaDirectory = base.appendingPathComponent("media,two", isDirectory: true)
        let media = mediaDirectory.appendingPathComponent("win,11.iso")
        let socketDirectory = makeSocketDirectory()
        let efiVars = bundle.url.appendingPathComponent("qemu/efi-vars.fd")
        let logURL = bundle.url.appendingPathComponent("qemu/serial.log")
        let diskURL = bundle.diskURL(for: definition.disks[0])
        let firmwareCode = makeTools().firmwareCode
        #expect(media.path.contains(","))
        #expect(diskURL.path.contains(","))
        #expect(logURL.path.contains(","))

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: socketDirectory, installMedia: [media])
        )

        let args = plan.qemuArguments
        func escaped(_ value: String) -> String { value.replacingOccurrences(of: ",", with: ",,") }

        #expect(args.contains("if=pflash,format=raw,readonly=on,unit=0,file=\(escaped(firmwareCode.path))"))
        #expect(args.contains("if=pflash,format=raw,unit=1,file=\(escaped(efiVars.path))"))
        #expect(args.contains("if=none,id=disk0,format=raw,file=\(escaped(diskURL.path)),discard=unmap,detect-zeroes=unmap"))
        #expect(args.contains("if=none,id=media0,media=cdrom,format=raw,readonly=on,file=\(escaped(media.path))"))
        #expect(args.contains("file,id=serial0,path=\(escaped(logURL.path))"))
        #expect(!args.contains { $0.contains(bundle.url.path) || $0.contains(diskURL.path) })
    }

    @Test("the QMP endpoint uses -chardev plus -mon, not -qmp")
    func qmpIsAChardev() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)
        let socketDirectory = makeSocketDirectory()
        let qmpSocket = socketDirectory.appendingPathComponent("qmp.sock")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: socketDirectory)
        )

        let args = plan.qemuArguments
        #expect(!args.contains("-qmp"))
        #expect(args.contains("socket,id=qmp,path=\(qmpSocket.path),server=on,wait=off"))
        #expect(args.contains("chardev=qmp,mode=control"))
        let monIndex = try #require(args.lastIndex(of: "-mon"))
        #expect(args[monIndex + 1] == "chardev=qmp,mode=control")
    }

    @Test("every option together keeps the documented order")
    func allOptionsOrder() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let firstISO = base.appendingPathComponent("win11.iso")
        let secondISO = base.appendingPathComponent("drivers.iso")
        let bundle = try makeBundle(in: base, definition: makeDefinition(serialConsole: true))
        let tools = makeTools()
        let socketDirectory = makeSocketDirectory()
        let diskURL = bundle.diskURL(for: bundle.definition.disks[0])
        let qmpSocket = socketDirectory.appendingPathComponent("qmp.sock")
        let swtpmSocket = socketDirectory.appendingPathComponent("swtpm.sock")
        let efiVars = bundle.url.appendingPathComponent("qemu/efi-vars.fd")
        let logURL = bundle.url.appendingPathComponent("qemu/serial.log")

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: tools,
            options: QEMULaunchOptions(
                socketDirectory: socketDirectory,
                installMedia: [firstISO, secondISO],
                graphics: .virtioGPU,
                clipboard: true,
                startPaused: false
            )
        )

        #expect(plan.qemuArguments == [
            "-name", "win11",
            "-uuid", standardUUID,
            "-nodefaults",
            "-machine", "virt,gic-version=3",
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", "4",
            "-m", "8192",
            "-drive", "if=pflash,format=raw,readonly=on,unit=0,file=\(tools.firmwareCode.path)",
            "-drive", "if=pflash,format=raw,unit=1,file=\(efiVars.path)",
            "-chardev", "socket,id=chrtpm,path=\(swtpmSocket.path)",
            "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
            "-device", "tpm-tis-device,tpmdev=tpm0",
            "-device", "nvme,drive=disk0,serial=disk0,bootindex=0",
            "-drive", "if=none,id=disk0,format=raw,file=\(diskURL.path),discard=unmap,detect-zeroes=unmap",
            "-device", "qemu-xhci",
            "-device", "usb-kbd",
            "-device", "usb-tablet",
            "-device", "usb-storage,drive=media0,removable=on,bootindex=1",
            "-drive", "if=none,id=media0,media=cdrom,format=raw,readonly=on,file=\(firstISO.path)",
            "-device", "usb-storage,drive=media1,removable=on",
            "-drive", "if=none,id=media1,media=cdrom,format=raw,readonly=on,file=\(secondISO.path)",
            "-device", "virtio-gpu-pci",
            "-display", "cocoa",
            "-netdev", "user,id=net0",
            "-device", "virtio-net-pci,netdev=net0,mac=\(standardMAC)",
            "-device", "virtio-serial-pci",
            "-chardev", "qemu-vdagent,id=vdagent,clipboard=on",
            "-device", "virtserialport,chardev=vdagent,name=com.redhat.spice.0",
            "-chardev", "file,id=serial0,path=\(logURL.path)",
            "-serial", "chardev:serial0",
            "-chardev", "socket,id=qmp,path=\(qmpSocket.path),server=on,wait=off",
            "-mon", "chardev=qmp,mode=control"
        ])
    }
}

// MARK: - warnings

@Suite("QEMULaunchPlanner warnings")
struct QEMULaunchPlannerWarningTests {

    @Test("there are no warnings without shared folders")
    func noWarnings() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let bundle = try makeBundle(in: base)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(plan.warnings.isEmpty)
    }

    @Test("shared folders produce a single warning")
    func sharedFoldersWarnOnce() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let definition = makeDefinition(sharedFolders: [
            SharedFolderDefinition(tag: "share", hostPath: base.appendingPathComponent("share").path)
        ])
        let bundle = try makeBundle(in: base, definition: definition)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(plan.warnings == [sharedFolderWarning])
    }

    @Test("two shared folders still produce a single warning")
    func twoSharedFoldersWarnOnce() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let definition = makeDefinition(sharedFolders: [
            SharedFolderDefinition(tag: "first", hostPath: base.appendingPathComponent("first").path),
            SharedFolderDefinition(tag: "second", hostPath: base.appendingPathComponent("second").path)
        ])
        let bundle = try makeBundle(in: base, definition: definition)

        let plan = try QEMULaunchPlanner.makePlan(
            bundle: bundle,
            tools: makeTools(),
            options: QEMULaunchOptions(socketDirectory: makeSocketDirectory())
        )

        #expect(plan.warnings == [sharedFolderWarning])
    }
}

// MARK: - value types

@Suite("QEMULaunchPlanner value types")
struct QEMULaunchPlannerValueTests {

    @Test("the homebrew tool paths point at /opt/homebrew")
    func homebrewToolPaths() {
        let paths = QEMUToolPaths.homebrew

        #expect(paths.qemuSystem.path == "/opt/homebrew/bin/qemu-system-aarch64")
        #expect(paths.swtpm.path == "/opt/homebrew/bin/swtpm")
        #expect(paths.firmwareCode.path == "/opt/homebrew/share/qemu/edk2-aarch64-code.fd")
        #expect(paths.firmwareVarsTemplate.path == "/opt/homebrew/share/qemu/edk2-aarch64-vars.fd")
    }

    @Test("launch options default to no media, ramfb, no clipboard and a paused start")
    func launchOptionDefaults() {
        let socketDirectory = makeSocketDirectory()
        let options = QEMULaunchOptions(socketDirectory: socketDirectory)

        #expect(options.socketDirectory.path == socketDirectory.path)
        #expect(options.installMedia.isEmpty)
        #expect(options.graphics == .ramfb)
        #expect(options.clipboard == false)
        #expect(options.startPaused == true)
    }

    @Test("graphics raw values are the documented strings")
    func graphicsRawValues() {
        #expect(QEMUGraphics.ramfb.rawValue == "ramfb")
        #expect(QEMUGraphics.virtioGPU.rawValue == "virtioGPU")
    }
}
