// A state dump of every vCPU, taken while the guest is running.
//
// The orchestrator asks for one round; each vCPU thread notices the request at
// the top of its run loop (after the hypervisor kick), reads its own registers
// (HVF only lets the owning thread do that) and reports the text here. The
// decisions live in this file so that `swift test` can hold them still without
// Hypervisor.framework; nothing here may be called from a signal handler.

import Foundation
import Synchronization

/// Coordinates one state dump across the vCPU threads.
///
/// Generations start at 1 and grow with every `request`; generation 0 means no
/// round has been asked for yet. A report carries the generation it answers, so
/// a late report from an earlier round can never be mistaken for the current one.
public final class StateSnapshotRound: @unchecked Sendable {
    /// One per vCPU. A class, so that each atomic can live in an array.
    private final class ReportMark: @unchecked Sendable {
        /// The generation this vCPU last reported in.
        let generation = Atomic<UInt64>(0)
    }

    private let vcpuCount: Int
    private let parkTimeout: TimeInterval
    /// The generation in force. Read without the lock by `pending(for:)`.
    private let currentGeneration = Atomic<UInt64>(0)
    private let marks: [ReportMark]

    /// Everything below is guarded by `condition`.
    private let condition = NSCondition()
    private var generation: UInt64 = 0
    private var parks = false
    private var released = false
    private var texts: [Int: String] = [:]

    /// - Parameter parkTimeout: how long a parked vCPU waits for `release()`
    ///   before it carries on by itself, so that a lost release cannot wedge the
    ///   guest for ever.
    public init(vcpuCount: Int, parkTimeout: TimeInterval = 120) {
        precondition(vcpuCount >= 1)
        self.vcpuCount = vcpuCount
        self.parkTimeout = parkTimeout
        self.marks = (0 ..< vcpuCount).map { _ in ReportMark() }
    }

    /// Starts a new round and returns its generation. `park` asks every vCPU
    /// that reports to hold still until `release()`, so that the guest RAM can
    /// be written out while nothing changes it.
    public func request(park: Bool) -> UInt64 {
        condition.lock()
        generation += 1
        parks = park
        released = false
        texts = [:]
        let next = generation
        currentGeneration.store(next, ordering: .releasing)
        // Wake any vCPU still parked in an earlier round: its generation is over.
        condition.broadcast()
        condition.unlock()
        return next
    }

    /// The generation vCPU `index` still owes a report for, or nil when there is
    /// no round or the vCPU has already reported in it. Lock-free: every vCPU
    /// calls this on each pass of its run loop.
    public func pending(for index: Int) -> UInt64? {
        let current = currentGeneration.load(ordering: .acquiring)
        guard current != 0 else { return nil }
        guard marks.indices.contains(index) else { return nil }
        return marks[index].generation.load(ordering: .acquiring) == current ? nil : current
    }

    /// Stores vCPU `index`'s text for `generation`. A stale generation is
    /// dropped. When the round is parked, the calling vCPU then waits here until
    /// `release()`, or until the safety timeout passes.
    public func report(index: Int, generation reported: UInt64, text: String) {
        guard marks.indices.contains(index) else { return }
        condition.lock()
        defer { condition.unlock() }
        guard reported == generation else { return }

        texts[index] = text
        marks[index].generation.store(reported, ordering: .releasing)
        condition.broadcast()

        guard parks else { return }
        let deadline = Date(timeIntervalSinceNow: parkTimeout)
        while !released, generation == reported {
            if !condition.wait(until: deadline) { break }
        }
    }

    /// Blocks until every vCPU has reported in the current round or `timeout`
    /// passes, and returns what has arrived, keyed by vCPU index.
    public func wait(timeout: TimeInterval) -> [Int: String] {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while texts.count < vcpuCount {
            if !condition.wait(until: deadline) { break }
        }
        return texts
    }

    /// Lets the parked vCPUs carry on.
    public func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Formats one vCPU's dump as stable, greppable text:
///
///     vcpu 1
///     pc=0x0000000000001234
///     last_exit=EXCEPTION
///
/// Values are fixed-width hexadecimal, so a column of them lines up and a
/// search for `name=0x` finds them all.
public struct VCPUStateText: Sendable {
    public let index: Int
    private var lines: [String] = []

    public init(index: Int) {
        self.index = index
    }

    /// A register or counter, written as 16 hexadecimal digits.
    public mutating func add(_ name: String, _ value: UInt64) {
        let digits = String(value, radix: 16)
        let padded = String(repeating: "0", count: max(0, 16 - digits.count)) + digits
        lines.append("\(name)=0x\(padded)")
    }

    /// A value that is a word, such as an exit reason.
    public mutating func addLabel(_ name: String, _ text: String) {
        lines.append("\(name)=\(text)")
    }

    /// A read that the hypervisor refused. The dump records it and carries on.
    public mutating func addFailure(_ name: String, code: Int32) {
        lines.append("\(name)=error \(code)")
    }

    /// The whole dump, one line per value, ending with a newline.
    public var text: String {
        (["vcpu \(index)"] + lines).map { $0 + "\n" }.joined()
    }
}

// V4f: a vCPU that waits for PSCI CPU_ON cannot report, so the dump writes it as
// powered off instead, and such a vCPU counts as quiescent.

/// The line a vCPU that is waiting for PSCI CPU_ON takes in a state dump.
public func stateDumpPoweredOffLine(index: Int) -> String {
    "vcpu \(index): powered off (waiting for PSCI CPU_ON)\n"
}

/// Whether a dump is quiescent: every vCPU either reported or is powered off.
public func isStateDumpQuiescent(vcpuCount: Int, reported: Int, poweredOff: Int) -> Bool {
    reported + poweredOff >= vcpuCount
}
