import SecantCore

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
    package let dataAbortLock = Mutex()

    /// Reports whether the host has asked the run to stop (SIGINT, SIGTERM and the like).
    /// The CLI sets `stopRequestedByHost` before the machine starts; it is read through
    /// `externalStopRequested()` so that the library does not depend on the signal state.
    package var stopRequestedByHost: @Sendable () -> Bool = { false }

    package func externalStopRequested() -> Bool {
        stopRequestedByHost()
    }

    /// Restores the host terminal before a thread error ends the process. The terminal
    /// state belongs to the CLI, so it is read through this hook; the default does nothing.
    package var restoreHostTerminal: @Sendable () -> Void = {}
}
