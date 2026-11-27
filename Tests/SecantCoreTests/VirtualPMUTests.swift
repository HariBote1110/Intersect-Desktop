import Foundation
import Testing

@testable import SecantCore

/// A clock the test moves by hand. The model resyncs the cycle counter from it
/// on every access, so a test can say exactly how long the counter ran.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64

    init(_ ticks: UInt64 = 0) {
        self.ticks = ticks
    }

    func advance(by delta: UInt64) {
        lock.lock()
        ticks &+= delta
        lock.unlock()
    }

    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return ticks
    }
}

private struct PMUHarness {
    let clock: TestClock
    let pmu: VirtualPMU

    init() {
        let clock = TestClock()
        self.clock = clock
        self.pmu = VirtualPMU(clock: { clock.read() })
    }

    /// Reads a register the model must own; a nil would be a specification
    /// failure of its own, so it fails the test rather than reading as zero.
    func read(_ register: VirtualPMU.Register) throws -> UInt64 {
        try #require(pmu.read(register))
    }

    func write(_ register: VirtualPMU.Register, _ value: UInt64) {
        #expect(pmu.write(register, value: value), "\(register) is not a PMU register")
    }

    /// Turns the cycle counter on the way cdboot does: enable, then enable the
    /// counter itself.
    func startCycleCounter() {
        write(.pmcr, pmcrEnable)
        write(.pmcntenset, bit31)
    }
}

// MARK: - Register encodings

// The AArch64 encodings, as they arrive in the ISS of an EC 0x18 trap:
// op0 = 3, op1 = 0, and the CRn/CRm/op2 triple per the Architecture Reference
// Manual. PMEVCNTR<n>_EL0 sits at CRn 14, CRm 8 + n/8, op2 n%8; PMEVTYPER<n>
// at CRn 14, CRm 12 + n/8, op2 n%8.
private extension VirtualPMU.Register {
    static func pmu(_ crn: UInt64, _ crm: UInt64, _ op2: UInt64) -> VirtualPMU.Register {
        VirtualPMU.Register(op0: 3, op1: 0, crn: crn, crm: crm, op2: op2)
    }

    static let pmcr = pmu(9, 12, 0)
    static let pmcntenset = pmu(9, 12, 1)
    static let pmcntenclr = pmu(9, 12, 2)
    static let pmovsclr = pmu(9, 12, 3)
    static let pmswinc = pmu(9, 12, 4)
    static let pmselr = pmu(9, 12, 5)
    static let pmceid0 = pmu(9, 12, 6)
    static let pmceid1 = pmu(9, 12, 7)
    static let pmccntr = pmu(9, 13, 0)
    static let pmxevtyper = pmu(9, 13, 1)
    static let pmxevcntr = pmu(9, 13, 2)
    static let pmuserenr = pmu(9, 14, 0)
    static let pmintenset = pmu(9, 14, 1)
    static let pmintenclr = pmu(9, 14, 2)
    static let pmovsset = pmu(9, 14, 3)
    static let pmevcntr0 = pmu(14, 8, 0)
    static let pmevcntr31 = pmu(14, 11, 7)
    static let pmevtyper0 = pmu(14, 12, 0)
    // PMEVTYPER31_EL0 shares its encoding with PMCCFILTR_EL0 (C14_C15_7); with
    // PMCR_EL0.N = 0 the architecture defines that slot as the filter register,
    // so there is no separate RAZ/WI PMEVTYPER31 to test.
    static let pmccfiltr = pmu(14, 15, 7)
}

private let bit31: UInt64 = 1 << 31
// PMCR_EL0 bits.
private let pmcrEnable: UInt64 = 1 << 0
// The read-only-as-zero bits the model is asked to hide.
private let pmcrCountBit: UInt64 = 1 << 2

// MARK: - PMCR_EL0

@Suite("Virtual PMU: PMCR_EL0")
struct VirtualPMUControlRegisterTests {
    @Test("E, D, X, DP and LC are kept; P, C, N, IMP and IDCODE read as zero")
    func storedBits() throws {
        let harness = PMUHarness()
        harness.write(.pmcr, 0xFFFF_FFFF)

        // E (0), D (3), X (4), DP (5), LC (6).
        #expect(try harness.read(.pmcr) == 0x79)
        // N (bits 15:11) is zero: no general-purpose event counters.
        #expect(try harness.read(.pmcr) & (0x1F << 11) == 0)
    }

