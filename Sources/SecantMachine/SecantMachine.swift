import Foundation
import SecantCore
import SecantNAT

/// One Secant machine: the state that used to live in file-scope globals of the CLI.
/// Each instance is independent, so two machines in one process do not share anything.
public final class SecantMachine: @unchecked Sendable {
    /// The options this machine was created with.
    public let configuration: SecantMachineConfiguration

    /// Creates a machine with its initial state. Nothing is started until the VMM runs it.
    public init(configuration: SecantMachineConfiguration) {
        self.configuration = configuration
    }

    /// V4d integration aid. When the environment variable `VMM_TRACE_XHCI` is set,
    /// every access to the xHCI controller's 16 KiB BAR is logged. The BAR address
    /// is not configured here: the guest assigns it, so the address is captured
    /// from the guest's write to the slot 3 BAR register (see `traceXHCIConfigWrite`).
    /// Both Linux's `xhci-hcd` and edk2's `XhciDxe` drive the controller through
    /// this window, so one window is enough to watch either guest.
    package var xhciTraceBase: UInt64?

    /// Set once from the environment so the hot MMIO path only reads a `Bool`.
    package var xhciTraceEnabled = false

    package var firmwareBootMode = false

    /// True when the machine presents fw_cfg, the ACPI/SMBIOS tables and the MSI
    /// frame, i.e. firmware mode without `--no-acpi`. Used by the diagnostics that
    /// classify a stray guest physical address.
    package var fwCfgBootMode = false

    /// Size of the GIC MSI region as HVF reports it, for the data-abort diagnostics.
    package var msiRegionSizeValue: UInt64 = 0

    /// V4e: whether a PSCI SYSTEM_RESET reboots the machine in place. `--no-reboot`
    /// turns that off and keeps the V3 behaviour, where the reset ends the VMM (CI
    /// relies on it to tell "the guest asked for a reset" from "the guest crashed").
    package var rebootOnReset = true

    /// `--trace-fw-cfg`: log every fw_cfg select, data access, DMA request and the
    /// completion word the device wrote back. Off by default; it is the only way to
    /// see what the firmware asked for when a boot stalls at a fw_cfg access.
    package var fwCfgTrace = false

    /// Guest physical address of the DMA access structure the last store described,
    /// so the trace can read back the completion word after the model has run.
    package var lastDMATraceAddress: UInt64 = 0

    package let screenshot = ScreenshotRequest()

    /// Where the machine's console output goes (S8). Set it before `build`; the vCPU
    /// and orchestrator threads read it. The default writes to the process's own
    /// console, which is what the CLI wants.
    public var logSink: SecantLogSink = .standard {
        didSet { screenshot.log = logSink }
    }

    /// The round the vCPU threads answer. Created before they start.
    package var stateRound: StateSnapshotRound?

    /// `--state-dump-dir`, or nil when no dump was asked for.
    package var stateDumpDirectory: String?

    /// The monotonic clock at start-up, so dumps can say how long the VMM has run.
    package var stateDumpOriginNanos: UInt64 = 0

    /// Dumps taken so far. Only the orchestrator thread touches it.
    package var stateDumpCount = 0

    package var varsFlashMapping: VarsFlashMapping?
    /// Shared with the vCPU threads, the stdin thread and the control FIFO.
    package let control = Control()
    /// Per-address MMIO access counts, filled only with `--trace-mmio-stats`.
    package let mmioStatistics = MMIOStatistics()
    /// Serialises the whole data-abort path: the device models are not reentrant
    /// and, with more than one vCPU, two threads can fault on the same device.
    package let dataAbortLock = RWLock()

    // MARK: Host hooks (S7)
    //
    // The host sets these before `start()`. The run calls them from its own threads,
    // so each must be cheap and thread-safe. The defaults do nothing.

    /// Reports whether the host has asked the run to stop (SIGINT, SIGTERM and the like).
    /// The CLI reads its signal flag through this, so the library does not depend on it.
    public var stopRequestedByHost: @Sendable () -> Bool = { false }

    /// Asked once per orchestrator poll. Returns true (and clears the request) when the
    /// host wants a screenshot written to the frame path.
    public var takeScreenshotRequest: @Sendable () -> Bool = { false }

    /// Asked once per orchestrator poll. Returns true (and clears the request) when the
    /// host wants a vCPU state dump.
    public var takeStateDumpRequest: @Sendable () -> Bool = { false }

