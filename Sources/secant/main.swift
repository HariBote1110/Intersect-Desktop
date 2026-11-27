// v2 — a home-made ARM64 VMM that boots a Linux kernel on Hypervisor.framework
// with a PCIe host bridge and a modern virtio-pci block device.
//
// v3 adds a firmware boot mode (`--firmware`): an edk2 build for QEMU virt runs
// from a read/execute mapping at address zero, keeps its variables in a CFI
// flash window emulated over `--vars`, and reads the time from a PL031.
//
// v4 adds SMP: `--cpus <n>` gives the guest n vCPUs, each owned by its own
// thread, and PSCI CPU_ON / CPU_OFF start and stop them. Every vCPU but the
// first waits in an OFF state until the guest asks for it.
//
// v4a adds ACPI: in firmware mode the machine also exposes a QEMU fw_cfg MMIO
// window (QEMU `docs/specs/fw_cfg.rst`) with the ACPI and SMBIOS tables on it,
// and gives the GIC device an MSI frame so that PCI devices can use MSI instead
// of INTx. `--no-acpi` leaves the window out and returns to the V3 DT-only boot.
//
// Clean-room: written from the specifications below. No QEMU / crosvm /
// cloud-hypervisor source was copied, and none is linked.
//
//   - Arm ARM (DDI 0487): ESR_ELx syndrome fields (EC, ISV, SAS, SRT, SF, WnR),
//     PSTATE / SPSR encodings for EL1h, system register encoding (Op0/Op1/CRn/CRm/Op2)
//   - Arm GICv3 architecture specification: distributor and redistributor layout
//   - Arm PSCI specification (DEN 0022) and SMC Calling Convention (DEN 0028)
//   - Arm "Booting a Linux kernel": arm64 Image header (text_offset, image_size, magic)
//   - PCI Local Bus Specification 3.0 and PCI Express Base Specification:
//     ECAM layout, type 0/1 config headers, BAR sizing, interrupt pin swizzle
//   - virtio 1.2 specification: modern virtio-pci transport (4.1) and block
//     device (5.2)
//   - Devicetree Specification v0.4
//   - Apple, Hypervisor.framework headers (hv_vm.h, hv_vcpu.h, hv_gic*.h, hv_vcpu_types.h)
//
// The vCPU is created, run and destroyed on one dedicated thread, as HVF requires.
// With `--cpus n` there are n such threads, one per vCPU.
// The GIC device must be created before any vCPU exists.

import Darwin
import Foundation
import Hypervisor
import SecantCore
import SecantMachine
import SecantNAT

// MARK: - Terminal handling

nonisolated(unsafe) private var savedTermios = termios()
nonisolated(unsafe) private var termiosIsRaw = false
nonisolated(unsafe) private var signalReceived: Int32 = 0

private func restoreTerminal() {
    guard termiosIsRaw else { return }
    termiosIsRaw = false
    var attributes = savedTermios
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &attributes)
}

private func makeTerminalRaw() {
    guard isatty(STDIN_FILENO) != 0 else { return }
    var current = termios()
    guard tcgetattr(STDIN_FILENO, &current) == 0 else { return }
    savedTermios = current
    var raw = current
    cfmakeraw(&raw)
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { return }
    termiosIsRaw = true
}

// MARK: - Shared control block

// MARK: - Thread helper

private final class ThreadBox: @unchecked Sendable {
    let body: @Sendable () -> Void

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }
}

private func startThread(_ body: @escaping @Sendable () -> Void) throws -> pthread_t {
    let box = Unmanaged.passRetained(ThreadBox(body))
    var thread: pthread_t?
    let result = pthread_create(&thread, nil, { rawPointer in
        let box = Unmanaged<ThreadBox>.fromOpaque(rawPointer).takeRetainedValue()
        box.body()
        return nil
    }, box.toOpaque())
    guard result == 0, let thread else {
        if result != 0 { box.release() }
        throw SecantMachineError.failed("pthread_create failed with errno \(result)")
    }
    return thread
}

// MARK: - Command line

private struct Options {
    /// The options that describe the machine; the library owns them.
    var machine = SecantMachineConfiguration()
    /// `--trace-fw-cfg`: log every fw_cfg select, data access and DMA request with
    /// the completion word the device wrote back.
    var traceFwCfg = false
    /// `--trace-mmio-stats`: count MMIO accesses per guest physical address and
    /// print the ten busiest when the VMM stops.
    var traceMMIOStats = false
    /// `--screenshot <path.png>`: write the ramfb frame here at exit and on SIGUSR1.
    var screenshotPath: String?
    /// `--state-dump-dir <dir>`: where SIGUSR2 writes the vCPU state dumps.
    var stateDumpDirectory: String?
    /// `--control-fifo <path>`: a FIFO that takes one control command per line.
    var controlFIFOPath: String?
    /// `--window`: show the guest display in a window on the main thread.
    var window = false
}

