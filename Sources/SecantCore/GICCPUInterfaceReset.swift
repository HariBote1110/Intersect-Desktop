// V4f: the per-vCPU half of a warm reset for the GIC.
//
// `hv_gic_reset()` puts the distributor, the redistributors and the device's own
// state back, but it leaves each vCPU's CPU-interface registers as they were. A
// Windows interrupt handler that was running when another vCPU asked for
// SYSTEM_RESET left ICC_AP1R0_EL1 holding its priority, and the firmware of the
// next boot then never saw its timer. Each vCPU therefore keeps the values it
// had at start-up and writes them back on its own thread at every reset.
//
// This file holds only the names and the order. `main.swift` maps each case to
// its `hv_gic_icc_reg_t`, so SecantCore stays free of Hypervisor.framework.

/// A GIC CPU-interface register that a warm reset puts back for each vCPU.
public enum GICCPUInterfaceRegister: CaseIterable, Hashable, Sendable {
    case pmr
    case bpr0
    case bpr1
    case ap0r0
    case ap1r0
    case ctlr
    case igrpen0
    case igrpen1
    case sre1

    /// The architectural name, for log lines.
    public var name: String {
        switch self {
        case .pmr: "ICC_PMR_EL1"
        case .bpr0: "ICC_BPR0_EL1"
        case .bpr1: "ICC_BPR1_EL1"
        case .ap0r0: "ICC_AP0R0_EL1"
        case .ap1r0: "ICC_AP1R0_EL1"
        case .ctlr: "ICC_CTLR_EL1"
        case .igrpen0: "ICC_IGRPEN0_EL1"
        case .igrpen1: "ICC_IGRPEN1_EL1"
        case .sre1: "ICC_SRE_EL1"
        }
    }

    /// The order a warm reset writes the registers back in. The active-priority
    /// registers come first, so that a restored PMR never has to sit above a
    /// priority that is still marked active. ICC_RPR_EL1 is read-only and is not
    /// listed; ICC_SRE_EL2 belongs to the hypervisor and is not listed either.
    public static let restoreOrder: [GICCPUInterfaceRegister] = [
        .ap0r0,
        .ap1r0,
        .pmr,
        .bpr0,
        .bpr1,
        .ctlr,
        .igrpen0,
        .igrpen1,
        .sre1,
    ]
}

/// The values of one vCPU's GIC CPU-interface registers, taken at start-up.
public struct GICCPUInterfaceSnapshot: Equatable, Sendable {
    private var values: [GICCPUInterfaceRegister: UInt64] = [:]

    public init() {}

    /// The stored value, or nil when the register was never read or was cleared.
    public subscript(register: GICCPUInterfaceRegister) -> UInt64? {
        get { values[register] }
        set { values[register] = newValue }
    }
}
