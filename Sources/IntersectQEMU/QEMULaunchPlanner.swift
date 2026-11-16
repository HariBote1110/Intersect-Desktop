// Builds the swtpm and qemu-system-aarch64 command lines for a VM bundle.

import Foundation
import IntersectCore

/// Locations of the host tools and firmware that the QEMU backend needs.
public struct QEMUToolPaths: Sendable, Equatable {
    /// `qemu-system-aarch64`.
    public var qemuSystem: URL
    /// `swtpm`.
    public var swtpm: URL
    /// `edk2-aarch64-code.fd`.
    public var firmwareCode: URL
    /// `edk2-aarch64-vars.fd`, copied into a bundle as its UEFI variable store.
    public var firmwareVarsTemplate: URL

    public init(qemuSystem: URL, swtpm: URL, firmwareCode: URL, firmwareVarsTemplate: URL) {
        self.qemuSystem = qemuSystem
        self.swtpm = swtpm
        self.firmwareCode = firmwareCode
        self.firmwareVarsTemplate = firmwareVarsTemplate
    }

    /// The Homebrew installation under `/opt/homebrew`.
    public static let homebrew = QEMUToolPaths(
        qemuSystem: URL(fileURLWithPath: "/opt/homebrew/bin/qemu-system-aarch64"),
        swtpm: URL(fileURLWithPath: "/opt/homebrew/bin/swtpm"),
        firmwareCode: URL(fileURLWithPath: "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"),
        firmwareVarsTemplate: URL(fileURLWithPath: "/opt/homebrew/share/qemu/edk2-aarch64-vars.fd")
    )
}

/// The display device QEMU is given.
public enum QEMUGraphics: String, Sendable, Equatable {
    case ramfb
    case virtioGPU
}

/// Options that cannot be expressed in the definition document.
public struct QEMULaunchOptions: Sendable, Equatable {
    /// Where `qmp.sock` and `swtpm.sock` are created. Short paths keep the sockets usable.
    public var socketDirectory: URL
    /// ISO images attached in order as removable CD-ROMs.
    public var installMedia: [URL] = []
    public var graphics: QEMUGraphics = .ramfb
    /// Adds the qemu-vdagent character device (useful once viogpudo / vioserial are installed).
    public var clipboard: Bool = false
    /// Adds `-S`, so the guest stays paused until QMP tells it to continue.
    public var startPaused: Bool = true

    public init(
        socketDirectory: URL,
        installMedia: [URL] = [],
        graphics: QEMUGraphics = .ramfb,
        clipboard: Bool = false,
        startPaused: Bool = true
    ) {
        self.socketDirectory = socketDirectory
        self.installMedia = installMedia
        self.graphics = graphics
        self.clipboard = clipboard
        self.startPaused = startPaused
    }
}

/// The two command lines and the sockets they share.
public struct QEMULaunchPlan: Sendable, Equatable {
    public var swtpmExecutable: URL
    public var swtpmArguments: [String]
    public var qemuExecutable: URL
    public var qemuArguments: [String]
    public var qmpSocket: URL
    public var swtpmSocket: URL
    /// Settings that were ignored, explained in English.
    public var warnings: [String]

    public init(
        swtpmExecutable: URL,
        swtpmArguments: [String],
        qemuExecutable: URL,
        qemuArguments: [String],
        qmpSocket: URL,
        swtpmSocket: URL,
        warnings: [String]
    ) {
        self.swtpmExecutable = swtpmExecutable
        self.swtpmArguments = swtpmArguments
        self.qemuExecutable = qemuExecutable
        self.qemuArguments = qemuArguments
        self.qmpSocket = qmpSocket
        self.swtpmSocket = swtpmSocket
        self.warnings = warnings
    }
}

