import Testing

@testable import SecantCore

/// V4f: `hv_gic_reset()` leaves each vCPU's CPU-interface registers alone, so a
/// warm reset has to write the start-up values back from the vCPU's own thread.
/// The order and the snapshot are decisions, so they live in SecantCore.
@Suite("GIC CPU interface reset")
struct GICCPUInterfaceResetTests {
    @Test("The active-priority registers are restored first, then PMR")
    func activePriorityComesFirst() {
        let order = GICCPUInterfaceRegister.restoreOrder
        let ap0 = order.firstIndex(of: .ap0r0)
        let ap1 = order.firstIndex(of: .ap1r0)
        let pmr = order.firstIndex(of: .pmr)
        #expect(ap0 != nil)
        #expect(ap1 != nil)
        #expect(pmr != nil)
        if let ap0, let ap1, let pmr {
            #expect(ap0 < pmr)
            #expect(ap1 < pmr)
        }
    }

    @Test("Every register appears in the restore order exactly once")
    func orderIsComplete() {
        let order = GICCPUInterfaceRegister.restoreOrder
        #expect(order.count == GICCPUInterfaceRegister.allCases.count)
        #expect(Set(order) == Set(GICCPUInterfaceRegister.allCases))
    }

    @Test("RPR is read-only and never restored")
    func runningPriorityIsNeverRestored() {
        let names = GICCPUInterfaceRegister.restoreOrder.map(\.name)
        #expect(!names.contains("RPR_EL1"))
        #expect(!names.contains("ICC_RPR_EL1"))
    }

    @Test("A snapshot stores and returns each value")
    func snapshotRoundTrip() {
        var snapshot = GICCPUInterfaceSnapshot()
        for (index, register) in GICCPUInterfaceRegister.allCases.enumerated() {
            snapshot[register] = UInt64(0x100 + index)
        }
        for (index, register) in GICCPUInterfaceRegister.allCases.enumerated() {
            #expect(snapshot[register] == UInt64(0x100 + index))
        }
    }

    @Test("A register that was never stored reads as nil")
    func unsetReadsNil() {
        var snapshot = GICCPUInterfaceSnapshot()
        #expect(snapshot[.ap1r0] == nil)
        snapshot[.ap1r0] = 0x400
        #expect(snapshot[.ap1r0] == 0x400)
        snapshot[.ap1r0] = nil
        #expect(snapshot[.ap1r0] == nil)
    }
}
