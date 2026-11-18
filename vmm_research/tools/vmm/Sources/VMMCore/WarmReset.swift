// V4e: the machine-wide half of a warm reset.
//
// `main.swift` owns the vCPU threads and the device models, but the two parts of
// a warm reset that are decisions rather than hypervisor calls fit here, where
// `swift test` can hold them still without Hypervisor.framework: the order in
// which the parts of the machine are put back, and the guard that stops a
// firmware which resets in a loop.

/// One part of the machine that a warm reset puts back. `WarmReset.steps` lists
/// every case in the order the VMM performs it.
public enum WarmResetStep: CaseIterable, Sendable {
    /// `hv_gic_reset()`: the distributor, the redistributors and the GIC
    /// device's own state, including interrupts that were pending.
    case gic
    /// The images a boot loader placed in RAM, written out again: the device
    /// tree at the start of RAM in firmware mode, and in `--kernel` mode the
    /// kernel and the initrd as well (the boot that ended has freed and reused
    /// the memory they occupied).
    case deviceTree
    case pl011
    case rtc
    case fwCfg
    case ramFB
    case pciHost
    case virtioBlock
    case nvme
    /// The xHCI controller, which also resets the USB devices attached to it.
    case xhci
    /// The CFI model, which abandons any command in flight.
    case varsFlash
    /// The read-only direct map of the vars bank, re-established afterwards.
    case varsMapping
    /// The MMIO counters, so the summary describes the boot in progress.
    case statistics
}

public enum WarmReset {
    /// The order a warm reset is performed in.
    ///
    /// The GIC comes first because a device reset (or the stdin thread writing
    /// to the UART) can assert or deassert a line: with a fresh GIC underneath,
    /// such a late change is idempotent, while a GIC reset after the devices
    /// would silently drop the state they just settled on.
    ///
    /// The boot images are rewritten while no vCPU runs, before any device can
    /// touch RAM. The devices follow, the flash is abandoned last because it can
    /// notify the direct map, and the map is re-established after that
    /// notification. The statistics come last so they describe the boot that
    /// starts, not the one that ended.
    public static let steps: [WarmResetStep] = [
        .gic,
        .deviceTree,
        .pl011,
        .rtc,
        .fwCfg,
        .ramFB,
        .pciHost,
        .virtioBlock,
        .nvme,
        .xhci,
        .varsFlash,
        .varsMapping,
        .statistics,
    ]
}

/// Stops a reset loop: a firmware that asks for SYSTEM_RESET again and again
/// without ever getting anywhere would otherwise restart the machine for ever.
///
/// A reset is allowed while fewer than `limit` resets were allowed inside the
/// window that ends at `now`; the reset that would be the `limit + 1`th is
/// refused and recorded, so the caller can print how many were seen.
public struct WarmResetLoopGuard: Sendable {
    /// How far back a reset counts, in nanoseconds.
    public let window: UInt64
    /// How many resets inside the window may still reboot the machine.
    public let limit: Int
    private var timestamps: [UInt64] = []

    public init(window: UInt64 = 10_000_000_000, limit: Int = 4) {
        precondition(limit >= 1, "a reset loop guard needs room for at least one reset")
        self.window = window
        self.limit = limit
    }

    /// Resets recorded inside the window, including one just refused.
    public var resetsInWindow: Int { timestamps.count }

    /// Records one reset request and answers whether the machine may reboot.
    ///
    /// The refused request is kept in the window, so a firmware that keeps
    /// asking does not slip through once the window has moved past the earlier
    /// attempts.
    public mutating func allowReset(at now: UInt64) -> Bool {
        timestamps.removeAll { $0 &+ window <= now }
        timestamps.append(now)
        return timestamps.count <= limit
    }
}
