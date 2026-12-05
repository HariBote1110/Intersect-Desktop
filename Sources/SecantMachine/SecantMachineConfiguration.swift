import Foundation
import SecantCore

/// A frame size in pixels, for the virtio-gpu preferred size and the ramfb frame.
public struct SecantDisplaySize: Equatable, Sendable {
    public var width: UInt32
    public var height: UInt32

    public init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }
}

/// Why a `SecantMachineConfiguration` is refused.
///
/// `description` is the text the CLI prints after `ERROR: `. For
/// `.kernelOrFirmwareRequired` it is empty: the CLI then prints only the usage text.
public enum SecantConfigurationError: Error, Equatable, CustomStringConvertible {
    case kernelOrFirmwareRequired
    case firmwareWithKernelOptions
    case firmwareRequiresVars
    case varsOnlyWithFirmware
    case noACPIOnlyWithFirmware
    case gpuBootFramebufferNeedsVirtioGPU
    case virtioGPU3DNeedsVirtioGPU
    case virtioGPUHostMemoryNeeds3D
    case gpuDepsNeeds3D
    case cpuCountOutOfRange(Int)
    case memoryBelowMinimum
    case tpmRequiresFirmwareWithACPI

    public var description: String {
        switch self {
        case .kernelOrFirmwareRequired:
            return ""
        case .firmwareWithKernelOptions:
            return "--firmware cannot be combined with --kernel, --initrd or --append"
        case .firmwareRequiresVars:
            return "--firmware requires --vars"
        case .varsOnlyWithFirmware:
            return "--vars is only valid with --firmware"
        case .noACPIOnlyWithFirmware:
            return "--no-acpi is only valid with --firmware"
        case .gpuBootFramebufferNeedsVirtioGPU:
            return "--gpu-boot-framebuffer needs --virtio-gpu"
        case .virtioGPU3DNeedsVirtioGPU:
            return "--virtio-gpu-3d needs --virtio-gpu"
        case .virtioGPUHostMemoryNeeds3D:
            return "--virtio-gpu-hostmem needs --virtio-gpu-3d"
        case .gpuDepsNeeds3D:
            return "--gpu-deps needs --virtio-gpu-3d"
        case .cpuCountOutOfRange(let count):
            return "--cpus expects 1...\(SecantMachineConfiguration.maximumCPUCount), got \(count)"
        case .memoryBelowMinimum:
            return "--memory-mib must be at least 64"
        case .tpmRequiresFirmwareWithACPI:
            return "--tpm-state requires --firmware and cannot be combined with --no-acpi"
        }
    }
}

/// The options that describe a Secant machine: what boots, how big it is and which
/// devices it has. CLI-only options (window, control FIFO, screenshot, traces) are not here.
public struct SecantMachineConfiguration: Equatable, Sendable {
    /// Policy cap on the number of vCPUs.
    public static let maximumCPUCount = 8