/// The first check a launch request fails.
public enum QEMUBackendError: Error, Equatable, Sendable {
    /// The guest's raw value; anything other than `windows-arm`.
    case unsupportedGuest(String)
    case socketPathTooLong(String)
    /// Relative path of a file the bundle is missing, such as `qemu/efi-vars.fd`.
    case notPrepared(String)
    case corruptUUID
    /// A path that cannot be passed to swtpm because it contains a comma.
    case unsupportedPathCharacter(String)
    /// Relative path of a bundle item of the wrong kind, such as a directory at `qemu/efi-vars.fd`.
    case invalidBundleItem(String)
}

public enum QEMULaunchPlanner {

    /// Maximum socket path length in bytes accepted by the operating system.
    ///
    /// The limit itself is 104 bytes including the terminating NUL, so a path of up to
    /// 103 bytes fits.
    private static let maximumSocketPathByteCount = 103

    private static let sharedFolderWarning =
        "shared folders are not supported by the QEMU backend yet; "
        + "use SMB via macOS File Sharing (\\\\10.0.2.2)"

    /// Builds both command lines without touching the file system beyond reading the
    /// bundle's prepared files.
    ///
    /// - Throws: the first of `VMDefinitionError` (from `validate()`),
    ///   `.unsupportedGuest`, `.socketPathTooLong`, `.notPrepared("qemu/uuid")`,
    ///   `.corruptUUID` or `.notPrepared("qemu/efi-vars.fd")` that applies.
    public static func makePlan(
        bundle: VMBundle,
        tools: QEMUToolPaths,
        options: QEMULaunchOptions
    ) throws -> QEMULaunchPlan {
        let definition = bundle.definition

        // 1. Schema validation.
        try definition.validate()

        // 2. Guest.
        guard definition.guest == .windowsARM else {
            throw QEMUBackendError.unsupportedGuest(definition.guest.rawValue)
        }

        // 3. Socket paths.
        let qmpSocket = options.socketDirectory.appendingPathComponent("qmp.sock")
        let swtpmSocket = options.socketDirectory.appendingPathComponent("swtpm.sock")
        for socket in [qmpSocket, swtpmSocket] {
            guard socket.path.utf8.count <= maximumSocketPathByteCount else {
                throw QEMUBackendError.socketPathTooLong(socket.path)
            }
        }

        // 4. UUID.
        let qemuDirectory = bundle.url.appendingPathComponent("qemu", isDirectory: true)
        let uuidURL = qemuDirectory.appendingPathComponent("uuid")
        guard let uuidData = try? Data(contentsOf: uuidURL),
              let storedUUID = String(data: uuidData, encoding: .utf8) else {
            throw QEMUBackendError.notPrepared("qemu/uuid")
        }
        let uuidText = storedUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: uuidText) else {
            throw QEMUBackendError.corruptUUID
        }

        // 5. UEFI variable store.
        let efiVariables = qemuDirectory.appendingPathComponent("efi-vars.fd")
        guard FileManager.default.fileExists(atPath: efiVariables.path) else {
            throw QEMUBackendError.notPrepared("qemu/efi-vars.fd")
        }

        let swtpmArguments = makeSwtpmArguments(bundle: bundle, swtpmSocket: swtpmSocket)
        let qemuArguments = makeQEMUArguments(
            bundle: bundle,
            uuidText: uuidText,
            uuid: uuid,
            tools: tools,
            efiVariables: efiVariables,
            qmpSocket: qmpSocket,
            swtpmSocket: swtpmSocket,
            options: options
        )

        var warnings: [String] = []
        if !definition.sharedFolders.isEmpty {
            warnings.append(sharedFolderWarning)
        }