    @Test("A zero write clears the stored bits again")
    func clearedByZero() throws {
        let harness = PMUHarness()
        harness.write(.pmcr, 0x79)
        #expect(try harness.read(.pmcr) == 0x79)
        harness.write(.pmcr, 0)
        #expect(try harness.read(.pmcr) == 0)
    }

    @Test("Writing C resets the cycle counter, and C reads back as zero")
    func countBitResetsCycleCounter() throws {
        let harness = PMUHarness()
        harness.startCycleCounter()
        harness.clock.advance(by: 1_000)
        #expect(try harness.read(.pmccntr) == 1_000)

        harness.write(.pmcr, pmcrEnable | pmcrCountBit)
        #expect(try harness.read(.pmccntr) == 0)
        #expect(try harness.read(.pmcr) & pmcrCountBit == 0)

        // The counter keeps running from zero.
        harness.clock.advance(by: 500)
        #expect(try harness.read(.pmccntr) == 500)
        #expect(try harness.read(.pmcr) & pmcrEnable != 0)
    }

    @Test("P is write-only: it can be written but never reads back")
    func performanceBitIsWriteOnly() throws {
        let harness = PMUHarness()
        harness.write(.pmcr, 1 << 1)
        #expect(try harness.read(.pmcr) == 0)
    }
}

// MARK: - The cycle counter

@Suite("Virtual PMU: PMCCNTR_EL0")
struct VirtualPMUCycleCounterTests {
    @Test("Nothing runs while the PMU is disabled")
    func disabledByDefault() throws {
        let harness = PMUHarness()
        harness.clock.advance(by: 10_000)
        #expect(try harness.read(.pmccntr) == 0)
    }

    @Test("The counter needs both PMCR.E and PMCNTEN bit 31")
    func needsBothEnables() throws {
        let harness = PMUHarness()

        // Counter enabled, PMU not.
        harness.write(.pmcntenset, bit31)
        harness.clock.advance(by: 1_000)
        #expect(try harness.read(.pmccntr) == 0)

        // PMU enabled, counter not.
        harness.write(.pmcntenclr, bit31)
        harness.write(.pmcr, pmcrEnable)
        harness.clock.advance(by: 1_000)
        #expect(try harness.read(.pmccntr) == 0)

        // Both.
        harness.write(.pmcntenset, bit31)
        harness.clock.advance(by: 1_000)
        #expect(try harness.read(.pmccntr) == 1_000)
    }

    @Test("Time spent stopped is not counted, and the counter resumes where it left off")
    func stoppedTimeIsNotCounted() throws {
        let harness = PMUHarness()
        harness.startCycleCounter()
        harness.clock.advance(by: 100)
        #expect(try harness.read(.pmccntr) == 100)

        harness.write(.pmcntenclr, bit31)
        harness.clock.advance(by: 9_000)
        #expect(try harness.read(.pmccntr) == 100)

        harness.write(.pmcntenset, bit31)
        harness.clock.advance(by: 50)
        #expect(try harness.read(.pmccntr) == 150)

        // The same through PMCR.E.
        harness.write(.pmcr, 0)
        harness.clock.advance(by: 5_000)
        #expect(try harness.read(.pmccntr) == 150)
        harness.write(.pmcr, pmcrEnable)
        harness.clock.advance(by: 25)
        #expect(try harness.read(.pmccntr) == 175)
    }

    @Test("A write sets the value, and it runs on from there")
    func writeSetsValue() throws {
        let harness = PMUHarness()
        harness.write(.pmccntr, 0x1234_5678_9ABC_DEF0)
        #expect(try harness.read(.pmccntr) == 0x1234_5678_9ABC_DEF0)

        harness.startCycleCounter()
        harness.clock.advance(by: 16)
        #expect(try harness.read(.pmccntr) == 0x1234_5678_9ABC_DF00)
    }

