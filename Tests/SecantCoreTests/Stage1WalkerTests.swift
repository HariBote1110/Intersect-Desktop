import Testing

@testable import SecantCore

/// Synthetic stage-1 tables: descriptors keyed by the IPA of their table entry.
@Suite("Stage-1 page-table walker")
struct Stage1WalkerTests {

    private final class Tables {
        var entries: [UInt64: UInt64] = [:]

        /// Writes `descriptor` as the 64-bit entry at `table + index * 8`.
        func set(table: UInt64, index: UInt64, _ descriptor: UInt64) {
            entries[table + index * 8] = descriptor
        }

        func read(_ ipa: UInt64) -> UInt64? { entries[ipa] }
    }

    private static let valid: UInt64 = 0x3          // valid, table or page
    private static let block: UInt64 = 0x1          // valid, block (levels 1 and 2)
    private static let accessFlag: UInt64 = 1 << 10

    /// TCR_EL1 with the given granule selectors and T0SZ/T1SZ.
    private func tcr(t0sz: UInt64, tg0: UInt64, t1sz: UInt64, tg1: UInt64) -> UInt64 {
        t0sz | (tg0 << 14) | (t1sz << 16) | (tg1 << 30)
    }

    private func registers(sctlr: UInt64 = 1, ttbr0: UInt64, ttbr1: UInt64 = 0,
                           tcr: UInt64) -> Stage1Registers {
        Stage1Registers(sctlr: sctlr, ttbr0: ttbr0, ttbr1: ttbr1, tcr: tcr)
    }

    @Test("with the MMU off the IPA is the virtual address")
    func mmuOff() {
        let tables = Tables()
        let result = Stage1Walker.translate(
            0x0000_1234_5678, registers: registers(sctlr: 0, ttbr0: 0x1000, tcr: 0),
            readDescriptor: tables.read)
        #expect(result == .success(0x0000_1234_5678))
    }

