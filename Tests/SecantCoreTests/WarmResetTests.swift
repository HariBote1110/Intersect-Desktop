import Testing

@testable import SecantCore

/// V4e: the reset order and the safety valve are the two parts of the warm
/// reset that are decisions rather than hypervisor calls, so they live in
/// SecantCore where they can be tested without Hypervisor.framework.
@Suite("Warm reset")
struct WarmResetTests {
    // MARK: - The order of the machine-wide reset

    @Test("The order opens with the GIC and closes with the statistics")
    func orderEnds() {
        let steps = WarmReset.steps
        #expect(steps.first == .gic)
        #expect(steps.last == .statistics)
    }

    @Test("Every declared step appears exactly once in the order")
    func orderIsComplete() {
        #expect(WarmReset.steps.count == WarmResetStep.allCases.count)
        #expect(Set(WarmReset.steps) == Set(WarmResetStep.allCases))
    }

    @Test("The GIC is reset before any device, so a stale line meets a fresh GIC")
    func gicComesFirst() {
        let steps = WarmReset.steps
        let gic = steps.firstIndex(of: .gic)
        #expect(gic == 0)
        for step in [WarmResetStep.pl011, .rtc, .fwCfg, .ramFB, .pciHost,
                     .virtioBlock, .virtioGPU, .virtioFS, .nvme, .xhci, .deviceTree] {
            let index = steps.firstIndex(of: step)
            #expect(index != nil)
            #expect(gic! < index!, "\(step) must follow the GIC reset")
        }
    }

    @Test("Every device is reset before the flash and its direct map")
    func devicesBeforeFlash() {
        let steps = WarmReset.steps
        let flash = steps.firstIndex(of: .varsFlash)!
        for step in [WarmResetStep.pl011, .rtc, .fwCfg, .ramFB, .pciHost,
                     .virtioBlock, .virtioGPU, .virtioFS, .nvme, .xhci] {
            #expect(steps.firstIndex(of: step)! < flash, "\(step) must precede the flash reset")
        }
    }

    @Test("The direct map follows the flash, and the statistics come last")
    func flashThenMappingThenStatistics() {
        let steps = WarmReset.steps
        let flash = steps.firstIndex(of: .varsFlash)!
        let mapping = steps.firstIndex(of: .varsMapping)!
        let statistics = steps.firstIndex(of: .statistics)!
        #expect(flash < mapping)
        #expect(mapping < statistics)
    }

    @Test("The device tree is rewritten after the GIC and before the flash")
    func deviceTreePosition() {
        let steps = WarmReset.steps
        let gic = steps.firstIndex(of: .gic)!
        let tree = steps.firstIndex(of: .deviceTree)!
        let flash = steps.firstIndex(of: .varsFlash)!
        #expect(gic < tree)
        #expect(tree < flash)
    }

    // MARK: - The barrier every vCPU has to reach

    @Test("The barrier is met once every vCPU has arrived")
    func barrierNeedsEveryVCpu() {
        var barrier = ResetBarrier(vcpuCount: 2)
        #expect(barrier.outcome == .waiting)
        barrier.join(0)
        #expect(barrier.outcome == .waiting)
        barrier.join(1)
        #expect(barrier.outcome == .satisfied)
    }

    @Test("A vCPU counts once per reset, however often it arrives")
    func barrierCountsEachVCpuOnce() {
        var barrier = ResetBarrier(vcpuCount: 2)
        barrier.join(0)
        barrier.join(0)
        #expect(barrier.outcome == .waiting)
        barrier.join(1)
        barrier.join(1)
        #expect(barrier.outcome == .satisfied)
    }

    @Test("Every reset asks for every vCPU again")
    func barrierStartsEachResetEmpty() {
        var barrier = ResetBarrier(vcpuCount: 2)
        barrier.join(0)
        barrier.join(1)
        #expect(barrier.outcome == .satisfied)
        barrier.beginReset()
        #expect(barrier.outcome == .waiting)
        barrier.join(1)
        #expect(barrier.outcome == .waiting)
        barrier.join(0)
        #expect(barrier.outcome == .satisfied)
    }