    @Test("The counter is 64 bits wide and wraps instead of sticking")
    func wrapsAt64Bits() throws {
        let harness = PMUHarness()
        harness.write(.pmccntr, UInt64.max)
        harness.startCycleCounter()
        harness.clock.advance(by: 2)
        #expect(try harness.read(.pmccntr) == 1)
    }
}

// MARK: - Enable, interrupt and overflow banks

@Suite("Virtual PMU: enable and status banks")
struct VirtualPMUBankTests {
    @Test("SET sets bit 31, CLR clears it, and both read back the current value",
          arguments: [
              (VirtualPMU.Register.pmcntenset, VirtualPMU.Register.pmcntenclr),
              (VirtualPMU.Register.pmintenset, VirtualPMU.Register.pmintenclr),
              (VirtualPMU.Register.pmovsset, VirtualPMU.Register.pmovsclr),
          ])
    func setAndClear(set: VirtualPMU.Register, clear: VirtualPMU.Register) throws {
        let harness = PMUHarness()
        #expect(try harness.read(set) == 0)
        #expect(try harness.read(clear) == 0)

        harness.write(set, bit31)
        #expect(try harness.read(set) == bit31)
        #expect(try harness.read(clear) == bit31)

        harness.write(clear, bit31)
        #expect(try harness.read(set) == 0)
        #expect(try harness.read(clear) == 0)
    }

    @Test("Only bit 31 is effective; the other bits are ignored")
    func onlyBit31IsEffective() throws {
        let harness = PMUHarness()
        harness.write(.pmcntenset, 0x7FFF_FFFF)
        #expect(try harness.read(.pmcntenset) == 0)
        harness.write(.pmintenset, ~bit31)
        #expect(try harness.read(.pmintenset) == 0)
        harness.write(.pmovsset, ~bit31)
        #expect(try harness.read(.pmovsset) == 0)

        harness.write(.pmcntenclr, ~bit31)
        harness.write(.pmintenclr, ~bit31)
        harness.write(.pmovsclr, ~bit31)
        #expect(try harness.read(.pmcntenset) == 0)
        #expect(try harness.read(.pmintenclr) == 0)
        #expect(try harness.read(.pmovsclr) == 0)
    }

    @Test("The overflow status stays clear: no interrupt is ever raised")
    func noOverflowInterrupt() throws {
        let harness = PMUHarness()
        harness.write(.pmovsset, bit31)
        harness.startCycleCounter()
        harness.write(.pmccntr, UInt64.max)
        harness.clock.advance(by: 4)
        // The counter wrapped, but nothing reports it.
        #expect(try harness.read(.pmccntr) == 3)
        #expect(try harness.read(.pmovsset) == bit31)
    }
}

// MARK: - Registers that keep their value

@Suite("Virtual PMU: registers that hold a value")
struct VirtualPMUStoredRegisterTests {
    @Test("PMCCFILTR_EL0 keeps all 64 bits")
    func filterRegister() throws {
        let harness = PMUHarness()
        harness.write(.pmccfiltr, 0xDEAD_BEEF_0123_4567)
        #expect(try harness.read(.pmccfiltr) == 0xDEAD_BEEF_0123_4567)
    }

    @Test("PMUSERENR_EL0 keeps bits 3:0 only")
    func userEnableKeepsLowNibble() throws {
        let harness = PMUHarness()
        harness.write(.pmuserenr, 0xFFFF_FFFF)
        #expect(try harness.read(.pmuserenr) == 0xF)
    }

    @Test("PMSELR_EL0 keeps bits 4:0 only")
    func selectorKeepsLowFiveBits() throws {
        let harness = PMUHarness()
        harness.write(.pmselr, 0xFFFF_FFFF)
        #expect(try harness.read(.pmselr) == 0x1F)
    }
}

// MARK: - Registers that read as zero and ignore writes