    /// Called by the teardown as soon as the stop is under way, before the vCPU threads
    /// are joined. The CLI restores the host terminal here.
    public var onStopBegun: @Sendable () -> Void = {}

    /// Called by the teardown after the vCPU threads have stopped and before guest RAM
    /// is released. The CLI closes the display gate here, which reads guest RAM.
    public var onVCPUsStopped: @Sendable () -> Void = {}

    package func externalStopRequested() -> Bool {
        stopRequestedByHost()
    }

    // MARK: Lifecycle (S7)

    /// Guards `lifecycle`, `runFailureStorage` and `finalExitCode`.
    package let lifecycleMutex = Mutex()
    /// Broadcast when the teardown has finished, for `waitUntilStopped()`.
    package let lifecycleCondition = Condition()
    package var lifecycle: MachineLifecycle = .idle
    /// The first failure of the run, kept for the caller. Later failures are not kept.
    package var runFailureStorage: Error?
    /// The exit code `waitUntilStopped()` returns, set once the machine has stopped.
    package var finalExitCode: Int32 = 0
    /// True between a successful `hv_vm_create` and `hv_vm_destroy`.
    package var virtualMachineCreated = false
    /// Prevents macOS App Nap and timer coalescing while the VM is running. Guarded by `lifecycleMutex`.
    package var activityToken: NSObjectProtocol?

    // MARK: Set-up results (S6)
    //
    // Written by `build(diagnostics:)` (SecantMachineBuild.swift). The thread start,
    // the run loop and the teardown read them. The implicitly unwrapped ones are
    // nil only before `build` has run.

    /// Host address of guest RAM, and its size.
    package var ramPointer: UnsafeMutableRawPointer!
    package var ramSize: UInt64 = 0
    /// The 64 bit PCI window above 4 GiB; nil unless the 3D virtio-gpu is configured.
    package var pciHighWindow: Range<UInt64>?
    /// The VM's IPA granule, which the blob mappings align to: 4 KiB for a 3D VM that could
    /// set it, 16 KiB otherwise (see `chooseBlobMapGranule`).
    package var blobMapGranule: UInt64 = BlobMapGranule.sixteenKiB
    /// Guest address of the device tree, and the kernel entry point in `--kernel` mode.
    package var dtbAddress: UInt64 = 0
    package var kernelEntryAddress: UInt64 = 0
    /// What a warm reset puts back into RAM.
    package var bootImages: BootImages!
    /// Every device the exception handlers and the warm reset reach.
    package var devices: Devices!
    /// The read/execute mapping of the firmware image, and its page-rounded size.
    package var firmwareMapping: UnsafeMutableRawPointer?
    package var firmwareMappedSize: UInt64 = 0
    /// Host file descriptors that the teardown closes; -1 when not open.
    package var diskDescriptor: Int32 = -1
    package var nvmeDescriptor: Int32 = -1
    package var usbCDROMDescriptor: Int32 = -1
    package var usbAnswerMediaDescriptor: Int32 = -1
    /// The host side of the USB network (SecantNAT), stopped at the teardown.
    package var usbNetwork: SecantNetwork?
    /// The UEFI variable store, synced and closed at the teardown.
    package var variableStore: VariableStore?
    /// The back ends whose summaries the teardown prints, and the display gate reads.
    package var virtioGPUBackend: VirtioGPU?
    /// The virtio-console back end that carries the clipboard. The CLI creates the
    /// ClipboardBridge on it after `build` returns.
    package var clipboardConsole: VirtioConsole?
    package var virtioFSBackend: VirtioFS?

    // Set-up intermediates: read by a later phase of `build`, not by the run.

