import Dispatch
import Foundation
import Synchronization
import Testing

@testable import SecantCore

@Test func snapshotRoundHasNoPendingRequestBeforeRequest() {
    let round = StateSnapshotRound(vcpuCount: 2)
    #expect(round.pending(for: 0) == nil)
    #expect(round.pending(for: 1) == nil)
}

@Test func requestMakesEveryVCPUPendingUnderOneGeneration() {
    let round = StateSnapshotRound(vcpuCount: 3)
    let generation = round.request(park: false)
    for index in 0 ..< 3 {
        #expect(round.pending(for: index) == generation)
    }
}

@Test func reportClearsPendingForThatVCPUOnly() {
    let round = StateSnapshotRound(vcpuCount: 2)
    let generation = round.request(park: false)
    round.report(index: 0, generation: generation, text: "vcpu 0\n")
    #expect(round.pending(for: 0) == nil)
    #expect(round.pending(for: 1) == generation)
}

@Test func waitReturnsEveryTextWhenEachVCPUReportsFromItsOwnThread() {
    let vcpuCount = 3
    let round = StateSnapshotRound(vcpuCount: vcpuCount)
    let generation = round.request(park: false)
    // Dedicated threads, like vCPU threads: the GCD pool can be saturated by other
    // tests running in parallel, so its workers may not run in time. The timeout is
    // only an upper bound; `wait` returns as soon as every text has arrived.
    let workers = DispatchGroup()
    for index in 0 ..< vcpuCount {
        workers.enter()
        Thread {
            round.report(index: index, generation: generation, text: "vcpu \(index)\n")
            workers.leave()
        }.start()
    }
    let results = round.wait(timeout: 30)
    workers.wait()

    #expect(results.count == vcpuCount)
    for index in 0 ..< vcpuCount {
        #expect(results[index] == "vcpu \(index)\n")
    }
}

@Test func waitTimesOutAndReturnsThePartialResult() {
    let round = StateSnapshotRound(vcpuCount: 2)
    let generation = round.request(park: false)
    round.report(index: 1, generation: generation, text: "vcpu 1\n")

    let started = Date()
    let results = round.wait(timeout: 0.2)
    let elapsed = Date().timeIntervalSince(started)

    #expect(results == [1: "vcpu 1\n"])
    #expect(elapsed >= 0.15)
    #expect(elapsed < 5)
}

@Test func staleGenerationReportIsIgnoredAfterANewRequest() {
    let round = StateSnapshotRound(vcpuCount: 1)
    let first = round.request(park: false)
    let second = round.request(park: false)
    #expect(first != second)

    round.report(index: 0, generation: first, text: "stale\n")

    #expect(round.pending(for: 0) == second)
    #expect(round.wait(timeout: 0.2).isEmpty)
}

@Test func parkedReportBlocksUntilRelease() {
    let round = StateSnapshotRound(vcpuCount: 1)
    let generation = round.request(park: true)
    let returned = Atomic(false)
    // A dedicated thread, like a vCPU thread: the GCD pool may be saturated by
    // other tests running in parallel.
    let workers = DispatchGroup()
    workers.enter()
    Thread {
        round.report(index: 0, generation: generation, text: "vcpu 0\n")
        returned.store(true, ordering: .releasing)
        workers.leave()
    }.start()

    // The reporting thread must still be parked after the wait has arrived.
    #expect(round.wait(timeout: 2) == [0: "vcpu 0\n"])
    Thread.sleep(forTimeInterval: 0.2)
    let stillParked = !returned.load(ordering: .acquiring)
    #expect(stillParked)

    round.release()
    workers.wait()
    let released = returned.load(ordering: .acquiring)
    #expect(released)
}

@Test func parkedReportGivesUpAfterTheSafetyTimeout() {
    let round = StateSnapshotRound(vcpuCount: 1, parkTimeout: 0.2)
    let generation = round.request(park: true)
    let started = Date()
    round.report(index: 0, generation: generation, text: "vcpu 0\n")
    let elapsed = Date().timeIntervalSince(started)

    #expect(elapsed >= 0.15)
    #expect(elapsed < 5)
}

@Test func unparkedReportDoesNotBlock() {
    let round = StateSnapshotRound(vcpuCount: 1, parkTimeout: 60)
    let generation = round.request(park: false)
    let started = Date()
    round.report(index: 0, generation: generation, text: "vcpu 0\n")
    #expect(Date().timeIntervalSince(started) < 5)
}

@Test func vcpuStateTextFormatsAHeaderAndFixedWidthHexLines() {
    var text = VCPUStateText(index: 1)
    text.add("pc", 0x1234)
    text.add("cpsr", 0xFFFF_FFFF_FFFF_FFFF)
    text.addLabel("last_exit", "EXCEPTION")
    text.addFailure("icc_rpr_el1", code: -42)

    #expect(text.text == """
        vcpu 1
        pc=0x0000000000001234
        cpsr=0xffffffffffffffff
        last_exit=EXCEPTION
        icc_rpr_el1=error -42

        """)
}

@Test func vcpuStateTextWithoutValuesIsOnlyTheHeader() {
    let text = VCPUStateText(index: 0)
    #expect(text.text == "vcpu 0\n")
}
