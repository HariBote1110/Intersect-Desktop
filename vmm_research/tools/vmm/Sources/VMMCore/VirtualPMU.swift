// V4f: a minimal performance monitor for one vCPU.
//
// Windows' `cdboot` (`BOOTAA64.EFI`) reads `PMCR_EL0` before it checks whether a
// PMU exists, so the VMM has to advertise `ID_AA64DFR0_EL1.PMUVer = 1` and
// answer the PMU registers itself: with EL2 disabled, Hypervisor.framework
// traps every one of them to the VMM (see `hv_vm_config.h`).
//
// This model is deliberately smaller than the architecture:
//
// - `PMCR_EL0.N` is 0, so there are no general-purpose event counters at all.
//   Only the cycle counter `PMCCNTR_EL0` exists, and it runs off an injected
//   clock, which is what `CNTVCT_EL0` measures as well.
// - The only implemented event is the cycle counter (bit 31) in the enable,
//   interrupt and overflow banks; every other bit is ignored.
// - **No overflow interrupt is ever raised.** The banks remember what the guest
//   set, and `PMOVSSET_EL0`/`PMOVSCLR_EL0` keep the guest's own view of the
//   status, but a wrapping `PMCCNTR_EL0` changes nothing and no MADT
//   performance-monitor interrupt is asserted. A guest that waits for one would
//   wait for ever; a guest that only programs the counters (which is what
//   cdboot does) sees consistent values.
// - `PMCEID0_EL0`/`PMCEID1_EL0` read as zero ("no implemented events"), which
//   matches `N = 0` and the empty event list.
//
// Registers are addressed the way an EC 0x18 trap reports them: the
// op0/op1/CRn/CRm/op2 tuple from the ISS. `read` and `write` answer whether the
// register belongs to the PMU at all, so the caller keeps its own handling for
// everything else.

import Foundation

/// One performance monitor register, addressed as an AArch64 system register.
public struct VirtualPMURegister: Hashable, Sendable, CustomStringConvertible {
    public let op0: UInt64
    public let op1: UInt64
    public let crn: UInt64
    public let crm: UInt64
    public let op2: UInt64

    public init(op0: UInt64, op1: UInt64, crn: UInt64, crm: UInt64, op2: UInt64) {
        self.op0 = op0
        self.op1 = op1
        self.crn = crn
        self.crm = crm
        self.op2 = op2
    }

    public var description: String {
        "S\(op0)_\(op1)_C\(crn)_C\(crm)_\(op2)"
    }
}

/// A PMU with a cycle counter and nothing else, for one vCPU.
///
/// The model is thread safe so that it can be driven from the vCPU thread that
/// owns the register traps while a test reads it from somewhere else.
public final class VirtualPMU: @unchecked Sendable {
    public typealias Register = VirtualPMURegister

    // MARK: - Registers

    /// `PMCR_EL0` bits that are stored and read back: E (0), D (3), X (4),
    /// DP (5), LC (6). P (1) and C (2) are write-only, N (15:11) is zero, and
    /// IMP/IDCODE (31:24) are zero.
    private static let controlStoredMask: UInt64 = (1 << 0) | (1 << 3) | (1 << 4)
        | (1 << 5) | (1 << 6)
    private static let controlEnable: UInt64 = 1 << 0
    private static let controlCount: UInt64 = 1 << 2

    /// The only event implemented: the cycle counter, at bit 31 of the enable,
    /// interrupt and overflow banks.
    private static let cycleCounterBit: UInt64 = 1 << 31

    private static let userEnableMask: UInt64 = 0xF
    private static let selectorMask: UInt64 = 0x1F

    // MARK: - Encodings

    // The PMU lives at op0 = 3, op1 = 0. The cycle counter and the selector
    // registers sit in CRn 9, and the extended counters at CRn 14, CRm 8...15.
    private static let op0System: UInt64 = 3
    private static let crnControl: UInt64 = 9
    private static let crnExtended: UInt64 = 14
    private static let firstExtendedCrm: UInt64 = 8
    private static let lastExtendedCrm: UInt64 = 15

    /// Identifies the registers this model owns. Everything else is left to the
    /// caller: that includes `PMBIDR_EL1` (S3_0_C9_C7_4), which is not part of
    /// the minimal set the guest is expected to touch.
    static func isOwned(_ register: Register) -> Bool {
        guard register.op0 == op0System, register.op1 == 0 else { return false }
        if register.crn == crnControl {
            // PMCR_EL0 (12_0), PMCNTENSET/CLR, PMOVSCLR, PMSWINC, PMSELR,
            // PMCEID0/1; then PMCCNTR, PMXEVTYPER, PMXEVCNTR; then
            // PMUSERENR, PMINTENSET/CLR, PMOVSSET.
            switch register.crm {
            case 12: return register.op2 <= 7
            case 13: return register.op2 <= 2
            case 14: return register.op2 <= 3
            default: return false
            }
        }
        if register.crn == crnExtended {
            return register.crm >= firstExtendedCrm && register.crm <= lastExtendedCrm
        }
        return false
    }

    // MARK: - State

    private let lock = NSLock()
    private let clock: @Sendable () -> UInt64

