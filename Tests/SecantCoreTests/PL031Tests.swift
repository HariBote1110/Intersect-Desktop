import Foundation
import Testing

@testable import SecantCore

/// A clock the test moves by hand, so the model never depends on the wall clock.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _seconds: UInt32

    init(_ seconds: UInt32) {
        self._seconds = seconds
    }

    var seconds: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return _seconds
    }

    func advance(by delta: UInt32) {
        lock.lock()
        _seconds &+= delta
        lock.unlock()
    }

    func now() -> UInt32 {
        seconds
    }
}

private struct Harness {
    let clock: TestClock
    let rtc: PL031

    init(startingAt seconds: UInt32) {
        let clock = TestClock(seconds)
        self.clock = clock
        self.rtc = PL031(now: { clock.now() })
    }
}

@Suite("PL031")
struct PL031Tests {
    // Register offsets from the PL031 Technical Reference Manual.
    private enum Reg {
        static let dr: UInt64 = 0x000
        static let mr: UInt64 = 0x004
        static let lr: UInt64 = 0x008
        static let cr: UInt64 = 0x00C
        static let imsc: UInt64 = 0x010
        static let ris: UInt64 = 0x014
        static let mis: UInt64 = 0x018
        static let icr: UInt64 = 0x01C

        static let periphID0: UInt64 = 0xFE0
        static let periphID1: UInt64 = 0xFE4
        static let periphID2: UInt64 = 0xFE8
        static let periphID3: UInt64 = 0xFEC

        static let cellID0: UInt64 = 0xFF0
        static let cellID1: UInt64 = 0xFF4
        static let cellID2: UInt64 = 0xFF8
        static let cellID3: UInt64 = 0xFFC
    }

    // MARK: - Data register

    @Test("DR reports the current time while the load register has never been written")
    func dataRegisterReportsCurrentTime() {
        let harness = Harness(startingAt: 1_700_000_000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1_700_000_000)
    }