private func printUsage() {
    let text = """
    usage: v2 --kernel <Image> [--initrd <file>] [--append <bootargs>] [--memory-mib <n>]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--cpus <n>]
              [--no-reboot]
           v2 --firmware <code.fd> --vars <file> [--memory-mib <n>] [--no-acpi]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--trace-fw-cfg]
              [--cpus <n>] [--screenshot <path.png>] [--nvme <file>] [--nvme-readonly]
              [--usb-cdrom <iso>] [--usb-input] [--usb-net] [--control-fifo <path>]
              [--window] [--virtio-gpu [<WxH>]] [--clipboard] [--share <dir>]
              [--share-readonly] [--display-size <WxH>] [--no-reboot]
              [--boot-menu-wait-ms <n>]

      --kernel <Image>     uncompressed arm64 Linux Image (boot protocol header)
      --initrd <file>      initramfs / initrd archive (optional)
      --append <bootargs>  kernel command line (default: console=ttyAMA0 earlycon=pl011,0x9000000)
      --firmware <code.fd> boot an edk2 build (QEMU virt) from a read/execute mapping at 0
      --vars <file>        UEFI variable store for --firmware; created as 768 KiB of 0xFF
                           when it does not exist (required with --firmware)
      --memory-mib <n>     guest RAM in MiB (default: 4096, the Windows 11 minimum;
                           Linux and edk2 also boot with less)
      --disk <file>        raw disk image exposed as a virtio-blk device (/dev/vda)
      --disk-readonly      open the disk image read only (sets VIRTIO_BLK_F_RO)
      --cpus <n>           number of vCPUs, 1...8 (default: 1); CPU_ON brings up the rest
      --no-acpi            firmware mode without fw_cfg, ACPI tables or the MSI frame,
                           i.e. the V3 device-tree only boot
      --no-reboot          stop the VMM when the guest asks for PSCI SYSTEM_RESET,
                           instead of resetting the machine and booting again
      --screenshot <path>  write the ramfb frame as a PNG to this path when the VMM
                           stops and whenever SIGUSR1 arrives (firmware mode)
      --state-dump-dir <dir>
                           on SIGUSR2, write every vCPU's registers and GIC state to
                           <dir>/state-NNN.txt; with an empty file named
                           park-and-dump-ram in <dir>, also park the vCPUs and write
                           guest RAM to <dir>/ram-NNN.bin
      --nvme <file>        raw image exposed as an NVMe namespace (/dev/nvme0n1) in
                           PCI slot 2, MSI-X with an INTx fallback
      --nvme-readonly      open the NVMe image read only
      --usb-cdrom <iso>    expose a read only ISO image as a USB CD-ROM
                           (/dev/sr0) on PCI slot 3, MSI-X with an INTx fallback
                           (DT boots, which publish no MSI frame, use INTx)
      --usb-input          attach a USB boot keyboard and an absolute pointer
                           tablet to the same xHCI controller (terminal input
                           feeds the keyboard)
      --control-fifo <path>
                           read control commands from this FIFO, created with mkfifo
                           when missing, one per line: key <combo> (e.g. alt+tab,
                           ctrl+alt+delete), type <text>, move <x> <y>, click [left|right]
                           [<x> <y>], dblclick [<x> <y>], hold <ms>; needs --usb-input
      --usb-net            attach a USB CDC-NCM network adapter (MAC 52:54:00:12:34:56)
                           to the same xHCI controller; SecantNAT gives the guest a
                           user-mode NAT on 10.0.2.0/24 (gateway 10.0.2.2, DNS 10.0.2.3)
      --window             show the guest display in a window (firmware mode); the
                           keyboard and mouse go to the guest when --usb-input is
                           given; closing the window, or Cmd+Q, stops the VMM
      --virtio-gpu [<WxH>] attach a virtio-gpu 2D device on PCI slot 4 with this preferred
                           display size (default 1920x1080, each side 1...16384); the
                           screenshots then show its scanout instead of ramfb
      --display-size <WxH> the only frame size ramfb offers (firmware mode): width 320...7680
                           and a multiple of 8, height 240...4320; the firmware starts at it
      --gpu-boot-framebuffer  with --virtio-gpu: BAR 0 of the virtio-gpu function is the boot
                           framebuffer the firmware sets up (fw_cfg opt/org.secant/gpu-fb), shown
                           until the guest's virtio-gpu driver sets a scanout
      --clipboard          share the text clipboard with a guest agent through a virtio
                           console on PCI slot 6 (port org.secant.clipboard); the
                           VMM_CLIPBOARD_PASTEBOARD environment variable names a
                           private pasteboard instead of the general one
      --share <dir>        share a host directory with the guest as a virtio-fs device
                           (tag "share", PCI slot 5); the guest mounts it with the
                           virtio-fs driver and WinFsp (Windows) or the FUSE client (Linux)
      --share-readonly     refuse every write to the share with EROFS
      --trace-fw-cfg       log every fw_cfg select, data access and DMA request with
                           the completion word the device wrote back
      --trace-mmio-stats   count MMIO accesses per guest physical address and
                           print the ten busiest when the VMM stops
      --boot-menu-wait-ms <n>
                           firmware boot-menu wait in milliseconds (firmware mode
                           with ACPI; ignored with --no-acpi, which has no
                           fw_cfg and keeps the 5 s wait; default: 0, boot at
                           once); e.g. 5000 to give time to press Esc for the
                           firmware setup
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Prints `ERROR: <description>` on stderr, restores the terminal and exits with
/// status 1. Only the CLI entry point, the refused-configuration path and the
/// thread-level catches (through `exitOnThreadError`) call it.
private func exitWithError(_ error: Error) -> Never {
    let description = (error as? CustomStringConvertible)?.description ?? "\(error)"
    FileHandle.standardError.write(Data(("ERROR: " + description + "\n").utf8))
    restoreTerminal()
    exit(1)
}

/// TEMPORARY, until S7: a background thread cannot hand an error back to main(),
/// so it ends the process exactly as the CLI always has. S7 removes this.
private func exitOnThreadError(_ error: Error) -> Never {
    exitWithError(error)
}

/// Reports a refused configuration the way the CLI always has, then exits.
private func exitWithConfigurationError(_ error: SecantConfigurationError) -> Never {
    if case .memoryBelowMinimum = error {
        // Guest RAM has always been refused with this exit: no usage text.
        exitWithError(error)
    }
    if !error.description.isEmpty {
        FileHandle.standardError.write(Data(("ERROR: " + error.description + "\n").utf8))
    }
    printUsage()
    exit(2)
}

/// Parses `WxH` for `--virtio-gpu`. Each side is 1...16384 and the frame may take at
/// most 256 MiB, the limit the device applies to one resource.
private func parseVirtioGPUSize(_ text: String) -> (width: UInt32, height: UInt32)? {
    let parts = text.split(separator: "x", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let width = UInt32(parts[0]), let height = UInt32(parts[1]),
          (1...16_384).contains(width), (1...16_384).contains(height),
          UInt64(width) * UInt64(height) * 4 <= 256 << 20 else {
        return nil
    }
    return (width: width, height: height)
}

private func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        func value() -> String {
            guard !arguments.isEmpty else {
                printUsage()
                exit(2)
            }
            return arguments.removeFirst()
        }
        switch argument {
        case "--kernel":
            options.machine.kernelPath = value()
        case "--initrd":
            options.machine.initrdPath = value()
        case "--append":
            options.machine.append = value()
            options.machine.appendGiven = true
        case "--firmware":
            options.machine.firmwarePath = value()
        case "--vars":
            options.machine.varsPath = value()
        case "--memory-mib":
            let text = value()
            guard let size = UInt64(text), size >= 16 else {
                printUsage()
                exit(2)
            }
            options.machine.memoryMiB = size
        case "--cpus":
            let text = value()
            guard let count = Int(text), count >= 1, count <= maximumVCpuCount else {
                FileHandle.standardError.write(Data(("ERROR: --cpus expects 1...\(maximumVCpuCount),"
                    + " got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.machine.cpuCount = count
        case "--disk":
            options.machine.diskPath = value()
        case "--disk-readonly":
            options.machine.diskReadOnly = true
        case "--no-acpi":
            options.machine.noACPI = true
        case "--no-reboot":
            options.machine.noReboot = true
        case "--screenshot":
            options.screenshotPath = value()
        case "--state-dump-dir":
            options.stateDumpDirectory = value()
        case "--nvme":
            options.machine.nvmePath = value()
        case "--nvme-readonly":
            options.machine.nvmeReadOnly = true
        case "--usb-cdrom":
            options.machine.usbCDROMPath = value()
        case "--usb-input":
            options.machine.usbInput = true
        case "--control-fifo":
            options.controlFIFOPath = value()
        case "--usb-net":
            options.machine.usbNet = true
        case "--window":
            options.window = true
        case "--virtio-gpu":
            var size: (width: UInt32, height: UInt32) = (1920, 1080)
            if let next = arguments.first, !next.hasPrefix("--") {
                arguments.removeFirst()
                guard let parsed = parseVirtioGPUSize(next) else {
                    FileHandle.standardError.write(Data(("ERROR: --virtio-gpu expects WxH with each side"
                        + " 1...16384, got \(next)\n").utf8))
                    printUsage()
                    exit(2)
                }
                size = parsed
            }
            options.machine.virtioGPUSize = SecantDisplaySize(width: size.width, height: size.height)
        case "--gpu-boot-framebuffer":
            options.machine.gpuBootFramebuffer = true
        case "--display-size":
            let text = value()
            guard let size = RamFBDisplaySize.parse(text) else {
                FileHandle.standardError.write(Data(("ERROR: --display-size expects WxH with width"
                    + " 320...7680 (a multiple of 8) and height 240...4320, got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.machine.displaySize = SecantDisplaySize(width: size.width, height: size.height)
        case "--clipboard":
            options.machine.clipboard = true
        case "--share":
            options.machine.sharePath = value()
        case "--share-readonly":
            options.machine.shareReadOnly = true
        case "--trace-fw-cfg":
            options.traceFwCfg = true
        case "--trace-mmio-stats":
            options.traceMMIOStats = true
        case "--boot-menu-wait-ms":
            let text = value()
            guard let milliseconds = BootMenuWait.parse(text) else {
                FileHandle.standardError.write(Data(("ERROR: --boot-menu-wait-ms expects"
                    + " 0...65535 milliseconds, got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.machine.bootMenuWaitMs = milliseconds
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            FileHandle.standardError.write(Data(("ERROR: unknown argument \(argument)\n").utf8))
            printUsage()
            exit(2)
        }
    }
    do {
        try options.machine.validateGPUFlags()
    } catch {
        exitWithConfigurationError(error)
    }
    return options
}

// MARK: - Reading files

// MARK: - Screenshot (V4b ramfb)

// Initialised before main() installs the SIGUSR1 handler.
private let pendingScreenshot = PendingSignalFlag()

// MARK: - vCPU state dump (SIGUSR2)

/// Set by SIGUSR2. The dump itself is written on the orchestrator thread.
private let pendingStateDump = PendingSignalFlag()

// MARK: - Main

private func main(options: Options) throws {
    let machine = SecantMachine(configuration: options.machine)
    try machine.boot(options: options)
}

extension SecantMachine {
    fileprivate func boot(options: Options) throws {
    // Diagnostics and the guest console share stdout; keep the ordering and do
    // not lose lines when stdout is a file or a pipe.
    setvbuf(stdout, nil, _IONBF, 0)
    stopRequestedByHost = { signalReceived != 0 }
    restoreHostTerminal = { restoreTerminal() }

    do {
        try options.machine.validate()
    } catch {
        exitWithConfigurationError(error)
    }
    let firmwareMode = options.machine.firmwarePath != nil
    let varsPath = options.machine.varsPath
    firmwareBootMode = firmwareMode
    rebootOnReset = !options.machine.noReboot
    // fw_cfg, the ACPI/SMBIOS tables and the MSI frame all arrive together: with
    // `--no-acpi` the machine is the V3 one, which the guest boots from the DT.
    let acpiEnabled = firmwareMode && !options.machine.noACPI
    fwCfgBootMode = acpiEnabled
    fwCfgTrace = options.traceFwCfg
    if options.traceMMIOStats {
        mmioStatistics.enable()
    }
    control.configure(cpuCount: options.machine.cpuCount)
    stateRound = StateSnapshotRound(vcpuCount: options.machine.cpuCount)
    stateDumpDirectory = options.stateDumpDirectory
    stateDumpOriginNanos = monotonicNanos()
    if let directory = options.stateDumpDirectory {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    let pageSize = UInt64(getpagesize())
    let ramSize = options.machine.memoryMiB * 1024 * 1024
    guard ramSize % pageSize == 0 else {
        throw SecantMachineError.failed("guest RAM size \(ramSize) is not a multiple of the page size \(pageSize)")
    }

    // The guest physical map must not overlap. Check it before anything runs.
    guard pcieMMIOBase >= gicDistributorBase + 0x0100_0000 else {
        throw SecantMachineError.failed("PCI MMIO window at \(hex(pcieMMIOBase)) overlaps the GIC region")
    }
    guard pcieMMIOBase + pcieMMIOSize <= pcieECAMBase else {
        throw SecantMachineError.failed("PCI MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))"
             + " overlaps the ECAM at \(hex(pcieECAMBase))")
    }
    guard pcieECAMBase + pcieECAMSize <= ramBase else {
        throw SecantMachineError.failed("PCIE ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
             + " reaches guest RAM at \(hex(ramBase))")
    }
    guard UInt64(pcieBusCount) * 0x10_0000 == pcieECAMSize else {
        throw SecantMachineError.failed("ECAM size \(hex(pcieECAMSize)) is not \(pcieBusCount) buses of 1 MiB")
    }

    // -- 1. Kernel image or firmware --------------------------------------
    var kernelData: Data?
    var firmwareData: Data?
    var kernelEntryAddress: UInt64 = 0
    var kernelEndAddress: UInt64 = 0
    var initrdData: Data?
    var initrdAddress: UInt64?
    var initrdEnd: UInt64?

    if let firmwarePath = options.machine.firmwarePath {
        let data = try readFile(firmwarePath)
        guard !data.isEmpty else {
            throw SecantMachineError.failed("firmware \(firmwarePath) is empty")
        }
        guard UInt64(data.count) <= flashBankSize else {
            throw SecantMachineError.failed("firmware \(firmwarePath) is \(data.count) bytes;"
                 + " bank 0 of the flash is \(flashBankSize) bytes")
        }
        firmwareData = data
        print("[v2] firmware: \(firmwarePath) \(data.count) bytes at \(hex(flashBase)) (read/execute)")
    } else if let kernelPath = options.machine.kernelPath {
        let data = try readFile(kernelPath)
        let header = try inspectImageHeader(data)
        kernelData = data
        kernelEntryAddress = ramBase + kernelLoadOffset + header.textOffset
        kernelEndAddress = kernelEntryAddress + header.imageSize
        print("[v2] kernel: \(kernelPath) \(data.count) bytes")
        print("[v2]   text_offset=\(hex(header.textOffset)) image_size=\(hex(header.imageSize))"
              + " flags=\(hex(header.flags))")

        if let initrdPath = options.machine.initrdPath {
            let initrd = try readFile(initrdPath)
            guard !initrd.isEmpty else {
                throw SecantMachineError.failed("initrd \(initrdPath) is empty")
            }
            initrdData = initrd
            print("[v2] initrd: \(initrdPath) \(initrd.count) bytes")
        }
    }

    // -- 2. Disk image ----------------------------------------------------
    var diskDescriptor: Int32 = -1
    var diskSize: UInt64 = 0
    if let diskPath = options.machine.diskPath {
        let flags = options.machine.diskReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(diskPath, flags)
        guard descriptor >= 0 else {
            throw SecantMachineError.failed("cannot open \(diskPath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw SecantMachineError.failed("fstat on \(diskPath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            throw SecantMachineError.failed("--disk expects a regular file, \(diskPath) is not one")
        }
        diskSize = UInt64(status.st_size)
        guard diskSize > 0, diskSize % 512 == 0 else {
            close(descriptor)
            throw SecantMachineError.failed("disk image \(diskPath) is \(diskSize) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        diskDescriptor = descriptor
        print("[v2] disk: \(diskPath) \(diskSize / 1024 / 1024) MiB"
              + " (\(diskSize / 512) sectors, \(options.machine.diskReadOnly ? "read-only" : "read-write"))")
    }

    // -- 3. GIC geometry, verified against the fixed layout ---------------
    var distributorSize = 0
    var distributorAlignment = 0
    var redistributorRegionSize = 0
    var redistributorAlignment = 0
    try check("hv_gic_get_distributor_size", hv_gic_get_distributor_size(&distributorSize))
    try check("hv_gic_get_distributor_base_alignment", hv_gic_get_distributor_base_alignment(&distributorAlignment))
    try check("hv_gic_get_redistributor_region_size", hv_gic_get_redistributor_region_size(&redistributorRegionSize))
    try check("hv_gic_get_redistributor_base_alignment", hv_gic_get_redistributor_base_alignment(&redistributorAlignment))

    print("[v2] GIC distributor: size=\(hex(UInt64(distributorSize)))"
          + " base_alignment=\(hex(UInt64(distributorAlignment)))")
    print("[v2] GIC redistributor: region_size=\(hex(UInt64(redistributorRegionSize)))"
          + " base_alignment=\(hex(UInt64(redistributorAlignment)))")

    guard distributorAlignment > 0, redistributorAlignment > 0 else {
        throw SecantMachineError.failed("GIC reported a zero base alignment (distributor \(distributorAlignment),"
             + " redistributor \(redistributorAlignment))")
    }
    guard gicDistributorBase % UInt64(distributorAlignment) == 0 else {
        throw SecantMachineError.failed("distributor base \(hex(gicDistributorBase)) is not aligned to \(hex(UInt64(distributorAlignment)))")
    }

    let redistributorSize = UInt64(redistributorRegionSize)
    let redistributorAlignmentValue = UInt64(redistributorAlignment)
    guard redistributorSize <= gicRedistributorMaximumSize else {
        throw SecantMachineError.failed("redistributor region needs \(hex(redistributorSize)) bytes but the design"
             + " reserves only \(hex(gicRedistributorMaximumSize)) (0x0A00_0000..0x0C00_0000)")
    }
    guard gicRedistributorBase % redistributorAlignmentValue == 0 else {
        throw SecantMachineError.failed("redistributor base \(hex(gicRedistributorBase)) is not aligned to \(hex(redistributorAlignmentValue))")
    }

    // How many vCPUs the GIC can host, from the size of one redistributor.
    var redistributorSizePerVCpu = 0
    try check("hv_gic_get_redistributor_size", hv_gic_get_redistributor_size(&redistributorSizePerVCpu))
    var maximumVCpus: UInt32 = 0
    try check("hv_vm_get_max_vcpu_count", hv_vm_get_max_vcpu_count(&maximumVCpus))
    guard redistributorSizePerVCpu > 0 else {
        throw SecantMachineError.failed("hv_gic_get_redistributor_size reported zero")
    }
    let perVCpuSize = UInt64(redistributorSizePerVCpu)
    let redistributorsThatFit = Int(gicRedistributorMaximumSize / perVCpuSize)
    print("[v2] GIC redistributor: one vCPU takes \(hex(perVCpuSize)) bytes;"
          + " \(redistributorsThatFit) fit in \(hex(gicRedistributorMaximumSize))")
    print("[v2] vCPUs: \(options.machine.cpuCount)"
          + " (hypervisor maximum \(maximumVCpus), GIC room \(redistributorsThatFit))")
    guard options.machine.cpuCount <= Int(maximumVCpus) else {
        throw SecantMachineError.failed("--cpus \(options.machine.cpuCount) exceeds the hypervisor maximum of \(maximumVCpus)")
    }
    guard options.machine.cpuCount <= redistributorsThatFit else {
        throw SecantMachineError.failed("--cpus \(options.machine.cpuCount) needs \(UInt64(options.machine.cpuCount) * perVCpuSize) bytes of"
             + " redistributor space, but only \(hex(gicRedistributorMaximumSize)) is reserved")
    }

    let distributorEnd = gicDistributorBase + UInt64(distributorSize)
    let redistributorEnd = gicRedistributorBase + redistributorSize
    print("[v2]   distributor \(hex(gicDistributorBase))..\(hex(distributorEnd))"
          + " redistributor \(hex(gicRedistributorBase))..\(hex(redistributorEnd))")

    guard distributorEnd <= gicRedistributorBase else {
        throw SecantMachineError.failed("distributor region \(hex(gicDistributorBase))..\(hex(distributorEnd))"
             + " overlaps the redistributor base \(hex(gicRedistributorBase))")
    }
    let overlapsUART = gicRedistributorBase < uartBase + uartSize && uartBase < redistributorEnd
    guard !overlapsUART else {
        throw SecantMachineError.failed("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " overlaps the UART at \(hex(uartBase))")
    }
    guard redistributorEnd <= pcieMMIOBase else {
        throw SecantMachineError.failed("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " reaches the PCI MMIO window at \(hex(pcieMMIOBase))")
    }

    // -- 3b. GIC MSI frame (V4a): size and alignment come from HVF ----------
    var msiRegionSize = 0
    var msiRegionAlignment = 0
    try check("hv_gic_get_msi_region_size", hv_gic_get_msi_region_size(&msiRegionSize))
    try check("hv_gic_get_msi_region_base_alignment",
          hv_gic_get_msi_region_base_alignment(&msiRegionAlignment))
    var spiINTIDBase: UInt32 = 0
    var spiINTIDCount: UInt32 = 0
    try check("hv_gic_get_spi_interrupt_range", hv_gic_get_spi_interrupt_range(&spiINTIDBase, &spiINTIDCount))

    print("[v2] GIC MSI region: size=\(hex(UInt64(msiRegionSize)))"
          + " base_alignment=\(hex(UInt64(msiRegionAlignment)))"
          + " (HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1))")
    msiRegionSizeValue = UInt64(msiRegionSize)

    if acpiEnabled {
        guard msiRegionSize > 0, msiRegionAlignment > 0 else {
            throw SecantMachineError.failed("the GIC MSI region reports size \(msiRegionSize) and alignment"
                 + " \(msiRegionAlignment); both must be non-zero")
        }
        let msiSize = UInt64(msiRegionSize)
        let msiAlignment = UInt64(msiRegionAlignment)
        guard msiFrameBase % msiAlignment == 0 else {
            throw SecantMachineError.failed("MSI frame base \(hex(msiFrameBase)) is not aligned to \(hex(msiAlignment))")
        }
        // The frame lives between the distributor and the redistributors, which
        // is the only hole in the interrupt-controller region.
        guard msiFrameBase >= distributorEnd else {
            throw SecantMachineError.failed("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) overlaps the"
                 + " distributor region, which ends at \(hex(distributorEnd))")
        }
        guard msiFrameBase + msiSize <= gicRedistributorBase else {
            throw SecantMachineError.failed("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) does not fit"
                 + " below the redistributor base \(hex(gicRedistributorBase))")
        }
        guard msiINTIDBase >= spiINTIDBase,
              msiINTIDBase + msiINTIDCount <= spiINTIDBase + spiINTIDCount else {
            throw SecantMachineError.failed("MSI INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1) are outside"
                 + " the HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1)")
        }
        print("[v2] MSI frame at \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)),"
              + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
    } else {
        print("[v2] MSI frame: disabled (--no-acpi)")
    }

    // -- 4. Guest memory placement ---------------------------------------
    var dtbAddress: UInt64
    if firmwareMode {
        // The firmware is handed the device tree at the very start of RAM.
        dtbAddress = alignUp(ramBase, 8)
        let ramEnd = ramBase + ramSize

        print("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(options.machine.memoryMiB) MiB)")
        print("[v2] firmware entry PC 0x0, DTB at \(hex(dtbAddress))")
        print("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
              + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")
        print("[v2] flash bank 0 \(hex(flashBase))..\(hex(flashBase + flashBankSize)) (code, RX),"
              + " bank 1 \(hex(flashBase + flashBankSize))..\(hex(flashBase + 2 * flashBankSize))"
              + " (variables, MMIO)")
        print("[v2] PL031 RTC at \(hex(rtcBase)) (SPI \(rtcSPI))")

        // The two flash banks and the RTC must stay clear of everything else.
        guard flashBase + 2 * flashBankSize <= gicDistributorBase else {
            throw SecantMachineError.failed("the flash banks end at \(hex(flashBase + 2 * flashBankSize)),"
                 + " above the GIC distributor at \(hex(gicDistributorBase))")
        }
        guard rtcBase >= uartBase + uartSize, rtcBase + rtcSize <= gicRedistributorBase else {
            throw SecantMachineError.failed("the PL031 at \(hex(rtcBase)) does not fit between the UART and the redistributors")
        }
        if acpiEnabled {
            // The fw_cfg window sits right above the RTC, in the hole between the
            // UART and the redistributors.
            guard fwCfgBase >= rtcBase + rtcSize, fwCfgBase + fwCfgSize <= gicRedistributorBase else {
                throw SecantMachineError.failed("the fw_cfg window \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                     + " does not fit between the PL031 (ends \(hex(rtcBase + rtcSize)))"
                     + " and the redistributors (\(hex(gicRedistributorBase)))")
            }
            print("[v2] fw_cfg at \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                  + " (ACPI and SMBIOS tables)")
        } else {
            print("[v2] fw_cfg: disabled (--no-acpi), the guest boots from the device tree")
        }
    } else {
        let kernelAddress = kernelEntryAddress
        let kernelEnd = kernelEndAddress
        if let data = initrdData {
            let address = alignUp(kernelEnd, initrdAlignment)
            initrdAddress = address
            initrdEnd = address + UInt64(data.count)
        }
        dtbAddress = alignUp(ramBase + ramSize - dtbRegionSize, 8)
        let ramEnd = ramBase + ramSize

        print("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(options.machine.memoryMiB) MiB)")
        print("[v2] kernel at \(hex(kernelAddress))..\(hex(kernelEnd)), entry PC \(hex(kernelAddress))")
        if let initrdAddress, let initrdEnd {
            print("[v2] initrd at \(hex(initrdAddress))..\(hex(initrdEnd))")
        }
        print("[v2] DTB region at \(hex(dtbAddress)) (size \(hex(dtbRegionSize)))")
        print("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
              + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")

        guard kernelEnd <= dtbAddress else {
            throw SecantMachineError.failed("kernel (ends at \(hex(kernelEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
        }
        if let initrdEnd {
            guard initrdEnd <= dtbAddress else {
                throw SecantMachineError.failed("initrd (ends at \(hex(initrdEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
            }
        }
        guard dtbAddress >= ramBase else {
            throw SecantMachineError.failed("DTB region at \(hex(dtbAddress)) is below the start of RAM")
        }
    }

    // -- 5. VM, GIC, RAM --------------------------------------------------
    try check("hv_vm_create", hv_vm_create(nil))

    let gicConfig = hv_gic_config_create()
    try check("hv_gic_config_set_distributor_base",
          hv_gic_config_set_distributor_base(gicConfig, gicDistributorBase))
    try check("hv_gic_config_set_redistributor_base",
          hv_gic_config_set_redistributor_base(gicConfig, gicRedistributorBase))
    if acpiEnabled {
        try check("hv_gic_config_set_msi_region_base",
              hv_gic_config_set_msi_region_base(gicConfig, msiFrameBase))
        try check("hv_gic_config_set_msi_interrupt_range",
              hv_gic_config_set_msi_interrupt_range(gicConfig, msiINTIDBase, msiINTIDCount))
        print("[v2] GIC MSI region configured: base \(hex(msiFrameBase)),"
              + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
    }
    try check("hv_gic_create", hv_gic_create(gicConfig))
    print("[v2] GICv3 created")

    let ramPointer = mmap(nil, Int(ramSize), PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANON, -1, 0)
    guard ramPointer != MAP_FAILED, let ramPointer else {
        throw SecantMachineError.failed("mmap of \(ramSize) bytes failed")
    }
    memset(ramPointer, 0, Int(ramSize))

    let memoryFlags: hv_memory_flags_t =
        hv_memory_flags_t(HV_MEMORY_READ) |
        hv_memory_flags_t(HV_MEMORY_WRITE) |
        hv_memory_flags_t(HV_MEMORY_EXEC)
    try check("hv_vm_map", hv_vm_map(ramPointer, ramBase, Int(ramSize), memoryFlags))
    print("[v2] mapped \(options.machine.memoryMiB) MiB at \(hex(ramBase)) (RWX)")

    func hostPointer(_ guestAddress: UInt64) -> UnsafeMutableRawPointer {
        ramPointer.advanced(by: Int(guestAddress - ramBase))
    }

    // -- 6. Load the kernel, the initrd and the device tree ---------------
    if let kernelData {
        _ = kernelData.withUnsafeBytes { bytes in
            memcpy(hostPointer(kernelEntryAddress), bytes.baseAddress!, bytes.count)
        }
        sys_icache_invalidate(hostPointer(kernelEntryAddress), kernelData.count)
    }

    if let data = initrdData, let initrdAddress {
        _ = data.withUnsafeBytes { bytes in
            memcpy(hostPointer(initrdAddress), bytes.baseAddress!, bytes.count)
        }
    }

    let layout = MachineLayout(
        ramBase: ramBase,
        ramSize: ramSize,
        gicDistributorBase: gicDistributorBase,
        gicDistributorSize: UInt64(distributorSize),
        gicRedistributorBase: gicRedistributorBase,
        gicRedistributorSize: UInt64(redistributorRegionSize),
        uartBase: uartBase,
        uartSize: uartSize,
        uartSPI: uartSPI,
        initrdStart: initrdAddress,
        initrdEnd: initrdEnd,
        bootArgs: options.machine.append,
        pcieECAMBase: pcieECAMBase,
        pcieECAMSize: pcieECAMSize,
        pcieBusCount: pcieBusCount,
        pcieMMIOBase: pcieMMIOBase,
        pcieMMIOSize: pcieMMIOSize,
        pcieINTxSPIBase: pcieINTxSPIBase,
        bootMode: firmwareMode ? .firmware : .kernel,
        flashBase: flashBase,
        flashBankSize: flashBankSize,
        rtcBase: rtcBase,
        rtcSize: rtcSize,
        rtcSPI: rtcSPI,
        cpuCount: options.machine.cpuCount,
        fwCfgBase: acpiEnabled ? fwCfgBase : nil,
        fwCfgSize: fwCfgSize
    )
    let deviceTree = buildDeviceTree(layout)
    let dtbLimit = firmwareMode ? firmwareDTBLimit : dtbRegionSize
    guard UInt64(deviceTree.count) <= dtbLimit else {
        throw SecantMachineError.failed("device tree is \(deviceTree.count) bytes, larger than the \(dtbLimit) byte region")
    }
    _ = deviceTree.withUnsafeBytes { bytes in
        memcpy(hostPointer(dtbAddress), bytes.baseAddress!, bytes.count)
    }
    print("[v2] device tree: \(deviceTree.count) bytes at \(hex(dtbAddress))")
    if firmwareMode {
        print("[v2] boot mode: firmware (x0..x3 = 0; the DTB at \(hex(dtbAddress)) is found"
              + " at the start of RAM)")
    } else {
        print("[v2] bootargs: \(options.machine.append)")
    }

    // -- 6b. Flash bank 0 (code, read/execute) and bank 1 (variables) -----
    var firmwareMapping: UnsafeMutableRawPointer?
    var firmwareMappedSize: UInt64 = 0
    var flash: CFIFlash?
    var variableStore: VariableStore?
    let rtc: PL031? = firmwareMode ? PL031(now: { UInt32(Date().timeIntervalSince1970) }) : nil
    if let firmwareData {
        // Round the image up to a whole page and map it read/execute only: the
        // guest can fetch from it but every write traps.
        let rounded = alignUp(UInt64(firmwareData.count), pageSize)
        let pointer = mmap(nil, Int(rounded), PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANON, -1, 0)
        guard pointer != MAP_FAILED, let pointer else {
            throw SecantMachineError.failed("mmap of \(rounded) bytes for the firmware failed")
        }
        memset(pointer, 0, Int(rounded))
        _ = firmwareData.withUnsafeBytes { bytes in
            memcpy(pointer, bytes.baseAddress!, bytes.count)
        }
        let codeFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_EXEC)
        try check("hv_vm_map(firmware)", hv_vm_map(pointer, flashBase, Int(rounded), codeFlags))
        firmwareMapping = pointer
        firmwareMappedSize = rounded
        print("[v2] mapped firmware at \(hex(flashBase))..\(hex(flashBase + rounded)) (RX)")

        // In read-array mode the bank reads like ordinary memory, so it is
        // mapped read-only for the guest whenever the model is in that mode;
        // a write (a CFI command) arrives as a data abort and is emulated by
        // CFIFlash, which writes changes back to the file.
        guard let varsPath else {
            throw SecantMachineError.failed("--firmware requires --vars")
        }
        let (store, contents) = try openVariableStore(varsPath)
        variableStore = store
        let model = CFIFlash(contents: contents, windowSize: flashBankSize)
        model.onWarning = { message in
            print("[v2] \(message)")
        }
        flash = model
        let bank1Base = flashBase + flashBankSize
        let mapping = VarsFlashMapping(flash: model, guestBase: bank1Base)
        // VMM_FLASH_DIRECT_MAP=0 leaves the bank unmapped so that every
        // access is emulated: the before/after measurement for this change,
        // and the documented fallback if a read-only mapping ever proves
        // unusable on some host.
        if ProcessInfo.processInfo.environment["VMM_FLASH_DIRECT_MAP"] == "0" {
            print("[v2] CFI flash bank 1 direct map disabled (VMM_FLASH_DIRECT_MAP=0)")
        } else {
            model.onReadArrayModeChange = { entered in
                mapping.notification(entered)
            }
            mapping.install()
            varsFlashMapping = mapping
        }
        print("[v2] CFI flash bank 1 at \(hex(bank1Base))"
              + "..\(hex(flashBase + 2 * flashBankSize)) (window \(flashBankSize)),"
              + " read-only direct map \(model.mappableSize) bytes while in read-array mode")
    }

    // -- 7. Devices -------------------------------------------------------
    let pl011 = PL011(raiseInterrupt: { level in
        let result = hv_gic_set_spi(32 + uartSPI, level)
        if result != 0 {
            FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi failed with "
                + hex32(UInt32(bitPattern: result)) + "\n").utf8))
        }
    }, transmit: { byte in
        var value = byte
        _ = withUnsafeBytes(of: &value) { write(STDOUT_FILENO, $0.baseAddress, 1) }
    })

    let pciBridge = PCIHostBridge(
        ecamBase: pcieECAMBase,
        busCount: pcieBusCount,
        mmioWindow: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
        spiForSlotPin: { slot, pin in
            pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: slot, pin: pin)
        },
        raiseSPI: { spi, level in
            let result = hv_gic_set_spi(32 + spi, level)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi("
                    + String(32 + spi) + ") failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n").utf8))
            }
        })
    print("[v2] PCIe host bridge: class 0x060000 in slot 0")

    let memory = GuestMemory(base: ramBase, pointer: ramPointer, size: Int(ramSize))

    // -- 6b'. Boot framebuffer (--gpu-boot-framebuffer): one host buffer that
    // BAR 0 of the virtio-gpu function maps at the BAR address.
    var bootFramebuffer: BootFramebuffer?
    if options.machine.gpuBootFramebuffer {
        guard acpiEnabled else {
            throw SecantMachineError.failed("--gpu-boot-framebuffer needs the firmware's fw_cfg; it is not available with --no-acpi")
        }
        let framebufferFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_WRITE)
        bootFramebuffer = BootFramebuffer(
            window: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
            map: { base, host, size in
                hv_vm_map(host, base, size, framebufferFlags)
            },
            unmap: { base, size in
                hv_vm_unmap(base, size)
            })
        bootFramebuffer?.onEvent = { line in
            print("[v2] \(line)")
        }
    }

    // -- 6c. fw_cfg (V4a): ACPI and SMBIOS tables -------------------------
    var fwCfg: FwCfg?
    /// V4e. Kept outside the fw_cfg scope so that a warm reset can release the
    /// frame buffer even though the exception handlers never look at it.
    var ramFB: RamFB?
    if acpiEnabled {
        let device = FwCfg(memory: memory)

        // ACPI. edk2's AcpiPlatformDxe processes the loader script and installs
        // the leaf tables again through EFI_ACPI_TABLE_PROTOCOL; the RSDP and
        // the XSDT in the file are only there for the firmware to find.
        let acpiPlatform = ACPIPlatform(
            cpuCount: options.machine.cpuCount,
            gicDistributorBase: gicDistributorBase,
            gicRedistributorBase: gicRedistributorBase,
            gicRedistributorStride: perVCpuSize,
            msiFrameBase: msiFrameBase,
            msiSPIBase: msiINTIDBase,
            msiSPICount: msiINTIDCount,
            uartBase: uartBase,
            uartINTID: 32 + uartSPI,
            ecamBase: pcieECAMBase,
            busCount: pcieBusCount,
            mmio32Base: pcieMMIOBase,
            mmio32Size: pcieMMIOSize,
            intxINTIDBase: 32 + pcieINTxSPIBase)
        let acpi = buildACPI(acpiPlatform)
        device.addFile("etc/acpi/rsdp", contents: acpi.rsdp)
        device.addFile("etc/acpi/tables", contents: acpi.tables)
        device.addFile("etc/table-loader", contents: acpi.loader)
        print("[v2] fw_cfg: etc/acpi/rsdp \(acpi.rsdp.count) bytes,"
              + " etc/acpi/tables \(acpi.tables.count) bytes,"
              + " etc/table-loader \(acpi.loader.count) bytes (\(options.machine.cpuCount) CPUs)")

        // Boot menu wait. Selector 0x000e is edk2's QemuFwCfgItemBootMenu; 1
        // enables the menu so it reads etc/boot-menu-wait, whose little endian
        // milliseconds decide the Boot Manager timeout. Serving 0 there means
        // the firmware does not linger 5 s (its Timeout default) before booting.
        guard device.setItem(BootMenuWait.menuSelector, contents: BootMenuWait.menuEnabledContents) else {
            throw SecantMachineError.failed("fw_cfg refused the boot menu item")
        }
        device.addFile(BootMenuWait.fileName,
                       contents: BootMenuWait.contents(options.machine.bootMenuWaitMs))
        print("[v2] fw_cfg: \(BootMenuWait.fileName) \(options.machine.bootMenuWaitMs) ms")

        // SMBIOS. The UUID is fresh on every boot, which is what a real machine
        // does when it is not keeping one in NVRAM.
        let uuid = UUID()
        let smbios = buildSMBIOS(SMBIOSPlatform(
            cpuCount: options.machine.cpuCount, ramBase: ramBase, ramSize: ramSize, uuid: uuid))
        device.addFile("etc/smbios/smbios-anchor", contents: smbios.anchor)
        device.addFile("etc/smbios/smbios-tables", contents: smbios.tables)
        print("[v2] fw_cfg: etc/smbios/smbios-anchor \(smbios.anchor.count) bytes,"
              + " etc/smbios/smbios-tables \(smbios.tables.count) bytes (UUID \(uuid.uuidString))")

        // V4b ramfb. The record is writable, so QemuRamfbDxe can publish the
        // frame buffer it chose; a change reconfigures the model at once.
        // With --virtio-gpu it stays published: edk2 and early boot draw to ramfb,
        // and the screenshot and window show the virtio-gpu scanout only once the
        // guest has transferred pixels to it (VirtioGPU.hasScanoutContent).
        if let bootFramebuffer {
            // Boot framebuffer mode: the same 28 byte record goes to
            // opt/org.secant/gpu-fb, and the model accepts it only at BAR 0.
            // etc/ramfb is not published, so the firmware sees one display.
            bootFramebuffer.onWarning = { message in
                print("[v2] \(message)")
            }
            device.addFile(BootFramebufferConfig.fwCfgName,
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               bootFramebuffer.configure(contents)
                           })
            print("[v2] fw_cfg: \(BootFramebufferConfig.fwCfgName) \(RamFBConfig.byteCount) bytes"
                  + " (writable, XR24, BAR 0)")
        } else {
            let ramfb = RamFB(memory: memory)
            ramfb.onWarning = { message in
                print("[v2] \(message)")
            }
            device.addFile("etc/ramfb",
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               ramfb.configure(contents)
                           })
            print("[v2] fw_cfg: etc/ramfb \(RamFBConfig.byteCount) bytes (writable, XR24)")
            ramFB = ramfb
        }
        if let size = options.machine.displaySize {
            device.addFile(RamFBDisplaySize.fwCfgName,
                           contents: RamFBDisplaySize.fwCfgContents(of: (width: size.width, height: size.height)))
            print("[v2] fw_cfg: \(RamFBDisplaySize.fwCfgName) \(size.width)x\(size.height)")
        }
        screenshot.configure(ramfb: ramFB, path: options.screenshotPath)
        fwCfg = device
    }

    // -- 6d. NVMe (V4c): a second disk on MSI-X ---------------------------
    var nvmeDescriptor: Int32 = -1
    /// V4e: kept so that a warm reset can reach the controller's queues.
    var nvmeController: NVMeController?
    if let nvmePath = options.machine.nvmePath {
        let flags = options.machine.nvmeReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(nvmePath, flags)
        guard descriptor >= 0 else {
            throw SecantMachineError.failed("cannot open \(nvmePath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw SecantMachineError.failed("fstat on \(nvmePath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw SecantMachineError.failed("--nvme expects a regular file, \(nvmePath) is not one")
        }
        guard status.st_size > 0, status.st_size % 512 == 0 else {
            close(descriptor)
            throw SecantMachineError.failed("NVMe image \(nvmePath) is \(status.st_size) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        nvmeDescriptor = descriptor
        do {
            let serial = URL(fileURLWithPath: nvmePath).lastPathComponent
            let controller = try NVMeController(fileDescriptor: descriptor,
                                                 readOnly: options.machine.nvmeReadOnly,
                                                 memory: memory, serial: serial)
            // hv_gic.h: "@param intid Interrupt identifier for the message
            // based SPI." The GICv2m frame the MADT publishes (base 80, 64
            // vectors) makes Linux compose messages with data = the INTID
            // itself, so the model's payload goes through unchanged; the
            // observed value is 80 for the first vector (see the trace).
            nonisolated(unsafe) var tracedMSIMessages = 0
            controller.connectMSI { address, intid in
                if tracedMSIMessages < 8 {
                    tracedMSIMessages += 1
                    print("[v2] nvme MSI: address=\(hex(address)) data(=INTID)=\(intid)")
                }
                let result = hv_gic_send_msi(address, intid)
                if result != 0 {
                    FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                        + hex(address) + ", intid \(intid)) failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n").utf8))
                }
            }
            pciBridge.attach(controller, slot: 2)
            nvmeController = controller
            print("[v2] nvme: \(nvmePath) \(status.st_size / 1024 / 1024) MiB"
                  + " (\(status.st_size / 512) blocks, serial \(serial),"
                  + " \(options.machine.nvmeReadOnly ? "read-only" : "read-write")), slot 2, MSI-X")
        } catch {
            close(descriptor)
            throw SecantMachineError.failed("NVMe controller setup failed: \(error)")
        }
    }

    // Virtio-pci MSI-X messages. The guest writes the INTID into the table, so
    // the data goes to the GIC unchanged, as for NVMe.
    let virtioMSISink: (UInt64, UInt32) -> Void = { address, data in
        let result = hv_gic_send_msi(address, data)
        if result != 0 {
            FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                + hex(address) + ", intid \(data)) failed with "
                + hex32(UInt32(bitPattern: result)) + "\n").utf8))
        }
    }

    var blockBackend: VirtioBlockBackend?
    /// V4e: the transport, so that a warm reset can return it to deviceStatus 0.
    var virtioPCIDevice: VirtioPCIDevice?
    var usbController: XHCIController?
    var usbKeyboard: USBKeyboard?
    var usbTablet: USBTablet?
    var usbCDROMDescriptor: Int32 = -1
    // The host side of the USB network: SecantNAT, run on its own thread.
    var usbNetwork: SecantNetwork?
    if options.machine.usbCDROMPath != nil || options.machine.usbInput || options.machine.usbNet {
        let controller = XHCIController(memory: memory)

        // The guest picks the vector and INTID when it programs the MSI-X
        // table; the numbers below only say which of the GICv2m frame's vectors
        // the model expects it to choose (NVMe first, xHCI next when both are
        // present), so the log can be compared against the guest's choice.
        let vector = nvmeDescriptor >= 0 ? UInt32(1) : UInt32(0)
        let intid = msiINTIDBase + vector
        controller.connectMSI { address, data in
            let result = hv_gic_send_msi(address, data)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                    + hex(address) + ", intid \(data)) failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n").utf8))
            }
        }

        // A ring slot the guest is still writing is re-read shortly after the
        // doorbell or poll gave up on it. An OUT endpoint would otherwise wait
        // for the guest's next doorbell and an IN one for the device, which
        // leaves a torn CBW or read stuck until the guest times out. The
        // executor is the one the BOT device uses and for the same reason: run
        // `body` off the locking thread, under `dataAbortLock`, so a re-read can
        // never touch the controller while a warm reset is putting it back.
        // A re-read that a reset overtook finds the endpoint or slot gone and
        // does nothing.
        controller.retryScheduler = { body in
            DispatchQueue.global().asyncAfter(deadline: .now() + .microseconds(200)) {
                self.dataAbortLock.withLock { body() }
            }
        }
        pciBridge.attach(controller, slot: 3)

        // Every device sits on a USB 2 root port. The model's keyboard and
        // tablet are full speed devices (the guest reports `full-speed`), and a
        // USB 2 port accepts them, so the port is described by its generation
        // and not by the link speed of the device behind it.
        // Port 1 keyboard, 2 tablet, 3 CD-ROM.
        var port = 1
        if options.machine.usbInput {
            let keyboard = USBKeyboard()
            let tablet = USBTablet()
            controller.attach(keyboard, port: 1)
            controller.attach(tablet, port: 2)
            usbKeyboard = keyboard
            usbTablet = tablet
            port = 3
            print("[v2] usb: keyboard on port 1 (full speed), absolute pointer"
                  + " tablet on port 2 (full speed), HID")
        }
        if let isoPath = options.machine.usbCDROMPath {
            // Read only: the ISO is never written to. SCSICDROM through
            // USBMassStorageBOT gives the guest a plain SCSI CD-ROM.
            let descriptor = open(isoPath, O_RDONLY)
            guard descriptor >= 0 else {
                throw SecantMachineError.failed("cannot open \(isoPath): errno \(errno)")
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                close(descriptor)
                throw SecantMachineError.failed("fstat on \(isoPath) failed")
            }
            guard (status.st_mode & S_IFMT) == S_IFREG else {
                close(descriptor)
                throw SecantMachineError.failed("--usb-cdrom expects a regular file, \(isoPath) is not one")
            }
            do {
                let media = try SCSICDROM(fileDescriptor: descriptor)
                let bot = USBMassStorageBOT(media: media)
                // The device announces host-bound data from whatever thread
                // queued it. Running the resulting poll under `dataAbortLock`
                // keeps it out of a warm reset, which holds the same lock while
                // it puts the controller back; the announcement is already
                // asynchronous, so a vCPU that holds the lock can still make
                // one without deadlocking on itself.
                bot.notificationExecutor = { body in
                    DispatchQueue.global().async {
                        self.dataAbortLock.withLock { body() }
                    }
                }
                controller.attach(bot, port: port)
                usbCDROMDescriptor = descriptor
                print("[v2] usb-cdrom: \(isoPath) \(status.st_size / 1024) KiB"
                      + " (\(status.st_size / Int64(SCSICDROM.sectorSize)) sectors of"
                      + " \(SCSICDROM.sectorSize) bytes, read-only), port \(port)")
                port += 1
            } catch {
                close(descriptor)
                throw SecantMachineError.failed("USB CD-ROM setup failed: \(error)")
            }
        }
        if options.machine.usbNet {
            // The adapter's own address is the one the guest reports; the host
            // side is the SecantNAT gateway, which the NAT answers for itself.
            let device = USBNCMDevice(guestMACAddress: [0x52, 0x54, 0x00, 0x12, 0x34, 0x56])
            // SecantNAT's replies come from its own thread: hand them to the
            // device, which announces them through the executor below.
            do {
                let network = try SecantNetwork(onFrame: { [weak device] frame in
                    device?.receive(frame: frame)
                })
                device.onTransmit = { frame in network.send(frame: frame) }
                usbNetwork = network
            } catch {
                throw SecantMachineError.failed("USB network setup failed: \(error)")
            }
            // The announcement runs off the thread that queued the frame, under
            // `dataAbortLock`, the same rule the mass-storage device follows, so
            // a poll never touches the controller while a warm reset is putting
            // it back.
            device.notificationExecutor = { body in
                DispatchQueue.global().async {
                    self.dataAbortLock.withLock { body() }
                }
            }
            controller.attach(device, port: port)
            port += 1
            print("[v2] usb-net: USB CDC-NCM on port \(port - 1) (full speed),"
                  + " guest MAC 52:54:00:12:34:56, SecantNAT on 10.0.2.0/24")
        }
        usbController = controller
        print("[v2] xhci: PCI slot 3, one \(XHCIController.barSize) byte BAR,"
              + " MSI-X (expected vector \(vector), INTID \(intid); the guest"
              + " chooses the table entry),"
              + " \(XHCIController.portCount) USB 2 ports")
    }

    if ProcessInfo.processInfo.environment["VMM_TRACE_XHCI"] != nil {
        xhciTraceEnabled = true
        print("[v2] tracing the xHCI BAR: the guest's BAR assignment is logged,"
              + " then every access to the \(hex(XHCIController.barSize)) byte window")
    }

    if diskDescriptor >= 0 {
        do {
            let backend = try VirtioBlockBackend(fileDescriptor: diskDescriptor,
                                                 readOnly: options.machine.diskReadOnly,
                                                 memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory)
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 1)
            blockBackend = backend
            virtioPCIDevice = device
            print("[v2] virtio-blk: slot 1, INTx pin A -> SPI"
                  + " \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1))"
                  + " (INTID \(32 + pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1)))")
        } catch {
            throw SecantMachineError.failed("virtio-blk backend setup failed: \(error)")
        }
    }

    // -- 7b. virtio-gpu (V4f): a 2D display on PCI slot 4 -----------------
    var virtioGPUBackend: VirtioGPU?
    var virtioGPUPCIDevice: VirtioPCIDevice?
    if let size = options.machine.virtioGPUSize {
        let backend = VirtioGPU(width: size.width, height: size.height, memory: memory)
        let device = VirtioPCIDevice(backend: backend, memory: memory, bootFramebuffer: bootFramebuffer)
        device.connectMSI(virtioMSISink)
        pciBridge.attach(device, slot: 4)
        virtioGPUBackend = backend
        virtioGPUPCIDevice = device
        screenshot.attach(gpu: backend)
        screenshot.attach(bootFramebuffer: bootFramebuffer)
        // Slot 4 shares the swizzle of slot 0, so pin A lands on SPI 3 (INTID 35), the
        // same line the ACPI _PRT and the device tree name for it.
        let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 4, pin: 1)
        print("[v2] virtio-gpu: slot 4, preferred \(size.width)x\(size.height),"
              + " INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
        if bootFramebuffer != nil {
            print("[v2] virtio-gpu: BAR 0 is the 16 MiB boot framebuffer (prefetchable),"
                  + " registers on BAR 2")
        }
    }

    // -- 7c. virtio-console (V4f): the clipboard port on PCI slot 6 -------
    var virtioConsoleBackend: VirtioConsole?
    var virtioConsolePCIDevice: VirtioPCIDevice?
    if options.machine.clipboard {
        let backend = VirtioConsole(memory: memory)
        let device = VirtioPCIDevice(backend: backend, memory: memory)
        device.connectMSI(virtioMSISink)
        pciBridge.attach(device, slot: 6)
        // The bridge answers `send` by asking the transport to service port 1's
        // receive queue. The device is kept by `Devices`, so the weak capture holds.
        backend.requestService = { [weak device] index in device?.serviceQueueFromHost(index: index) }
        virtioConsoleBackend = backend
        virtioConsolePCIDevice = device
        // The bridge keeps itself alive through its timer and the console callback.
        _ = ClipboardBridge(console: backend)
        let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 6, pin: 1)
        print("[v4f] virtio-console: clipboard port slot 6")
        print("[v4f] virtio-console: INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
    }
    // -- 7c. virtio-fs (V4f): a host directory on PCI slot 5 --------------
    var virtioFSBackend: VirtioFS?
    var virtioFSPCIDevice: VirtioPCIDevice?
    if let sharePath = options.machine.sharePath {
        do {
            let backend = try VirtioFS(shareRoot: sharePath, readOnly: options.machine.shareReadOnly, memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory)
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 5)
            virtioFSBackend = backend
            virtioFSPCIDevice = device
        } catch {
            throw SecantMachineError.failed("virtio-fs: cannot open the shared directory \(sharePath): \(error)")
        }
        // Slot 5 has the swizzle of slot 1 (the same four-slot cycle), so pin A
        // shares SPI \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 5, pin: 1)) with
        // virtio-blk; the _PRT and the interrupt map cover slot 5 the same way.
        print("[v4f] virtio-fs: \(sharePath) tag=share slot 5"
              + (options.machine.shareReadOnly ? " read-only" : "")
              + " INTx pin A -> SPI \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 5, pin: 1))")
    } else if options.machine.shareReadOnly {
        throw SecantMachineError.failed("--share-readonly needs --share <dir>")
    }

    let devices = Devices(pl011: pl011, pci: pciBridge, blockBackend: blockBackend,
                          diskDescriptor: diskDescriptor, flash: flash,
                          variableStore: variableStore, rtc: rtc, fwCfg: fwCfg, memory: memory,
                          firmwareMode: firmwareMode,
                          usbController: usbController, usbKeyboard: usbKeyboard,
                          usbTablet: usbTablet,
                          ramFB: ramFB, virtioPCI: virtioPCIDevice, nvme: nvmeController,
                          virtioGPUPCI: virtioGPUPCIDevice,
                          virtioConsolePCI: virtioConsolePCIDevice,
                          virtioFSPCI: virtioFSPCIDevice,
                          bootFramebuffer: bootFramebuffer)

    // -- 8. Threads -------------------------------------------------------
    makeTerminalRaw()
    installSignalHandlers()

    let entryPC = firmwareMode ? 0 : kernelEntryAddress
    let dtbEntryAddress = dtbAddress

    // One thread per vCPU: hv_vcpu_create and hv_vcpu_run must run on the
    // thread that owns the vCPU, so the whole life of a vCPU stays here.
    var vcpuThreads: [pthread_t] = []
    vcpuThreads.reserveCapacity(options.machine.cpuCount)
    for index in 0 ..< options.machine.cpuCount {
        let thread = try startThread {
            let code: Int32
            do {
                code = try self.runVirtualCPU(index: index, entryPC: entryPC,
                                         dtbAddress: dtbEntryAddress, devices: devices)
            } catch {
                self.exitOnThreadError(error)
            }
            self.control.recordExit(index: index, code: code)
            // A vCPU that stopped on its own (SYSTEM_OFF, a fatal fault) takes the
            // whole machine down; the others leave hv_vcpu_run through the kick.
            //
            // A failure is also recorded against the reset barrier: a reset that
            // another vCPU asks for before the exit request is seen must not wait
            // for a thread that is gone.
            if code != 0 {
                self.control.noteVCpuFailure(index)
            }
            self.control.requestExit()
        }
        vcpuThreads.append(thread)
    }
    let stdinThreadID = try startThread {
        self.readStandardInput(pl011: pl011, keyboard: devices.usbKeyboard)
    }
    // `--control-fifo` needs the USB devices, so it only starts with `--usb-input`.
    var controlThreadID: pthread_t?
    if let path = options.controlFIFOPath {
        if let keyboard = devices.usbKeyboard, let tablet = devices.usbTablet {
            let descriptor = try openControlFIFO(path: path)
            let ramFB = devices.ramFB
            controlThreadID = try startThread {
                self.readControlFIFO(descriptor: descriptor, keyboard: keyboard,
                                tablet: tablet, ramFB: ramFB)
            }
            print("[ctl] control FIFO \(path)")
        } else {
            print("[ctl] --control-fifo needs --usb-input; ignored")
        }
    }

    // `--window`: the display window opens on the main thread, where AppKit
    // runs. Its frames come through a gate that closes before guest RAM is
    // unmapped at the end of the run.
    let displayFrames: DisplayFrameGate? = options.window
        ? DisplayFrameGate(ramFB: devices.ramFB, gpu: virtioGPUBackend,
                           bootFramebuffer: devices.bootFramebuffer,
                           isPaused: { self.control.isResetRequested })
        : nil
    if let displayFrames {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                DisplayWindowController.open(
                    captureSource: { displayFrames.capture(into: $0) },
                    keyboard: devices.usbKeyboard, tablet: devices.usbTablet,
                    onStop: { self.control.requestExit() })
            }
        }
        print("[ui] --window: display window open, input \(devices.usbKeyboard == nil ? "off" : "on")")
    }

    // -- 9. Orchestrate ----------------------------------------------------
    //
    // Two waiting states. Normally the loop only watches for the exit request
    // (and SIGUSR1). A PSCI SYSTEM_RESET, however, sets the reset request and
    // every vCPU leaves hv_vcpu_run; the loop then waits for the last arrival,
    // puts the machine back on this thread and releases the barrier.
    //
    // The reset still runs under `dataAbortLock`, even though no vCPU is in a
    // data abort at that point: it keeps the reset single-caller against the
    // data-abort path, as the device models require.
    //
    // Two input paths run on their own threads and are *not* serialised by that
    // lock, so each is safe through its own device locks instead:
    //
    // - The stdin thread calls `pl011.receive`, which takes only the PL011's
    //   own lock, so a keystroke can land in the middle of the reset. What makes
    //   that harmless is the order, not the lock. The GIC is reset first and
    //   every step after it only settles state inside one device model, so the
    //   line a late `receive` asserts is tracked by the PL011 itself and reaches
    //   a GIC that is already fresh; the byte is either kept as input for the
    //   new boot or dropped by `PL011.reset()` when that step comes after it.
    //
    // - The same thread can also call `pressOnKeyboard`, which queues reports on
    //   `USBKeyboard` and lets the controller poll them. `USBKeyboard` guards
    //   its queue with its own lock, and the poll (`XHCIController.pollDevice`)
    //   runs under the controller's lock, so a report is either queued before
    //   the xHCI reset and dropped by `USBKeyboard.reset()`/`XHCIController.reset()`,
    //   or queued after it as input for the new boot. The device announces the
    //   data from its own thread, but the VMM installs an executor that takes
    //   `dataAbortLock` before polling, and an announcement overtaken by a reset
    //   is dropped by the device's generation counter.
    //
    // Neither case can leave a device or RAM in a half-reset state.
    let started = monotonicNanos()
    var resetGuard = WarmResetLoopGuard()
    var resetCount = 0
    // Everything a boot loader writes into RAM, so that a warm reset can put
    // it back: the device tree always, the kernel and initrd in --kernel mode.
    let bootImages = BootImages(deviceTree: deviceTree, dtbAddress: dtbAddress,
                                kernel: kernelData, kernelAddress: kernelData == nil ? nil : kernelEntryAddress,
                                initrd: initrdData, initrdAddress: initrdAddress)
    orchestrate: while !control.shouldExit && !externalStopRequested() {
        if control.isResetRequested {
            // Drop a screenshot that was asked for during the reset: the frame
            // buffer is about to be released, so a frame written now would be
            // the previous boot's, or nothing at all.
            _ = pendingScreenshot.consume()

            // No vCPU runs from here until finishReset(), so nothing can touch
            // the devices or the GIC while they are being put back. The wait is
            // polled rather than a condition wait: a vCPU that stops for the
            // signal never arrives, and the run has to be able to end.
            //
            // A vCPU that stopped for good can never arrive either. Waiting for
            // it would spin here for ever, so that case ends the run as a
            // failure — the same rule as any other vCPU failure: one vCPU
            // stopping takes the whole machine down.
            barrier: while true {
                switch control.resetBarrierOutcome {
                case .failed:
                    print("[v4e] warm reset abandoned: a vCPU stopped for good before the"
                          + " barrier, so the machine cannot be put back")
                    control.setExitCode(1)
                    break orchestrate
                case .satisfied:
                    break barrier
                case .waiting:
                    if control.shouldExit || externalStopRequested() {
                        break orchestrate
                    }
                }
                usleep(1000)
            }

            // The guard is consulted before anything is put back, so a firmware
            // that resets in a loop ends the run instead of restarting for ever.
            let mayReboot = resetGuard.allowReset(at: monotonicNanos())
            guard mayReboot else {
                print("[v4e] warm reset refused: \(resetGuard.resetsInWindow) resets"
                      + " within \(resetGuard.window / 1_000_000_000) s, treating this as a"
                      + " reset loop and stopping the VMM")
                control.setExitCode(1)
                break orchestrate
            }

            resetCount += 1
            print("[v4e] warm reset #\(resetCount)")

            try dataAbortLock.withLock {
                try performWarmReset(devices: devices, images: bootImages)
            }
            control.resetPhases()
            control.finishReset()
            continue orchestrate
        }

        usleep(10_000)
        // SIGUSR1 only sets a flag; the frame is written here, off the signal
        // handler, so that ImageIO never runs inside it.
        if pendingScreenshot.consume() {
            if let line = screenshot.writeFrame(reason: "SIGUSR1") {
                print(line)
            }
        }
        if pendingStateDump.consume() {
            performStateDump(memory: devices.memory)
        }
    }
    let elapsed = monotonicNanos() - started

    control.requestExit()
    control.kickAllVCpus()
    restoreTerminal()

    for thread in vcpuThreads {
        pthread_join(thread, nil)
    }
    pthread_join(stdinThreadID, nil)
    if let controlThreadID {
        pthread_join(controlThreadID, nil)
    }
    // The display window stops reading guest RAM here, before it is unmapped.
    displayFrames?.close()

    // The last frame is written once the vCPUs have stopped, while guest RAM
    // is still mapped: the frame buffer lives in guest RAM, so this has to
    // happen before the teardown below pulls it out from under ImageIO.
    if screenshot.writeFrame(reason: "exit") != nil {
        // The line is printed below, with the rest of the summary.
    }

    if nvmeDescriptor >= 0 {
        close(nvmeDescriptor)
    }
    if usbCDROMDescriptor >= 0 {
        close(usbCDROMDescriptor)
    }
    usbNetwork?.stop()

    hv_vm_destroy()
    munmap(ramPointer, Int(ramSize))
    if let firmwareMapping {
        // munmap needs the same length; it was rounded up to a page when mapped.
        munmap(firmwareMapping, Int(firmwareMappedSize))
    }
    if diskDescriptor >= 0 {
        close(diskDescriptor)
    }
    if let variableStore {
        _ = fsync(variableStore.descriptor)
        close(variableStore.descriptor)
    }

    if let summary = screenshot.summary() {
        print("[v2] screenshot: \(summary)")
    }
    if let virtioGPUBackend {
        print("[v2] \(virtioGPUBackend.summary())")
    }
    if let virtioConsoleBackend {
        print("[v4f] \(virtioConsoleBackend.summary())")
    }
    if let virtioFSBackend {
        print("[v4f] \(virtioFSBackend.summary())")
    }
    if let varsFlashMapping {
        print("[v2] vars flash mapping: \(varsFlashMapping.summary())")
    }

    let exitCode = control.currentExitCode()
    print("")
    print("[v2] stopped after \(String(format: "%.2f", Double(elapsed) / 1e9)) s: \(control.summary())")
    for line in control.perVCpuSummary() {
        print("[v2] \(line)")
    }
    if let variableStore {
        print("[v2] variable store: \(variableStore.summary())")
    }
    if let pmu = control.performanceMonitorSummary() {
        print("[v2] \(pmu)")
    }
    printMMIOStatistics()
    if signalReceived != 0 {
        exit(128 + signalReceived)
    }
    exit(exitCode)
}
}

// MARK: - Signals

nonisolated(unsafe) private var signalHandlerInstalled = false

private func installSignalHandlers() {
    guard !signalHandlerInstalled else { return }
    signalHandlerInstalled = true
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { number in
        signalReceived = number
    }
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGALRM] {
        sigaction(number, &action, nil)
    }
    // SIGUSR1 asks for a screenshot; it must not stop the VMM, so it is
    // handled separately from the signals that do.
    var userAction = sigaction()
    userAction.__sigaction_u.__sa_handler = { _ in
        pendingScreenshot.raise()
    }
    sigemptyset(&userAction.sa_mask)
    userAction.sa_flags = 0
    sigaction(SIGUSR1, &userAction, nil)
    // SIGUSR2 asks for a vCPU state dump, handled the same way: a flag only.
    var dumpAction = sigaction()
    dumpAction.__sigaction_u.__sa_handler = { _ in
        pendingStateDump.raise()
    }
    sigemptyset(&dumpAction.sa_mask)
    dumpAction.sa_flags = 0
    sigaction(SIGUSR2, &dumpAction, nil)
    atexit {
        restoreTerminal()
    }
}

// MARK: - Standard input

extension SecantMachine {
/// Terminal input thread: raw byte stream into the PL011 receive FIFO.
/// Ctrl-] (0x1D) asks the VMM to stop.
///
/// With `--usb-input` the same bytes are also pressed on the USB keyboard, so a
/// key reaches edk2's USB console as well as its serial console. A
/// `TerminalKeyDecoder` folds the escape sequences a terminal sends for the
/// arrow and editing keys, so one arrow press arrives as one key instead of
/// Escape, `[` and a shifted letter. Each key is pressed and released so that
/// the next one arrives as a fresh report; a short pause leaves room for the
/// guest's interrupt endpoint to collect it.
private func readStandardInput(pl011: PL011, keyboard: USBKeyboard?) {
    defer { restoreTerminal() }

    var buffer = [UInt8](repeating: 0, count: 256)
    var decoder = TerminalKeyDecoder()
    readLoop: while !control.shouldExit && signalReceived == 0 {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 100)
        if ready < 0 {
            if errno == EINTR { continue }
            break readLoop
        }
        if ready == 0 { continue }

        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count <= 0 {
            // EOF (e.g. stdin connected to /dev/null) or a read error: the
            // guest keeps running without console input.
            break readLoop
        }
        for index in 0 ..< count {
            let byte = buffer[index]
            // One key press takes tens of milliseconds, so an exit request or a
            // Ctrl-] that arrives mid-chunk has to be seen between keys rather
            // than after the whole burst.
            if control.shouldExit || signalReceived != 0 {
                break readLoop
            }
            if byte == 0x1d {
                FileHandle.standardError.write(Data("[v2] Ctrl-] received, stopping\n".utf8))
                control.requestExit()
                control.kickAllVCpus()
                break readLoop
            }
            // The UART model holds 32 bytes; pace the feed so that a burst
            // (pasted line) is not lost while the guest drains the FIFO.
            if index > 0 {
                usleep(300)
            }
            control.noteInput()
            pl011.receive(byte)
            if let keyboard, let key = decoder.feed(byte) {
                pressOnKeyboard(key, keyboard: keyboard)
            }
        }
        // The chunk ends here: a lone Escape now confirms, and an unfinished
        // sequence waits for the next chunk.
        if let keyboard, let key = decoder.flush() {
            pressOnKeyboard(key, keyboard: keyboard)
        }
    }
}

/// Types one key on the USB keyboard as a press followed by a release, with
/// every modifier the key names held around it.
///
/// The keyboard queue holds state *changes*, so pressing without releasing
/// would leave the key down and the same character could not be typed twice.
/// `USBKeymap.pressSequence` decides the order: modifiers down (control, shift,
/// alt, meta), the key down and up, then the modifiers up in reverse. The
/// interrupt interval is cosmetic in this model (the guest's TD is completed by
/// the data-ready callback), so the pause is only there to let the guest collect
/// both reports before the next key.
private func pressOnKeyboard(_ key: USBKeymap.Key, keyboard: USBKeyboard) {
    var releasing = false
    for stroke in USBKeymap.pressSequence(for: key) {
        // Hold the whole chord for one interval before the first release, so
        // the guest has collected every part of it, then pause after the last
        // release before the next key.
        if !stroke.down && !releasing {
            releasing = true
            usleep(20_000)
        }
        if stroke.down {
            keyboard.keyDown(usage: stroke.usage)
        } else {
            keyboard.keyUp(usage: stroke.usage)
        }
    }
    usleep(20_000)
}

// MARK: - Control FIFO

/// Opens `--control-fifo`, creating the FIFO with mkfifo when it is missing. It
/// is opened O_RDWR, so a writer closing its end never makes the reader see
/// end-of-file.
private func openControlFIFO(path: String) throws -> Int32 {
    var status = stat()
    if stat(path, &status) == 0 {
        guard (status.st_mode & S_IFMT) == S_IFIFO else {
            throw SecantMachineError.failed("--control-fifo \(path) exists and is not a FIFO")
        }
    } else if mkfifo(path, 0o600) != 0 {
        throw SecantMachineError.failed("cannot create control FIFO \(path): errno \(errno)")
    }
    let descriptor = open(path, O_RDWR)
    guard descriptor >= 0 else {
        throw SecantMachineError.failed("cannot open control FIFO \(path): errno \(errno)")
    }
    return descriptor
}

/// Reads control commands from the FIFO, one per line, until the VMM stops.
///
/// Like the stdin thread, it calls the keyboard and the tablet directly: both
/// take their own locks, so no lock is held here across a command.
private func readControlFIFO(descriptor: Int32, keyboard: USBKeyboard,
                             tablet: USBTablet, ramFB: RamFB?) {
    defer { close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 256)
    var pending: [UInt8] = []
    /// The last pointer position sent, so a click without coordinates lands
    /// where the pointer already is.
    var pointer: (x: UInt16, y: UInt16) = (0, 0)
    readLoop: while !control.shouldExit && signalReceived == 0 {
        var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pollDescriptor, 1, 100)
        if ready < 0 {
            if errno == EINTR { continue }
            break readLoop
        }
        if ready == 0 { continue }

        let count = read(descriptor, &buffer, buffer.count)
        if count <= 0 { break readLoop }
        pending.append(contentsOf: buffer[0..<count])
        while let newline = pending.firstIndex(of: 0x0A) {
            var line = String(decoding: pending[..<newline], as: UTF8.self)
            pending.removeFirst(newline + 1)
            if line.hasSuffix("\r") { line.removeLast() }
            runControlLine(line, pointer: &pointer, keyboard: keyboard,
                           tablet: tablet, ramFB: ramFB)
            if control.shouldExit || signalReceived != 0 { break readLoop }
        }
    }
}

/// Runs one line of the control FIFO. Blank lines and comments are skipped; a
/// malformed line prints `[ctl] ignored` and never stops the VMM.
private func runControlLine(_ line: String, pointer: inout (x: UInt16, y: UInt16),
                            keyboard: USBKeyboard, tablet: USBTablet, ramFB: RamFB?) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.hasPrefix("#") { return }
    guard let command = ControlCommand.parse(line) else {
        print("[ctl] ignored: \(line)")
        return
    }
    switch command {
    case let .key(modifiers, usage):
        // Each step is held for about 20 ms, so the guest collects every report.
        for stroke in ControlCommand.keyStrokes(modifiers: modifiers, usage: usage) {
            if stroke.down {
                keyboard.keyDown(usage: stroke.usage)
            } else {
                keyboard.keyUp(usage: stroke.usage)
            }
            usleep(20_000)
        }

    case let .hold(milliseconds):
        holdControl(milliseconds: milliseconds)

    case let .type(text):
        // Every byte must have a key, or nothing is typed at all.
        let keys = text.utf8.map { USBKeymap.key(for: $0) }
        guard keys.allSatisfy({ $0 != nil }) else {
            print("[ctl] ignored: \(line)")
            return
        }
        for key in keys.compactMap({ $0 }) {
            pressOnKeyboard(key, keyboard: keyboard)
        }

    case let .move(position):
        pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)

    case let .click(button, position):
        if let position {
            pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)
        }
        clickPointer(button, at: pointer, tablet: tablet)

    case let .doubleClick(position):
        if let position {
            pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)
        }
        clickPointer(.left, at: pointer, tablet: tablet)
        usleep(50_000)
        clickPointer(.left, at: pointer, tablet: tablet)
    }
}

/// Waits `milliseconds`, in steps, so that a stop request is seen during a long
/// hold.
private func holdControl(milliseconds: Int) {
    var remaining = milliseconds
    while remaining > 0 && !control.shouldExit && signalReceived == 0 {
        let step = min(remaining, 100)
        usleep(useconds_t(step * 1000))
        remaining -= step
    }
}

/// Moves the tablet pointer to a frame pixel. The frame is the ramfb one, or
/// 1024 by 768 when no frame is configured yet.
private func movePointer(to position: PointerPosition, tablet: USBTablet,
                         ramFB: RamFB?) -> (x: UInt16, y: UInt16) {
    var width = ControlCommand.defaultFrameWidth
    var height = ControlCommand.defaultFrameHeight
    if let config = ramFB?.config {
        width = Int(config.width)
        height = Int(config.height)
    }
    let (x, y) = ControlCommand.scaled(x: position.x, y: position.y,
                                       width: width, height: height)
    tablet.pointerMove(x: x, y: y, buttons: 0, wheel: 0)
    return (x, y)
}

/// Presses and releases one button at the pointer's position, about 30 ms apart.
private func clickPointer(_ button: PointerButton, at pointer: (x: UInt16, y: UInt16),
                          tablet: USBTablet) {
    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: button.mask, wheel: 0)
    usleep(30_000)
    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)
}

}

// MARK: - Entry point

/// Runs the VMM. This is the only place where a set-up error from main() ends the process.
private func runCommandLine(_ options: Options) {
    do {
        try main(options: options)
    } catch {
        exitWithError(error)
    }
}

private let parsedOptions = parseOptions()
if parsedOptions.window {
    guard parsedOptions.machine.firmwarePath != nil else {
        FileHandle.standardError.write(Data("ERROR: --window needs --firmware\n".utf8))
        printUsage()
        exit(2)
    }
    // AppKit needs the main thread, so the whole VMM (set-up, vCPU threads,
    // control loop) runs on a secondary thread and this thread runs the
    // application loop. The VMM ends the process itself with exit().
    runDisplayApplication {
        do {
            _ = try startThread { runCommandLine(parsedOptions) }
        } catch {
            exitOnThreadError(error)
        }
    }
} else {
    runCommandLine(parsedOptions)
}