    @Test("A vCPU that stopped for good breaks the barrier instead of leaving it waiting")
    func failedVCpuBreaksTheBarrier() {
        var barrier = ResetBarrier(vcpuCount: 2)
        barrier.join(0)
        barrier.fail(1)
        // Waiting for a vCPU that will never arrive would leave the
        // orchestrator polling for ever; the machine stops as a failure.
        #expect(barrier.outcome == .failed)
        barrier.join(1)
        #expect(barrier.outcome == .failed)
    }

    @Test("A failure outlives the reset it happened in")
    func failureOutlivesTheReset() {
        var barrier = ResetBarrier(vcpuCount: 2)
        barrier.fail(1)
        barrier.beginReset()
        #expect(barrier.outcome == .failed)
    }

    @Test("A one vCPU machine is satisfied by its only vCPU")
    func singleVCpuBarrier() {
        var barrier = ResetBarrier(vcpuCount: 1)
        #expect(barrier.outcome == .waiting)
        barrier.join(0)
        #expect(barrier.outcome == .satisfied)
    }

    // MARK: - The reset loop guard

    private let second: UInt64 = 1_000_000_000

    @Test("Four resets inside the window may reboot again")
    func fourResetsAreAllowed() {
        var guardRail = WarmResetLoopGuard()
        for index in 0 ..< 4 {
            // A mutating call cannot sit inside the macro's expansion, so the
            // answer is taken first and then held to.
            let allowed = guardRail.allowReset(at: UInt64(index) * 1_500_000_000)
            #expect(allowed)
        }
        #expect(guardRail.resetsInWindow == 4)
    }

    @Test("The fifth reset inside ten seconds is treated as a loop")
    func fifthResetStops() {
        var guardRail = WarmResetLoopGuard()
        for index in 0 ..< 4 {
            let allowed = guardRail.allowReset(at: UInt64(index) * second)
            #expect(allowed)
        }
        let fifth = guardRail.allowReset(at: 4 * second)
        #expect(!fifth)
        #expect(guardRail.resetsInWindow == 5)
    }

    @Test("Resets spread wider than the window never trip the guard")
    func slowResetsAreAllowed() {
        var guardRail = WarmResetLoopGuard()
        for index in 0 ..< 20 {
            let allowed = guardRail.allowReset(at: UInt64(index) * 3 * second)
            #expect(allowed)
        }
    }

    @Test("A reset exactly one window after the previous one leaves the window")
    func windowIsOpenAtTheLeftEdge() {
        var guardRail = WarmResetLoopGuard()
        let first = guardRail.allowReset(at: 0)
        #expect(first)
        let secondReset = guardRail.allowReset(at: 10 * second)
        #expect(secondReset)
        #expect(guardRail.resetsInWindow == 1)
    }

    @Test("The guard can be built with a custom window and limit")
    func customWindow() {
        var guardRail = WarmResetLoopGuard(window: 2 * second, limit: 1)
        let first = guardRail.allowReset(at: 0)
        #expect(first)
        let early = guardRail.allowReset(at: second)
        #expect(!early)
        let late = guardRail.allowReset(at: 5 * second)
        #expect(late)
    }

    @Test("The default guard is the ten second, five reset rule the design asks for")
    func defaultGuardMatchesTheDesign() {
        // "10 秒以内に 5 回" is a loop: four reboots are allowed, the fifth ends
        // the run.
        #expect(WarmResetLoopGuard().window == 10 * second)
        #expect(WarmResetLoopGuard().limit == 4)

        var guardRail = WarmResetLoopGuard()
        var allowed = 0
        for index in 0 ..< 5 {
            let answer = guardRail.allowReset(at: UInt64(index) * second / 2 + second / 2)
            if answer { allowed += 1 }
        }
        #expect(allowed == 4)
        #expect(guardRail.resetsInWindow == 5)
    }
}