    @Test("DR follows the clock as it advances")
    func dataRegisterFollowsClock() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)

        harness.clock.advance(by: 1)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1001)

        harness.clock.advance(by: 60)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1061)
    }

    @Test("Writing LR sets the reported time to the written value")
    func loadRegisterSetsTime() {
        let harness = Harness(startingAt: 1_700_000_000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 1_600_000_000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1_600_000_000)
    }

    @Test("After writing LR the DR still increases with the clock")
    func loadRegisterThenClockAdvances() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 500)

        // The offset is fixed at write time, so the elapsed seconds are added to
        // the loaded value rather than to the original time.
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 500)
        harness.clock.advance(by: 7)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 507)
        harness.clock.advance(by: 1)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 508)
    }

    @Test("A load value ahead of the clock still advances from that value")
    func loadRegisterInTheFuture() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 5000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 5000)

        harness.clock.advance(by: 3)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 5003)
    }

    @Test("Loading zero makes DR report the elapsed time since the load")
    func loadRegisterZero() {
        let harness = Harness(startingAt: 1_700_000_000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 0)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 0)

        harness.clock.advance(by: 12)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 12)
    }

    @Test("Writing LR again rebases the reported time on the new value")
    func loadRegisterTwice() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 500)
        harness.clock.advance(by: 10)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 510)

        harness.rtc.write(offset: Reg.lr, size: 4, value: 2000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 2000)
        harness.clock.advance(by: 2)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 2002)
    }

    @Test("Writing DR does not change the reported time")
    func dataRegisterIsReadOnly() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.dr, size: 4, value: 0)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)
    }

    // MARK: - Match and control registers

    @Test("MR reads zero after reset and stores the last written value")
    func matchRegisterStoresValue() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 0)

        harness.rtc.write(offset: Reg.mr, size: 4, value: 0xDEAD_BEEF)
        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 0xDEAD_BEEF)

        harness.rtc.write(offset: Reg.mr, size: 4, value: 0)
        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 0)
    }

    @Test("Writing MR does not disturb the time")
    func matchRegisterDoesNotAffectTime() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.mr, size: 4, value: 900)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)
    }

    @Test("CR reads one after reset and keeps only bit 0")
    func controlRegister() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.cr, size: 4) == 1)

        harness.rtc.write(offset: Reg.cr, size: 4, value: 0)
        #expect(harness.rtc.read(offset: Reg.cr, size: 4) == 0)

        harness.rtc.write(offset: Reg.cr, size: 4, value: 0xFFFF_FFFF)
        #expect(harness.rtc.read(offset: Reg.cr, size: 4) == 1)
    }

    @Test("IMSC reads zero after reset and stores bit 0")
    func interruptMaskRegister() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.imsc, size: 4) == 0)

        harness.rtc.write(offset: Reg.imsc, size: 4, value: 1)
        #expect(harness.rtc.read(offset: Reg.imsc, size: 4) == 1)

        harness.rtc.write(offset: Reg.imsc, size: 4, value: 0xFFFF_FFFE)
        #expect(harness.rtc.read(offset: Reg.imsc, size: 4) == 0)
    }

    // MARK: - Interrupt status

    @Test("RIS and MIS read zero even with the interrupt unmasked")
    func interruptStatusStaysZero() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.imsc, size: 4, value: 1)
        harness.rtc.write(offset: Reg.mr, size: 4, value: 1000)

        #expect(harness.rtc.read(offset: Reg.ris, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.mis, size: 4) == 0)

        harness.clock.advance(by: 5)
        #expect(harness.rtc.read(offset: Reg.ris, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.mis, size: 4) == 0)
    }

    @Test("ICR accepts writes and leaves the other registers alone")
    func interruptClearRegister() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.mr, size: 4, value: 42)
        harness.rtc.write(offset: Reg.imsc, size: 4, value: 1)
        harness.rtc.write(offset: Reg.icr, size: 4, value: 0xFFFF_FFFF)

        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 42)
        #expect(harness.rtc.read(offset: Reg.imsc, size: 4) == 1)
        #expect(harness.rtc.read(offset: Reg.ris, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.mis, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)
    }

    // MARK: - Identification registers

    @Test("Peripheral and PrimeCell ID registers report the PL031 values")
    func identificationRegisters() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.periphID0, size: 4) == 0x31)
        #expect(harness.rtc.read(offset: Reg.periphID1, size: 4) == 0x10)
        #expect(harness.rtc.read(offset: Reg.periphID2, size: 4) == 0x14)
        #expect(harness.rtc.read(offset: Reg.periphID3, size: 4) == 0x00)

        #expect(harness.rtc.read(offset: Reg.cellID0, size: 4) == 0x0D)
        #expect(harness.rtc.read(offset: Reg.cellID1, size: 4) == 0xF0)
        #expect(harness.rtc.read(offset: Reg.cellID2, size: 4) == 0x05)
        #expect(harness.rtc.read(offset: Reg.cellID3, size: 4) == 0xB1)
    }

    @Test("Identification registers ignore writes")
    func identificationRegistersAreReadOnly() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.periphID0, size: 4, value: 0xFF)
        harness.rtc.write(offset: Reg.cellID3, size: 4, value: 0xFF)

        #expect(harness.rtc.read(offset: Reg.periphID0, size: 4) == 0x31)
        #expect(harness.rtc.read(offset: Reg.cellID3, size: 4) == 0xB1)
    }

    // MARK: - Access widths

    @Test("A byte read of DR returns the low byte of the time")
    func byteReadOfDataRegister() {
        // 1_700_000_123 = 0x6553_F17B.
        let harness = Harness(startingAt: 1_700_000_123)
        #expect(harness.rtc.read(offset: Reg.dr, size: 1) == 0x7B)
        #expect(harness.rtc.read(offset: Reg.dr, size: 2) == 0xF17B)
        #expect(harness.rtc.read(offset: Reg.dr, size: 1) == 0x7B)
    }

    @Test("A byte read of the ID registers returns that byte only")
    func byteReadOfIdentificationRegister() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: Reg.periphID0, size: 1) == 0x31)
        #expect(harness.rtc.read(offset: Reg.cellID0, size: 1) == 0x0D)
    }

    @Test("An eight byte read of DR reports the time")
    func doubleWordReadOfDataRegister() {
        let harness = Harness(startingAt: 1_700_000_000)
        #expect(harness.rtc.read(offset: Reg.dr, size: 8) == 1_700_000_000)
    }

    @Test("A byte write to MR stores the value passed by the bus")
    func byteWriteToMatchRegister() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.mr, size: 1, value: 0xAB)
        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 0xAB)
    }

    // MARK: - Offsets outside the model

    @Test("Unimplemented offsets read zero and ignore writes")
    func unimplementedOffsets() {
        let harness = Harness(startingAt: 1000)
        #expect(harness.rtc.read(offset: 0x020, size: 4) == 0)
        #expect(harness.rtc.read(offset: 0x800, size: 4) == 0)
        #expect(harness.rtc.read(offset: 0x1000, size: 4) == 0)

        harness.rtc.write(offset: 0x020, size: 4, value: 0xFFFF_FFFF)
        harness.rtc.write(offset: 0x1000, size: 4, value: 0xFFFF_FFFF)
        #expect(harness.rtc.read(offset: 0x020, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)
    }

    // MARK: - Warm reset (V4e)

    @Test("Reset returns the match, control and mask registers to their initial values")
    func resetRestoresRegisters() {
        let harness = Harness(startingAt: 1_700_000_000)
        harness.rtc.write(offset: Reg.mr, size: 4, value: 0xDEAD_BEEF)
        harness.rtc.write(offset: Reg.cr, size: 4, value: 0)
        harness.rtc.write(offset: Reg.imsc, size: 4, value: 1)

        harness.rtc.reset()

        #expect(harness.rtc.read(offset: Reg.mr, size: 4) == 0)
        // CR reads one out of reset, as it does at power on.
        #expect(harness.rtc.read(offset: Reg.cr, size: 4) == 1)
        #expect(harness.rtc.read(offset: Reg.imsc, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.ris, size: 4) == 0)
        #expect(harness.rtc.read(offset: Reg.mis, size: 4) == 0)
    }

    @Test("Reset discards a loaded time so DR reports the clock again")
    func resetDiscardsLoadedTime() {
        let harness = Harness(startingAt: 1000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 500)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 500)

        harness.rtc.reset()

        // The time source keeps running: DR reports the wall clock, not zero.
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1000)
        #expect(harness.rtc.read(offset: Reg.lr, size: 4) == 0)

        harness.clock.advance(by: 5)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 1005)
    }

    @Test("After reset the clock can be loaded again")
    func resetKeepsLoadWorking() {
        let harness = Harness(startingAt: 1_000_000)
        harness.rtc.write(offset: Reg.lr, size: 4, value: 1)
        harness.rtc.reset()

        harness.rtc.write(offset: Reg.lr, size: 4, value: 42)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 42)
        harness.clock.advance(by: 2)
        #expect(harness.rtc.read(offset: Reg.dr, size: 4) == 44)
    }
}