@Suite("Virtual PMU: RAZ/WI registers")
struct VirtualPMUReadAsZeroTests {
    @Test("The event counters, event types and event IDs read as zero and ignore writes",
          arguments: [
              VirtualPMU.Register.pmxevtyper,
              VirtualPMU.Register.pmxevcntr,
              VirtualPMU.Register.pmevcntr0,
              VirtualPMU.Register.pmevcntr31,
              VirtualPMU.Register.pmevtyper0,
              VirtualPMU.Register.pmceid0,
              VirtualPMU.Register.pmceid1,
          ])
    func readsAsZero(register: VirtualPMU.Register) throws {
        let harness = PMUHarness()
        harness.write(register, 0xFFFF_FFFF_FFFF_FFFF)
        #expect(try harness.read(register) == 0)
    }

    @Test("PMSWINC_EL0 accepts a write and changes nothing; a read is zero")
    func softwareIncrement() throws {
        let harness = PMUHarness()
        harness.startCycleCounter()
        harness.clock.advance(by: 10)
        harness.write(.pmswinc, 0xFFFF_FFFF)
        #expect(try harness.read(.pmswinc) == 0)
        #expect(try harness.read(.pmccntr) == 10)
    }
}

// MARK: - Registers that are not the PMU's

@Suite("Virtual PMU: registers it does not own")
struct VirtualPMUOwnershipTests {
    @Test("A register outside the PMU is reported as not the model's",
          arguments: [
              VirtualPMU.Register(op0: 3, op1: 0, crn: 1, crm: 0, op2: 0),   // SCTLR_EL1
              VirtualPMU.Register(op0: 3, op1: 0, crn: 14, crm: 3, op2: 2),  // CNTV_CTL_EL0
              VirtualPMU.Register(op0: 3, op1: 0, crn: 13, crm: 0, op2: 3),  // TPIDR_EL0
              VirtualPMU.Register(op0: 3, op1: 0, crn: 9, crm: 7, op2: 4),   // PMBIDR_EL1
              VirtualPMU.Register(op0: 3, op1: 1, crn: 9, crm: 12, op2: 0),  // wrong op1
              VirtualPMU.Register(op0: 2, op1: 0, crn: 9, crm: 12, op2: 0),  // wrong op0
              VirtualPMU.Register(op0: 3, op1: 0, crn: 14, crm: 0, op2: 0),  // not a PMU slot
          ])
    func foreign(register: VirtualPMU.Register) throws {
        let harness = PMUHarness()
        #expect(harness.pmu.read(register) == nil)
        #expect(harness.pmu.write(register, value: 0xFFFF_FFFF) == false)
    }
}

// MARK: - Reset

@Suite("Virtual PMU: reset")
struct VirtualPMUResetTests {
    @Test("reset clears every register and stops the counter")
    func resetClearsEverything() throws {
        let harness = PMUHarness()
        harness.startCycleCounter()
        harness.write(.pmintenset, bit31)
        harness.write(.pmovsset, bit31)
        harness.write(.pmccfiltr, 0xFFFF_FFFF_FFFF_FFFF)
        harness.write(.pmuserenr, 0xF)
        harness.write(.pmselr, 0x1F)
        harness.clock.advance(by: 1_000)
        #expect(try harness.read(.pmccntr) == 1_000)

        harness.pmu.reset()

        #expect(try harness.read(.pmcr) == 0)
        #expect(try harness.read(.pmccntr) == 0)
        #expect(try harness.read(.pmcntenset) == 0)
        #expect(try harness.read(.pmintenset) == 0)
        #expect(try harness.read(.pmovsset) == 0)
        #expect(try harness.read(.pmccfiltr) == 0)
        #expect(try harness.read(.pmuserenr) == 0)
        #expect(try harness.read(.pmselr) == 0)

        // And it stays stopped until enabled again.
        harness.clock.advance(by: 5_000)
        #expect(try harness.read(.pmccntr) == 0)
    }

    @Test("A fresh model reads zero everywhere")
    func startsAtZero() throws {
        let harness = PMUHarness()
        for register in [VirtualPMU.Register.pmcr, .pmccntr, .pmcntenset, .pmcntenclr,
                         .pmintenset, .pmintenclr, .pmovsset, .pmovsclr,
                         .pmccfiltr, .pmuserenr, .pmselr, .pmceid0, .pmceid1] {
            #expect(try harness.read(register) == 0)
        }
    }
}