    /// Kernel image for direct boot (`--kernel`). Mutually exclusive with firmware.
    public var kernelPath: String?
    /// initramfs / initrd archive (`--initrd`).
    public var initrdPath: String?
    /// Kernel command line (`--append`).
    public var append: String = "console=ttyAMA0 earlycon=pl011,0x9000000"
    /// Whether `--append` was given. Firmware boot refuses it even when it equals the default.
    public var appendGiven = false
    /// edk2 code image for firmware boot (`--firmware`).
    public var firmwarePath: String?
    /// UEFI variable store for firmware boot (`--vars`).
    public var varsPath: String?
    /// Guest RAM in MiB. 4 GiB is the smallest machine Windows 11 will install
    /// on; Linux and edk2 boot fine with less, so `--memory-mib` still lowers it.
    public var memoryMiB: UInt64 = 4096
    /// Number of vCPUs (`--cpus`), 1...`maximumCPUCount`.
    public var cpuCount = 1
    /// Raw disk image exposed as virtio-blk (`--disk`).
    public var diskPath: String?
    /// `--disk-readonly`: open the disk image read only.
    public var diskReadOnly = false
    /// `--no-acpi`: firmware mode without fw_cfg, ACPI or the MSI frame (V3).
    public var noACPI = false
    /// `--no-reboot`: a PSCI SYSTEM_RESET stops the VMM instead of rebooting
    /// the machine in place (V4e).
    public var noReboot = false
    /// `--nvme <file>`: expose the file as an NVMe namespace in PCI slot 2.
    public var nvmePath: String?
    /// `--nvme-readonly`: open the NVMe backing file read only.
    public var nvmeReadOnly = false
    /// `--usb-cdrom <iso>`: expose the image as a USB mass storage CD-ROM.
    public var usbCDROMPath: String?
    /// `--usb-answer-media <file>`: a second read-only USB CD-ROM, after the install
    /// CD-ROM, for the answer file and the first logon scripts.
    public var usbAnswerMediaPath: String?
    /// `--usb-input`: attach a USB keyboard and an absolute pointer tablet.
    public var usbInput = false
    /// `--usb-net`: attach a USB CDC-NCM network adapter, NATed by SecantNAT.
    public var usbNet = false
    /// `--audio`: attach an Intel HDA PCI audio controller (speaker output + mic input) on PCI slot 7.
    public var audio = false
    /// `--virtio-gpu [WxH]`: attach a virtio-gpu 2D device on PCI slot 4, with this
    /// preferred size (default 1920x1080).
    public var virtioGPUSize: SecantDisplaySize?
    /// `--gpu-boot-framebuffer`: BAR 0 of the virtio-gpu function is a 16 MiB boot
    /// framebuffer that the firmware configures through fw_cfg; needs virtio-gpu.
    public var gpuBootFramebuffer = false
    /// `--virtio-gpu-3d`: the virtio-gpu offers the 3D feature bits and the Neptune
    /// capset; needs virtio-gpu.
    public var virtioGPU3D = false
    /// `--virtio-gpu-hostmem <size>`: length of the host visible shared memory region
    /// of the 3D device. Nil means the default (8 GiB); needs `virtioGPU3D`.
    public var virtioGPUHostMemory: UInt64?
    /// `--gpu-deps <dir>`: the prefix `scripts/build-gpu-deps.sh` filled. With `virtioGPU3D`
    /// the renderer (virglrenderer and ANGLE) is opened from it; nil keeps the Neptune-only
    /// 3D device. `resolvingGPUDeps` fills it from `SECANT_GPU_DEPS` when it is nil.
    public var gpuDepsPrefix: URL?
    /// `--display-size WxH`: the initial ramfb frame size, handed to the firmware
    /// through fw_cfg (`opt/org.secant/ramfb-resolution`).
    public var displaySize: SecantDisplaySize?
    /// Whether Retina (HiDPI) scaling multiplies display resize requests by `backingScaleFactor`.
    public var retinaDisplay = true
    /// `--clipboard`: a virtio console on PCI slot 6 whose port shares the text
    /// clipboard with a guest agent.
    public var clipboard = false
    /// `--share <dir>`: share this host directory with the guest as the virtio-fs
    /// tag `share`, on PCI slot 5.
    public var sharePath: String?
    /// `--share-readonly`: every write to the share fails with EROFS.
    public var shareReadOnly = false
    /// `--tpm-state <file>`: give the machine a TPM 2.0 (CRB) whose state is kept in this
    /// file. Nil means no TPM at all: no device tree node, no ACPI entries, nothing mapped.
    public var tpmStateURL: URL?
    /// `--boot-menu-wait-ms <n>`: firmware boot-menu wait in milliseconds
    /// (default 0, boot at once); 5000 gives time to press Esc for the setup.
    public var bootMenuWaitMs: UInt16 = BootMenuWait.defaultMilliseconds

    public init() {}

    /// Checks everything that needs no file system and no hypervisor.
    ///
    /// The first failing rule is thrown, in this order: the GPU flags, the vCPU count,
    /// the boot source (firmware or kernel), then the memory size.
    public func validate() throws(SecantConfigurationError) {
        try validateGPUFlags()
        guard (1...Self.maximumCPUCount).contains(cpuCount) else {
            throw .cpuCountOutOfRange(cpuCount)
        }
        if firmwarePath != nil {
            guard kernelPath == nil, initrdPath == nil, !appendGiven else {
                throw .firmwareWithKernelOptions
            }
            guard varsPath != nil else {
                throw .firmwareRequiresVars
            }
        } else {
            guard kernelPath != nil else {
                throw .kernelOrFirmwareRequired
            }
            guard varsPath == nil else {
                throw .varsOnlyWithFirmware
            }
            guard !noACPI else {
                throw .noACPIOnlyWithFirmware
            }
        }
        guard memoryMiB >= 64 else {
            throw .memoryBelowMinimum
        }
        if tpmStateURL != nil {
            guard firmwarePath != nil, !noACPI else {
                throw .tpmRequiresFirmwareWithACPI
            }
        }
    }

    /// The configuration with the renderer prefix filled from `SECANT_GPU_DEPS` in
    /// `environment`: only when `virtioGPU3D` is set, no `gpuDepsPrefix` was given, and the
    /// variable is not empty. Passed in, so tests do not read the real environment.
    public func resolvingGPUDeps(environment: [String: String]) -> SecantMachineConfiguration {
        guard virtioGPU3D, gpuDepsPrefix == nil, let value = environment["SECANT_GPU_DEPS"], !value.isEmpty else {
            return self
        }
        var resolved = self
        resolved.gpuDepsPrefix = URL(fileURLWithPath: value, isDirectory: true)
        return resolved
    }

    /// The GPU flag rule alone. The CLI runs it straight after parsing, before the
    /// `--window` check, so that its error keeps winning over that one.
    public func validateGPUFlags() throws(SecantConfigurationError) {
        guard !gpuBootFramebuffer || virtioGPUSize != nil else {
            throw .gpuBootFramebufferNeedsVirtioGPU
        }
        guard !virtioGPU3D || virtioGPUSize != nil else {
            throw .virtioGPU3DNeedsVirtioGPU
        }
        guard virtioGPUHostMemory == nil || virtioGPU3D else {
            throw .virtioGPUHostMemoryNeeds3D
        }
        guard gpuDepsPrefix == nil || virtioGPU3D else {
            throw .gpuDepsNeeds3D
        }
    }
}