    package var firmwareData: Data?
    package var kernelData: Data?
    package var kernelEndAddress: UInt64 = 0
    package var initrdData: Data?
    package var initrdAddress: UInt64?
    package var initrdEnd: UInt64?
    /// GIC region sizes as HVF reports them, and the size one vCPU's redistributor takes.
    package var gicDistributorSize = 0
    package var gicRedistributorRegionSize = 0
    package var gicPerVCpuRedistributorSize: UInt64 = 0
    package var rtc: PL031?
    package var flash: CFIFlash?
    package var pl011: PL011!
    package var pciBridge: PCIHostBridge!
    package var memory: GuestMemory!
    package var bootFramebuffer: BootFramebuffer?
    package var fwCfg: FwCfg?
    /// The power button's event device; nil unless ACPI is presented.
    package var genericEventDevice: GenericEventDevice?
    /// `--tpm-state`: the engine and its state file, and the CRB device that fronts it.
    package var tpmHost: TPMHost?
    package var tpmDevice: TPMCRBDevice?
    package var ramFB: RamFB?
    package var nvmeController: NVMeController?
    package var blockBackend: VirtioBlockBackend?
    package var virtioPCIDevice: VirtioPCIDevice?
    package var usbController: XHCIController?
    package var usbKeyboard: USBKeyboard?
    package var usbTablet: USBTablet?
    package var virtioGPUPCIDevice: VirtioPCIDevice?
    package var virtioConsolePCIDevice: VirtioPCIDevice?
    package var virtioFSPCIDevice: VirtioPCIDevice?
    package var hdaController: IntelHDAController?

    // MARK: USB Passthrough

    private let usbPassthroughLock = NSLock()
    /// Passthrough USB devices currently attached to xHCI root ports 6...8, keyed by root port.
    private var passthroughUSBByPort: [Int: USBPassthroughDevice] = [:]

    /// Root ports reserved for dynamic host USB passthrough (ports 1...5 are built-in devices).
    public static let usbPassthroughPorts: ClosedRange<Int> = 6...XHCIController.portCount

    /// Returns currently attached host USB passthrough devices, sorted by port.
    public var attachedUSBDevices: [(port: Int, info: USBPassthroughDeviceInfo)] {
        usbPassthroughLock.withLock {
            passthroughUSBByPort
                .map { (port: $0.key, info: $0.value.info) }
                .sorted { $0.port < $1.port }
        }
    }

    /// Opens a host USB device by locationID and attaches it to a free xHCI root port.
    @discardableResult
    public func attachUSBDevice(locationID: UInt32) throws -> Int {
        let transport = try IOKitUSBTransport(locationID: locationID)
        let device = USBPassthroughDevice(transport: transport)
        guard let port = attachUSBDevice(device) else {
            device.close()
            throw SecantMachineError.failed("no free xHCI root port available for USB passthrough")
        }
        return port
    }

    /// Attaches an already-constructed `USBPassthroughDevice` to a free xHCI root port (6...8).
    /// Returns the assigned port number, or nil if no xHCI controller or free port exists.
    @discardableResult
    public func attachUSBDevice(_ device: USBPassthroughDevice) -> Int? {
        guard let xhci = devices?.usbController ?? usbController else { return nil }
        let port: Int? = usbPassthroughLock.withLock {
            // Avoid double-attaching the same locationID.
            if let existing = passthroughUSBByPort.first(where: { $0.value.info.locationID == device.info.locationID }) {
                return existing.key
            }
            guard let freePort = Self.usbPassthroughPorts.first(where: { passthroughUSBByPort[$0] == nil }) else {
                return nil
            }
            passthroughUSBByPort[freePort] = device
            return freePort
        }
        guard let assignedPort = port else { return nil }
        xhci.attach(device, port: assignedPort)
        log("[usb] attached \(device.info.displayName) (0x\(String(device.info.locationID, radix: 16))) to port \(assignedPort)")
        return assignedPort
    }

    /// Detaches the passthrough USB device on `port` and returns it to macOS.
    public func detachUSBDevice(port: Int) {
        let removed = usbPassthroughLock.withLock { passthroughUSBByPort.removeValue(forKey: port) }
        guard let device = removed else { return }
        (devices?.usbController ?? usbController)?.detach(port: port)
        device.close()
        log("[usb] detached \(device.info.displayName) from port \(port)")
    }

    /// Detaches the passthrough USB device matching `locationID`, if attached.
    public func detachUSBDevice(locationID: UInt32) {
        let port = usbPassthroughLock.withLock {
            passthroughUSBByPort.first(where: { $0.value.info.locationID == locationID })?.key
        }
        if let port {
            detachUSBDevice(port: port)
        }
    }

    /// Detaches and closes every passthrough USB device (called during teardown).
    public func detachAllUSBDevices() {
        let all = usbPassthroughLock.withLock { () -> [(Int, USBPassthroughDevice)] in
            let pairs = Array(passthroughUSBByPort)
            passthroughUSBByPort.removeAll()
            return pairs
        }
        let xhci = devices?.usbController ?? usbController
        for (port, device) in all {
            xhci?.detach(port: port)
            device.close()
        }
    }
}