    @Test("4 KiB granule, 48-bit TTBR0: a level 3 page descriptor gives the page with the in-page offset")
    func fourKilobytePage() {
        let tables = Tables()
        // VA indices: L0 0, L1 0, L2 1, L3 2, offset 0x678.
        tables.set(table: 0x1000, index: 0, 0x2000 | Self.valid)
        tables.set(table: 0x2000, index: 0, 0x3000 | Self.valid)
        tables.set(table: 0x3000, index: 1, 0x4000 | Self.valid)
        tables.set(table: 0x4000, index: 2, 0x8000_0000 | Self.accessFlag | Self.valid)
        let va: UInt64 = (1 << 21) | (2 << 12) | 0x678
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .success(0x8000_0678))
    }

    @Test("4 KiB granule: a level 2 block maps 2 MiB and keeps the low 21 bits of the VA")
    func twoMegabyteBlock() {
        let tables = Tables()
        tables.set(table: 0x1000, index: 0, 0x2000 | Self.valid)
        tables.set(table: 0x2000, index: 0, 0x3000 | Self.valid)
        tables.set(table: 0x3000, index: 1, 0x4000_0000 | Self.accessFlag | Self.block)
        let va: UInt64 = (1 << 21) | 0x1_2345
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .success(0x4000_0000 + 0x1_2345))
    }

    @Test("4 KiB granule: a level 1 block maps 1 GiB")
    func oneGigabyteBlock() {
        let tables = Tables()
        tables.set(table: 0x1000, index: 0, 0x2000 | Self.valid)
        tables.set(table: 0x2000, index: 3, 0x8000_0000 | Self.accessFlag | Self.block)
        let va: UInt64 = (3 << 30) | 0x0ABC_DEF0
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .success(0x8000_0000 + (0x0ABC_DEF0 & ((1 << 30) - 1))))
    }

    @Test("16 KiB granule walks from level 0 with 11-bit indices")
    func sixteenKilobyteGranule() {
        let tables = Tables()
        // VA = L1 1 | L2 0 | L3 3 | offset 0x123, with 14-bit pages.
        let va: UInt64 = (1 << 36) | (3 << 14) | 0x123
        tables.set(table: 0x10000, index: 0, 0x20000 | Self.valid)
        tables.set(table: 0x20000, index: 1, 0x30000 | Self.valid)
        tables.set(table: 0x30000, index: 0, 0x40000 | Self.valid)
        tables.set(table: 0x40000, index: 3, 0x9000_0000 | Self.accessFlag | Self.valid)
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x10000, tcr: tcr(t0sz: 16, tg0: 2, t1sz: 16, tg1: 1)),
            readDescriptor: tables.read)
        #expect(result == .success(0x9000_0123))
    }

    @Test("64 KiB granule with 48-bit VA starts at level 1")
    func sixtyFourKilobyteGranule() {
        let tables = Tables()
        // VA = L1 1 | L2 0 | L3 2 | offset 0x4567, with 16-bit pages and 13-bit indices.
        let va: UInt64 = (1 << 42) | (2 << 16) | 0x4567
        tables.set(table: 0x10000, index: 1, 0x20000 | Self.valid)
        tables.set(table: 0x20000, index: 0, 0x30000 | Self.valid)
        tables.set(table: 0x30000, index: 2, 0x7000_0000 | Self.accessFlag | Self.valid)
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x10000, tcr: tcr(t0sz: 16, tg0: 1, t1sz: 16, tg1: 3)),
            readDescriptor: tables.read)
        #expect(result == .success(0x7000_4567))
    }

    @Test("an address in the upper half uses TTBR1 and T1SZ")
    func upperHalfUsesTTBR1() {
        let tables = Tables()
        // Upper VA: bits 63:48 are ones, bit 55 selects TTBR1. L3 index 2, offset 0x10.
        let va: UInt64 = 0xFFFF_0000_0000_0000 | (2 << 12) | 0x10
        tables.set(table: 0x5000, index: 0, 0x6000 | Self.valid)
        tables.set(table: 0x6000, index: 0, 0x7000 | Self.valid)
        tables.set(table: 0x7000, index: 0, 0x8000 | Self.valid)
        tables.set(table: 0x8000, index: 2, 0xA000_0000 | Self.accessFlag | Self.valid)
        // TTBR0 points at a different tree that must not be used.
        tables.set(table: 0x1000, index: 0, 0x0000_0000 | Self.valid)
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x1000, ttbr1: 0x5000,
                                     tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .success(0xA000_0010))
    }

    @Test("an upper-half address with bits 63:48 not all ones is not canonical")
    func nonCanonicalUpperAddress() {
        let tables = Tables()
        // Bit 55 selects TTBR1, but bits 63:48 are 0xFE80, not all ones.
        let va: UInt64 = 0xFE80_0000_0000_0000
        let result = Stage1Walker.translate(
            va, registers: registers(ttbr0: 0x1000, ttbr1: 0x5000,
                                     tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .failure(.noncanonicalAddress))
    }

    @Test("an invalid level 3 descriptor fails at level 3")
    func invalidDescriptor() {
        let tables = Tables()
        tables.set(table: 0x1000, index: 0, 0x2000 | Self.valid)
        tables.set(table: 0x2000, index: 0, 0x3000 | Self.valid)
        tables.set(table: 0x3000, index: 0, 0x4000 | Self.valid)
        // L3 entry 0 is readable and zero: not valid.
        tables.set(table: 0x4000, index: 0, 0)
        let result = Stage1Walker.translate(
            0x0, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .failure(.invalidDescriptor(level: 3)))
    }

    @Test("a table outside readable memory fails the walk at that level")
    func unreadableTable() {
        let tables = Tables()
        tables.set(table: 0x1000, index: 0, 0x2000 | Self.valid)
        // The L1 table at 0x2000 is not in the memory the walker can read.
        let result = Stage1Walker.translate(
            0x0, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .failure(.walkFailed(level: 1)))
    }

    @Test("a level 0 block is invalid")
    func levelZeroBlockIsInvalid() {
        let tables = Tables()
        tables.set(table: 0x1000, index: 0, 0x8000_0000 | Self.block)
        let result = Stage1Walker.translate(
            0x0, registers: registers(ttbr0: 0x1000, tcr: tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2)),
            readDescriptor: tables.read)
        #expect(result == .failure(.invalidDescriptor(level: 0)))
    }

    @Test("EPD0 disables the TTBR0 walk")
    func walkDisabledByEPD0() {
        let tables = Tables()
        let disabled = tcr(t0sz: 16, tg0: 0, t1sz: 16, tg1: 2) | (1 << 7)
        let result = Stage1Walker.translate(
            0x0, registers: registers(ttbr0: 0x1000, tcr: disabled), readDescriptor: tables.read)
        #expect(result == .failure(.walkDisabled))
    }
}