    private var control: UInt64 = 0
    private var counterEnabled = false
    private var interruptEnabled = false
    private var overflowStatus = false
    private var cycleCounter: UInt64 = 0
    private var filter: UInt64 = 0
    private var userEnable: UInt64 = 0
    private var selector: UInt64 = 0
    /// The clock as of the last time the cycle counter was brought up to date.
    private var lastClock: UInt64 = 0

    /// Creates a PMU whose cycle counter follows `clock`.
    /// - Parameter clock: the counter's time source, in the same units the
    ///   value is reported in. Called on every access, so a test can hand it a
    ///   clock it moves by hand; the default is the host's monotonic clock.
    public init(clock: @escaping @Sendable () -> UInt64 = { mach_absolute_time() }) {
        self.clock = clock
        self.lastClock = clock()
    }

    /// Whether the cycle counter is running: `PMCR_EL0.E` set and the counter
    /// enabled in `PMCNTENSET_EL0`.
    private var isCounting: Bool {
        (control & VirtualPMU.controlEnable) != 0 && counterEnabled
    }

    /// Adds the time that passed since the last access to `cycleCounter`, but
    /// only while the counter is allowed to run. Time spent stopped is dropped
    /// rather than caught up on the next start.
    private func advanceLocked() {
        let now = clock()
        if isCounting {
            cycleCounter = cycleCounter &+ (now &- lastClock)
        }
        lastClock = now
    }

    // MARK: - Reset

    /// Puts every register back to its reset value: the control register and
    /// all the banks clear, the counters and the filter read zero, and the
    /// cycle counter stops where it is put, which is zero.
    public func reset() {
        lock.lock()
        control = 0
        counterEnabled = false
        interruptEnabled = false
        overflowStatus = false
        cycleCounter = 0
        filter = 0
        userEnable = 0
        selector = 0
        lastClock = clock()
        lock.unlock()
    }

    // MARK: - Guest access

    /// Reads a register. Returns nil when the register is not the PMU's, so the
    /// caller can keep whatever handling it had.
    public func read(_ register: Register) -> UInt64? {
        guard VirtualPMU.isOwned(register) else { return nil }

        lock.lock()
        defer { lock.unlock() }
        advanceLocked()

        switch (register.crn, register.crm, register.op2) {
        case (9, 12, 0):  return control & VirtualPMU.controlStoredMask
        case (9, 12, 1), (9, 12, 2): return counterBank
        case (9, 14, 1), (9, 14, 2): return interruptBank
        case (9, 12, 3), (9, 14, 3): return overflowBank
        case (9, 12, 4):  return 0                                  // PMSWINC_EL0
        case (9, 12, 5):  return selector & VirtualPMU.selectorMask
        case (9, 12, 6), (9, 12, 7): return 0                       // PMCEID0/1_EL0
        case (9, 13, 0):  return cycleCounter                       // PMCCNTR_EL0
        case (9, 13, 1), (9, 13, 2): return 0                       // PMXEVTYPER/CNTR
        case (9, 14, 0):  return userEnable & VirtualPMU.userEnableMask
        default:
            // CRn 14, CRm 8...15: the extended counters are all RAZ/WI, except
            // PMCCFILTR_EL0 in the slot PMEVTYPER31_EL0 would occupy.
            if register.crn == 14, register.crm == 15, register.op2 == 7 {
                return filter
            }
            return 0
        }
    }

    /// Writes a register. Returns false when the register is not the PMU's.
    public func write(_ register: Register, value: UInt64) -> Bool {
        guard VirtualPMU.isOwned(register) else { return false }

        lock.lock()
        defer { lock.unlock() }
        advanceLocked()

        let bit = value & VirtualPMU.cycleCounterBit != 0
        switch (register.crn, register.crm, register.op2) {
        case (9, 12, 0):
            control = value & VirtualPMU.controlStoredMask
            // C is write-only: it clears the cycle counter and is not stored.
            if value & VirtualPMU.controlCount != 0 {
                cycleCounter = 0
            }
        // PMCNTENSET_EL0 / PMCNTENCLR_EL0: the time up to this access has
        // already been added, and the new state applies from here.
        case (9, 12, 1): if bit { counterEnabled = true }
        case (9, 12, 2): if bit { counterEnabled = false }
        case (9, 14, 1): if bit { interruptEnabled = true }
        case (9, 14, 2): if bit { interruptEnabled = false }
        // PMOVSCLR_EL0 / PMOVSSET_EL0 only move the guest's own view of the
        // overflow status; nothing else ever changes it.
        case (9, 12, 3): if bit { overflowStatus = false }
        case (9, 14, 3): if bit { overflowStatus = true }
        case (9, 12, 5):
            selector = value & VirtualPMU.selectorMask
        case (9, 13, 0):
            cycleCounter = value
        case (9, 14, 0):
            userEnable = value & VirtualPMU.userEnableMask
        default:
            if register.crn == 14, register.crm == 15, register.op2 == 7 {
                filter = value
            }
            // Everything else (event counters, event types, PMSWINC, PMCEID) is
            // read-as-zero, write-ignored.
        }
        return true
    }

    // MARK: - Helpers

    private var counterBank: UInt64 {
        counterEnabled ? VirtualPMU.cycleCounterBit : 0
    }

    private var interruptBank: UInt64 {
        interruptEnabled ? VirtualPMU.cycleCounterBit : 0
    }

    private var overflowBank: UInt64 {
        overflowStatus ? VirtualPMU.cycleCounterBit : 0
    }
}