        return QEMULaunchPlan(
            swtpmExecutable: tools.swtpm,
            swtpmArguments: swtpmArguments,
            qemuExecutable: tools.qemuSystem,
            qemuArguments: qemuArguments,
            qmpSocket: qmpSocket,
            swtpmSocket: swtpmSocket,
            warnings: warnings
        )
    }

    // MARK: - swtpm

    private static func makeSwtpmArguments(bundle: VMBundle, swtpmSocket: URL) -> [String] {
        let tpmState = bundle.url.appendingPathComponent("qemu/tpm", isDirectory: true)

        return [
            "socket",
            "--tpm2",
            "--tpmstate", "dir=\(tpmState.path)",
            "--ctrl", "type=unixio,path=\(swtpmSocket.path),terminate",
            "--log", "level=1"
        ]
    }

    // MARK: - qemu

    private static func makeQEMUArguments(
        bundle: VMBundle,
        uuidText: String,
        uuid: UUID,
        tools: QEMUToolPaths,
        efiVariables: URL,
        qmpSocket: URL,
        swtpmSocket: URL,
        options: QEMULaunchOptions
    ) -> [String] {
        let definition = bundle.definition
        var arguments: [String] = []

        arguments += ["-name", definition.name]
        arguments += ["-uuid", uuidText]
        arguments.append("-nodefaults")
        arguments += ["-machine", "virt,gic-version=3"]
        arguments += ["-accel", "hvf"]
        arguments += ["-cpu", "host"]
        arguments += ["-smp", String(definition.cpuCount)]
        arguments += ["-m", String(definition.memoryMiB)]
        arguments += [
            "-drive",
            "if=pflash,format=raw,readonly=on,unit=0,file=\(tools.firmwareCode.path)"
        ]
        arguments += [
            "-drive",
            "if=pflash,format=raw,unit=1,file=\(efiVariables.path)"
        ]

        arguments += [
            "-chardev", "socket,id=chrtpm,path=\(swtpmSocket.path)",
            "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
            "-device", "tpm-tis-device,tpmdev=tpm0"
        ]

        for (index, disk) in definition.disks.enumerated() {
            var device = "nvme,drive=disk\(index),serial=disk\(index)"
            if index == 0 {
                device += ",bootindex=0"
            }
            arguments += ["-device", device]

            var drive = "if=none,id=disk\(index),format=raw,"
                + "file=\(bundle.diskURL(for: disk).path),"
                + "discard=unmap,detect-zeroes=unmap"
            if disk.readOnly {
                drive += ",readonly=on"
            }
            arguments += ["-drive", drive]
        }

        arguments += [
            "-device", "qemu-xhci",
            "-device", "usb-kbd",
            "-device", "usb-tablet"
        ]

        for (index, media) in options.installMedia.enumerated() {
            var device = "usb-storage,drive=media\(index),removable=on"
            if index == 0 {
                device += ",bootindex=1"
            }
            arguments += ["-device", device]
            arguments += [
                "-drive",
                "if=none,id=media\(index),media=cdrom,format=raw,readonly=on,file=\(media.path)"
            ]
        }

        switch options.graphics {
        case .ramfb:
            arguments += ["-device", "ramfb"]
        case .virtioGPU:
            arguments += ["-device", "virtio-gpu-pci"]
        }

        arguments += ["-display", "cocoa"]

        arguments += ["-netdev", "user,id=net0"]
        arguments += [
            "-device",
            "virtio-net-pci,netdev=net0,mac=\(macAddress(for: uuid))"
        ]

        if options.clipboard {
            arguments += [
                "-device", "virtio-serial-pci",
                "-chardev", "qemu-vdagent,id=vdagent,clipboard=on",
                "-device", "virtserialport,chardev=vdagent,name=com.redhat.spice.0"
            ]
        }

        if definition.serialConsole {
            let log = bundle.url.appendingPathComponent("qemu/serial.log")
            arguments += ["-serial", "file:\(log.path)"]
        }

        arguments += ["-qmp", "unix:\(qmpSocket.path),server=on,wait=off"]

        if options.startPaused {
            arguments.append("-S")
        }

        return arguments
    }

    /// `52:54:00:` followed by the first three bytes of the UUID in lowercase hex.
    private static func macAddress(for uuid: UUID) -> String {
        let bytes = uuid.uuid
        let suffix = [bytes.0, bytes.1, bytes.2]
            .map { String(format: "%02x", $0) }
            .joined(separator: ":")
        return "52:54:00:" + suffix
    }
}
