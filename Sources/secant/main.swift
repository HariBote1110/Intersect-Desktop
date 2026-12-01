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
import SecantDisplay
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
    /// `--trace-latency <path>`: write the host-input-to-guest latency events here.
    var latencyTracePath: String?
    /// `--window`: show the guest display in a window on the main thread.
    var window = false
    /// `--no-auto-resize`: with `--window` and `--virtio-gpu`, keep the guest at its preferred
    /// size instead of asking it to follow the window's size.
    var noAutoResize = false
}

private func printUsage() {
    let text = """
    usage: v2 --kernel <Image> [--initrd <file>] [--append <bootargs>] [--memory-mib <n>]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--cpus <n>]
              [--no-reboot]
           v2 --firmware <code.fd> --vars <file> [--memory-mib <n>] [--no-acpi]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--trace-fw-cfg]
              [--cpus <n>] [--screenshot <path.png>] [--nvme <file>] [--nvme-readonly]
              [--usb-cdrom <iso>] [--usb-answer-media <file>] [--usb-input] [--usb-net]
              [--control-fifo <path>] [--trace-latency <path>]
              [--window] [--virtio-gpu [<WxH>]] [--virtio-gpu-3d] [--virtio-gpu-hostmem <size>]
              [--clipboard] [--share <dir>]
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
      --tpm-state <file>   give the machine a TPM 2.0 (CRB) whose state is kept in
                           <file>, created on first use; needs --firmware, not --no-acpi
      --usb-cdrom <iso>    expose a read only ISO image as a USB CD-ROM
                           (/dev/sr0) on PCI slot 3, MSI-X with an INTx fallback
                           (DT boots, which publish no MSI frame, use INTx)
      --usb-answer-media <file>
                           expose a second read only image as a USB CD-ROM, after the
                           --usb-cdrom one (the answer file for unattended setup)
      --usb-input          attach a USB boot keyboard and an absolute pointer
                           tablet to the same xHCI controller (terminal input
                           feeds the keyboard)
      --control-fifo <path>
                           read control commands from this FIFO, created with mkfifo
                           when missing, one per line: key <combo> (e.g. alt+tab,
                           ctrl+alt+delete), type <text>, move <x> <y>, click [left|right]
                           [<x> <y>], dblclick [<x> <y>], hold <ms>, power (the power button,
                           ACPI only), resize <width> <height> (the guest display, with
                           --virtio-gpu); the input verbs need --usb-input
      --trace-latency <path>
                           write the latency trace (host input to guest reaction, one
                           tab-separated event per line) to this file; off by default
      --usb-net            attach a USB CDC-NCM network adapter (MAC 52:54:00:12:34:56)
                           to the same xHCI controller; SecantNAT gives the guest a
                           user-mode NAT on 10.0.2.0/24 (gateway 10.0.2.2, DNS 10.0.2.3)
      --window             show the guest display in a window (firmware mode); the
                           keyboard and mouse go to the guest when --usb-input is
                           given; closing the window, or Cmd+Q, stops the VMM
      --no-auto-resize     with --window and --virtio-gpu: the guest keeps its preferred
                           size; by default a settled window size is sent to the guest,
                           which switches its display to it
      --virtio-gpu [<WxH>] attach a virtio-gpu 2D device on PCI slot 4 with this preferred
                           display size (default 1920x1080, each side 1...16384); the
                           screenshots then show its scanout instead of ramfb
      --display-size <WxH> the only frame size ramfb offers (firmware mode): width 320...7680
                           and a multiple of 8, height 240...4320; the firmware starts at it
      --virtio-gpu-3d     with --virtio-gpu: the device offers the VIRGL, RESOURCE_BLOB and
                           CONTEXT_INIT feature bits and the Neptune capset (7); 3D
                           commands are not served yet
      --virtio-gpu-hostmem <size>  with --virtio-gpu-3d: length of the host visible shared memory
                           region (power of two, 64M...64G, default 8G); blobs map into it
      --gpu-deps <dir>     with --virtio-gpu-3d: the gpu-deps prefix (scripts/build-gpu-deps.sh)
                           the 3D renderer (virglrenderer and ANGLE) is opened from; without it,
                           SECANT_GPU_DEPS is used, else the device has the Neptune capset only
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
/// thread-level catches in the window path call it.
private func exitWithError(_ error: Error) -> Never {
    let description = (error as? CustomStringConvertible)?.description ?? "\(error)"
    FileHandle.standardError.write(Data(("ERROR: " + description + "\n").utf8))
    restoreTerminal()
    exit(1)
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

/// `--probe-gpu <dir>`: prints the capsets the renderer offers, then exits.
private func runGPUProbe(_ prefix: URL) -> Never {
    do {
        let capsets = try probeGPU3DRenderer(prefix: prefix)
        print("probe-gpu: renderer opened from \(prefix.path) on the GPU thread")
        for capset in capsets {
            let head = capset.data.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
            print("probe-gpu: capset \(capset.id) max_version \(capset.maxVersion) size \(capset.data.count) data \(head)")
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("ERROR: probe-gpu: \(error)\n".utf8))
        exit(1)
    }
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
        case "--tpm-state":
            options.machine.tpmStateURL = URL(fileURLWithPath: value())
        case "--usb-cdrom":
            options.machine.usbCDROMPath = value()
        case "--usb-answer-media":
            options.machine.usbAnswerMediaPath = value()
        case "--usb-input":
            options.machine.usbInput = true
        case "--control-fifo":
            options.controlFIFOPath = value()
        case "--trace-latency":
            options.latencyTracePath = value()
        case "--usb-net":
            options.machine.usbNet = true
        case "--window":
            options.window = true
        case "--no-auto-resize":
            options.noAutoResize = true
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
        case "--virtio-gpu-3d":
            options.machine.virtioGPU3D = true
        case "--virtio-gpu-hostmem":
            let text = value()
            guard let bytes = parseVirtioGPUHostMemory(text) else {
                FileHandle.standardError.write(Data(("ERROR: --virtio-gpu-hostmem expects a power of two"
                    + " from 64M to 64G (for example 8G), got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.machine.virtioGPUHostMemory = bytes
        case "--gpu-deps":
            options.machine.gpuDepsPrefix = URL(fileURLWithPath: value(), isDirectory: true)
        case "--probe-gpu":
            // Hidden: opens the 3D renderer from a gpu-deps prefix on the GPU thread and prints its
            // capsets. Starts no guest.
            runGPUProbe(URL(fileURLWithPath: value(), isDirectory: true))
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
    options.machine = options.machine.resolvingGPUDeps(environment: ProcessInfo.processInfo.environment)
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
    /// Runs the machine as the CLI does: set-up, start, the CLI's own threads (the
    /// terminal, the control FIFO and the window), then waiting for the machine to stop.
    /// The exit status is decided here, not in the library.
    fileprivate func boot(options: Options) throws {
    // Diagnostics and the guest console share stdout; keep the ordering and do
    // not lose lines when stdout is a file or a pipe.
    setvbuf(stdout, nil, _IONBF, 0)
    stopRequestedByHost = { signalReceived != 0 }
    onStopBegun = { restoreTerminal() }

    do {
        try options.machine.validate()
    } catch {
        exitWithConfigurationError(error)
    }

    // Opt-in latency trace: set before the machine is built, so no device runs without it.
    if let path = options.latencyTracePath {
        LatencyTrace.shared = try LatencyTrace(path: path)
    }

    // -- 1 to 7c. Set-up: the library builds the machine and every device.
    try build(diagnostics: SecantDiagnostics(
        traceFwCfg: options.traceFwCfg,
        traceMMIOStats: options.traceMMIOStats,
        screenshotPath: options.screenshotPath,
        stateDumpDirectory: options.stateDumpDirectory))
    // The clipboard bridge is the CLI's (it talks to the host pasteboard). It starts
    // once the set-up has returned and before any thread runs.
    // The CLI owns the bridge for the whole run and stops it after the machine has stopped.
    let clipboard = clipboardConsole.map { ClipboardBridge(console: $0) }
    let devices: Devices = self.devices

    // -- 8. Start. The machine runs on its own threads; this function keeps the
    // terminal, the signals, the control FIFO, stdin and the window.
    makeTerminalRaw()
    installSignalHandlers()
    takeScreenshotRequest = { pendingScreenshot.consume() }
    takeStateDumpRequest = { pendingStateDump.consume() }

    // `--window`: the display window opens on the main thread, where AppKit runs.
    // Its frames come through a gate that closes before guest RAM is unmapped at the
    // end of the run (the library's teardown calls `onVCPUsStopped`).
    let displayFrames: DisplayFrameGate? = options.window
        ? DisplayFrameGate(ramFB: devices.ramFB, gpu: virtioGPUBackend,
                           bootFramebuffer: devices.bootFramebuffer,
                           isPaused: { self.control.isResetRequested })
        : nil
    onVCPUsStopped = { displayFrames?.close() }

    try start()

    let stdinThreadID = try startThread {
        self.readStandardInput(pl011: devices.pl011, keyboard: devices.usbKeyboard)
    }
    // `--control-fifo` needs the USB devices, so it only starts with `--usb-input`.
    var controlThreadID: pthread_t?
    if let path = options.controlFIFOPath {
        if let keyboard = devices.usbKeyboard, let tablet = devices.usbTablet {
            let descriptor = try openControlFIFO(path: path)
            let ramFB = devices.ramFB
            let machine = self
            controlThreadID = try startThread {
                self.readControlFIFO(descriptor: descriptor, keyboard: keyboard,
                                tablet: tablet, ramFB: ramFB,
                                powerButton: {
                                    do {
                                        try machine.requestPowerButton()
                                        print("[ctl] power button")
                                    } catch {
                                        print("[ctl] power button failed: \(error)")
                                    }
                                },
                                resize: { width, height in
                                    guard let gpu = machine.virtioGPUBackend else {
                                        print("[ctl] resize ignored: no virtio-gpu device")
                                        return
                                    }
                                    gpu.requestDisplaySize(width: width, height: height)
                                    print("[ctl] resize \(width)x\(height)")
                                })
            }
            print("[ctl] control FIFO \(path)")
        } else {
            print("[ctl] --control-fifo needs --usb-input; ignored")
        }
    }

    if let displayFrames {
        // With --virtio-gpu, a settled window size is sent to the guest, which switches its
        // display to it (see DisplayView.onDisplaySizeRequest). ramfb has no such request.
        let sizeRequest: ((Int, Int) -> Void)? = options.noAutoResize ? nil : virtioGPUBackend.map { gpu in
            { width, height in gpu.requestDisplaySize(width: width, height: height) }
        }
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                DisplayWindowController.open(
                    captureSource: { displayFrames.capture(into: $0) },
                    keyboard: devices.usbKeyboard, tablet: devices.usbTablet,
                    skipsTimerTick: { displayFrames.isScanoutSource },
                    flushRelay: displayFrames.flushRelay,
                    cursorOverlay: displayFrames.cursorOverlay,
                    scanoutTexture: { displayFrames.scanoutTexture() },
                    onDisplaySizeRequest: sizeRequest,
                    onStop: { self.stop() })
            }
        }
        print("[ui] --window: display window open, input \(devices.usbKeyboard == nil ? "off" : "on")")
    }

    // -- 9. Wait. The machine's teardown ends the run; it joins its own threads and
    // releases the VM before this returns.
    let code = waitUntilStopped()
    clipboard?.stop()

    // The stdin and FIFO threads leave on their own once the machine has stopped.
    pthread_join(stdinThreadID, nil)
    if let controlThreadID {
        pthread_join(controlThreadID, nil)
    }
    restoreTerminal()
    // `exit` does not run deinit, so the latency trace is flushed here.
    LatencyTrace.shared?.flush()
    if signalReceived != 0 {
        exit(128 + signalReceived)
    }
    exit(code)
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
                             tablet: USBTablet, ramFB: RamFB?, powerButton: () -> Void,
                             resize: (Int, Int) -> Void) {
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
                           tablet: tablet, ramFB: ramFB, power: powerButton, resize: resize)
            if control.shouldExit || signalReceived != 0 { break readLoop }
        }
    }
}

/// Runs one line of the control FIFO. Blank lines and comments are skipped; a
/// malformed line prints `[ctl] ignored` and never stops the VMM.
private func runControlLine(_ line: String, pointer: inout (x: UInt16, y: UInt16),
                            keyboard: USBKeyboard, tablet: USBTablet, ramFB: RamFB?,
                            power: () -> Void, resize: (Int, Int) -> Void) {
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

    case .powerButton:
        power()

    case let .resize(width, height):
        resize(width, height)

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
            exitWithError(error)
        }
    }
} else {
    runCommandLine(parsedOptions)
}
