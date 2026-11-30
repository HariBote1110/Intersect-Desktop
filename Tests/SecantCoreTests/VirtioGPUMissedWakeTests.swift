import Testing

@testable import SecantCore

/// The missed-wake log counts every fence that a safety-timeout poll retires, by category,
/// and prints only the first detail lines (see `MissedWakeLog` in VirtioGPU3D.swift).
@Suite("VirtioGPU missed wake log")
struct VirtioGPUMissedWakeTests {

    private func event(context: UInt32? = 7, capset: UInt32? = 2, ring: UInt8 = 0,
                       fence: UInt64 = 1, watched: Bool = true, readable: Bool = false)
        -> MissedWakeLog.Event {
        MissedWakeLog.Event(context: context, capset: capset, ringIndex: ring, fenceID: fence,
                            ageMicroseconds: 60_000, waitMicroseconds: 50_000,
                            descriptorWatched: watched, readableBeforePoll: readable,
                            watchedDescriptorCount: 2)
    }

    @Test("every miss is counted, but only the first 50 get a detail line")
    func countsEveryMissAndLimitsDetail() {
        var log = MissedWakeLog()
        for index in 0..<60 {
            let line = log.record(event(fence: UInt64(index + 1)))
            #expect((line != nil) == (index < 50))
        }
        #expect(log.total == 60)
    }

    @Test("misses are grouped by context, capset, ring, descriptor watch and pipe state")
    func groupsByCategory() {
        var log = MissedWakeLog()
        _ = log.record(event(context: 7, ring: 0))
        _ = log.record(event(context: 7, ring: 0))
        _ = log.record(event(context: 9, ring: 33, readable: true))
        #expect(log.categoryCounts.count == 2)
        #expect(log.categoryCounts[MissedWakeLog.category(for: event(context: 7, ring: 0))] == 2)
        #expect(log.categoryCounts[MissedWakeLog.category(for: event(context: 9, ring: 33, readable: true))] == 1)
    }

    @Test("a fence with no watched descriptor is its own category, not merged with a watched one")
    func unwatchedIsSeparate() {
        let watched = MissedWakeLog.category(for: event(watched: true))
        let unwatched = MissedWakeLog.category(for: event(watched: false))
        #expect(watched != unwatched)
    }

    @Test("safety timeouts are counted, and those with a request pending are counted apart")
    func countsTimeouts() {
        var log = MissedWakeLog()
        log.recordTimeout(requestPending: false)
        log.recordTimeout(requestPending: true)
        log.recordTimeout(requestPending: true)
        #expect(log.timeouts == 3)
        #expect(log.timeoutsWithPendingRequest == 2)
    }

    @Test("the summary gives the totals and each category's count")
    func summaryText() throws {
        var log = MissedWakeLog()
        #expect(log.summaryText == nil)
        log.recordTimeout(requestPending: false)
        _ = log.record(event(context: 7, ring: 0))
        let summary = try #require(log.summaryText)
        #expect(summary.contains("safety timeouts 1 (0 with a request pending)"))
        #expect(summary.contains("missed wakes 1"))
        #expect(summary.contains(MissedWakeLog.category(for: event(context: 7, ring: 0)) + ": 1"))
    }
}
