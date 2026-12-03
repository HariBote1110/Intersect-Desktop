import Foundation
import Testing

@testable import SecantMachine

@Suite("Control and MMIOStatistics concurrency")
struct ControlConcurrencyTests {
    @Test("Per-vCPU exit counters accumulate accurately across concurrent vCPU threads")
    func concurrentExitCounters() {
        let cpuCount = 8
        let iterations = 5_000
        let control = Control()
        control.configure(cpuCount: cpuCount)

        let group = DispatchGroup()
        for index in 0..<cpuCount {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for _ in 0..<iterations {
                    control.countDataAbort(index)
                    control.countHVC(index)
                    control.countSystemRegisterTrap(index)
                    control.countVTimer(index)
                    control.countWFI(index)
                }
                group.leave()
            }
        }
        group.wait()

        for index in 0..<cpuCount {
            let counts = Dictionary(uniqueKeysWithValues: control.exitCounts(index).map { ($0.name, $0.value) })
            #expect(counts["data_aborts"] == iterations)
            #expect(counts["hvc"] == iterations)
            #expect(counts["sysreg_traps"] == iterations)
            #expect(counts["vtimer_exits"] == iterations)
            #expect(counts["wfi_wfe"] == iterations)
        }
        let expectedTotal = cpuCount * iterations
        let summary = control.summary()
        #expect(summary.contains("data aborts=\(expectedTotal)"))
        #expect(summary.contains("hvc=\(expectedTotal)"))
        #expect(summary.contains("sysreg traps=\(expectedTotal)"))
        #expect(summary.contains("vtimer=\(expectedTotal)"))
        #expect(summary.contains("wfi/wfe=\(expectedTotal)"))
    }

    @Test("shouldExit and isResetRequested reflect transitions across threads")
    func exitAndResetFlagVisibility() {
        let control = Control()
        control.configure(cpuCount: 4)

        #expect(control.shouldExit == false)
        #expect(control.isResetRequested == false)

        #expect(control.requestReset() == true)
        #expect(control.isResetRequested == true)
        #expect(control.requestReset() == false)

        control.finishReset()
        #expect(control.isResetRequested == false)

        control.requestExit()
        #expect(control.shouldExit == true)
        #expect(control.requestReset() == false)
    }

    @Test("One-shot log flags return true exactly once under concurrent calls")
    func oneShotLogFlagsAreAtomic() {
        final class Tally: @unchecked Sendable {
            let lock = NSLock()
            var vtimerWins = 0
            var mmioWins = 0
            var sysregWins = 0
            var codeWriteWins = 0
        }
        let control = Control()
        let threads = 8
        let tally = Tally()

        let group = DispatchGroup()
        for _ in 0..<threads {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                var localVTimer = 0
                var localMMIO = 0
                var localSysreg = 0
                var localCode = 0
                for _ in 0..<1_000 {
                    if control.firstVTimerExit() { localVTimer += 1 }
                    if control.firstUnknownMMIO() { localMMIO += 1 }
                    if control.firstSystemRegisterTrap() { localSysreg += 1 }
                    if control.firstCodeWrite() { localCode += 1 }
                }
                tally.lock.lock()
                tally.vtimerWins += localVTimer
                tally.mmioWins += localMMIO
                tally.sysregWins += localSysreg
                tally.codeWriteWins += localCode
                tally.lock.unlock()
                group.leave()
            }
        }
        group.wait()

        #expect(tally.vtimerWins == 1)
        #expect(tally.mmioWins == 1)
        #expect(tally.sysregWins == 1)
        #expect(tally.codeWriteWins == 1)
    }

    @Test("MMIOStatistics ignores accesses while disabled and counts accurately once enabled")
    func mmioStatisticsDisabledAndEnabledConcurrency() {
        let stats = MMIOStatistics()
        #expect(stats.isEnabled == false)

        let group = DispatchGroup()
        for threadIndex in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for i in 0..<2_000 {
                    stats.record(0x1000_0000 + UInt64((threadIndex * 16) + (i & 3)), isWrite: i & 1 == 0)
                }
                group.leave()
            }
        }
        group.wait()
        #expect(stats.totalAccesses() == 0)
        #expect(stats.distinctAddresses() == 0)

        stats.enable()
        #expect(stats.isEnabled == true)

        for threadIndex in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for i in 0..<2_000 {
                    stats.record(0x1000_0000 + UInt64(threadIndex * 4), isWrite: i & 1 == 0)
                }
                group.leave()
            }
        }
        group.wait()
        #expect(stats.totalAccesses() == 8_000)
        #expect(stats.distinctAddresses() == 4)

        stats.clear()
        #expect(stats.totalAccesses() == 0)
    }
}
