import Hypervisor
import SecantCore
import Synchronization

/// Where a vCPU is in the PSCI state machine: parked until CPU_ON, asked to
/// start but not yet running, or running.
package enum VCpuPhase {
    case off
    case onPending
    case on
}

/// Why an OFF vCPU stopped waiting: the machine starts it, stops, or begins a
/// warm reset and needs it at the barrier.
package enum ParkOutcome {
    case start(entry: UInt64, context: UInt64)
    case reset
    case exit
}

/// State shared between the orchestrator, the stdin thread and the vCPU threads.
package final class Control: @unchecked Sendable {
    private let mutex = Mutex()
    private let condition = Condition()

    /// Everything known about one vCPU. Guarded by `mutex`.
    fileprivate struct Slot {
        var id: hv_vcpu_t?
        var phase: VCpuPhase = .off
        var startPC: UInt64 = 0
        var context: UInt64 = 0
        var lastReason = "none"
        var lastPC: UInt64 = 0
        var lastESR: UInt64 = 0
        var lastFAR: UInt64 = 0
        var lastIPA: UInt64 = 0
        var exitCode: Int32 = 0
        /// The warm-reset barrier this vCPU has already joined, so that a vCPU
        /// which is still leaving one barrier cannot be counted twice for it.
        var joinedResetEpoch = 0
    }

    /// Lock-free exit counters for one vCPU. Padded to 128 bytes to avoid false
    /// sharing across Apple Silicon cores on the VM-exit hot path.
    private final class VCpuCounters: @unchecked Sendable {
        let dataAborts = Atomic<Int>(0)
        let hvc = Atomic<Int>(0)
        let systemRegisterTraps = Atomic<Int>(0)
        let vtimer = Atomic<Int>(0)
        let wfi = Atomic<Int>(0)
        private let _pad0: UInt64 = 0
        private let _pad1: UInt64 = 0
        private let _pad2: UInt64 = 0
        private let _pad3: UInt64 = 0
        private let _pad4: UInt64 = 0
        private let _pad5: UInt64 = 0
        private let _pad6: UInt64 = 0
        private let _pad7: UInt64 = 0
        private let _pad8: UInt64 = 0
        private let _pad9: UInt64 = 0
        private let _pad10: UInt64 = 0
    }

    private var slots = [Slot()]
    /// One entry per vCPU, sized once in `configure(cpuCount:)` before vCPU threads start.
    private var counters = [VCpuCounters()]
    /// V4f: per vCPU, true while the vCPU waits in PSCI for CPU_ON (or for the
    /// CPU_OFF restart). Such a vCPU never reaches the top of its run loop, so a
    /// state dump reads this flag instead of waiting for a report. Guarded by
    /// `mutex`, which the waiter holds except while it sleeps on `condition`.
    private var waitingForStart = [false]
    private var exitRequested = false
    /// Lock-free mirror of `exitRequested` for the vCPU run loop; updated under `mutex`.
    private let exitRequestedFlag = Atomic<Bool>(false)
    private var inputPending = false
    private var exitCode: Int32 = 0
    /// V4e: a warm reset is being coordinated. Set by `requestReset()`, cleared
    /// by `finishReset()` once the machine has been put back.
    private var resetRequested = false
    /// Lock-free mirror of `resetRequested` for the vCPU run loop; updated under `mutex`.
    private let resetRequestedFlag = Atomic<Bool>(false)
    /// Which vCPUs have reached the barrier of the reset in progress, and which
    /// have stopped for good. The decisions live in `ResetBarrier`, so the
    /// barrier's outcome (waiting, satisfied, or failed because a vCPU is gone)
    /// is a tested value rather than a loop that happens not to hang.
    private var resetBarrier = ResetBarrier(vcpuCount: 1)
    /// Bumped by every `requestReset()`. A barrier belongs to one epoch, so a
    /// reset asked for while a vCPU is still leaving the previous barrier gets
    /// its own count of arrivals instead of reusing the old one.
    private var resetEpoch = 0

    /// The reset epoch so far, for the initial-state tests.
    package var currentResetEpoch: Int { mutex.withLock { resetEpoch } }

    private let loggedVTimer = Atomic<Bool>(false)
    private let loggedUnknownMMIO = Atomic<Bool>(false)
    private let loggedSystemRegister = Atomic<Bool>(false)
    private let loggedCodeWrite = Atomic<Bool>(false)
    /// Per-PC limits on the ISV=0 log lines, one for emulations and one for skipped accesses.
    private var isv0Emulations = ISV0LogLimiter(limit: ISV0LogLimiter.defaultLimit)
    private var isv0Skips = ISV0LogLimiter(limit: ISV0LogLimiter.defaultLimit)

    package var cpuCount: Int {
        mutex.withLock { slots.count }
    }

    /// Sizes the per-vCPU table. Called once, before any vCPU thread exists.
    package func configure(cpuCount: Int) {
        mutex.withLock {
            precondition(cpuCount >= 1)
            slots = (0 ..< cpuCount).map { _ in Slot() }
            counters = (0 ..< cpuCount).map { _ in VCpuCounters() }
            waitingForStart = Array(repeating: false, count: cpuCount)
            resetBarrier = ResetBarrier(vcpuCount: cpuCount)
        }
    }

    package var shouldExit: Bool {
        exitRequestedFlag.load(ordering: .acquiring)
    }

    package func requestExit() {
        mutex.withLock {
            exitRequested = true
            exitRequestedFlag.store(true, ordering: .releasing)
            condition.broadcast()
        }
    }

    package func setVCpu(_ index: Int, id: hv_vcpu_t) {
        mutex.withLock { slots[index].id = id }
    }

    /// The identifiers of the vCPUs that have been created and not yet released.
    package var registeredVCpuIDs: [hv_vcpu_t] {
        mutex.withLock { slots.compactMap(\.id) }
    }

    /// Forgets every vCPU identifier. The teardown calls it once the vCPU threads have
    /// destroyed their vCPUs, so that a later kick cannot name a destroyed one.
    package func clearVCpuIDs() {
        mutex.withLock {
            for index in slots.indices { slots[index].id = nil }
        }
    }

    /// Ask every running vCPU to leave hv_vcpu_run as soon as possible. vCPUs
    /// that are still OFF are woken so that their threads can return too.
    package func kickAllVCpus() {
        let ids = mutex.withLock { slots.compactMap(\.id) }
        condition.broadcast()
        guard !ids.isEmpty else { return }
        var list = ids
        _ = hv_vcpus_exit(&list, UInt32(list.count))
    }

    // MARK: PSCI state

    /// Asks vCPU `index` to start at `entry` with `context` in x0. Returns
    /// false when the vCPU is already on (or on its way on).
    package func requestStart(index: Int, entry: UInt64, context: UInt64) -> Bool {
        mutex.withLock {
            guard slots[index].phase == .off else { return false }
            slots[index].phase = .onPending
            slots[index].startPC = entry
            slots[index].context = context
            condition.broadcast()
            return true
        }
    }

    /// Parks the calling thread until CPU_ON names vCPU `index`. The phase
    /// moves to ON_PENDING on entry and to ON once the vCPU has its registers.
    package func waitForStart(_ index: Int) -> ParkOutcome {
        mutex.withLock {
            waitingForStart[index] = true
            defer { waitingForStart[index] = false }
            while slots[index].phase == .off, !exitRequested, !resetRequested {
                condition.wait(mutex)
            }
            if exitRequested { return .exit }
            if resetRequested { return .reset }
            guard slots[index].phase == .onPending else { return .exit }
            return .start(entry: slots[index].startPC, context: slots[index].context)
        }
    }

    // MARK: Warm reset (V4e)

    /// V4f: whether vCPU `index` is parked in `waitForStart`, i.e. powered off.
    package func isWaitingForStart(_ index: Int) -> Bool {
        mutex.withLock { waitingForStart[index] }
    }

    /// True while a warm reset is being coordinated. A vCPU that sees it must
    /// leave `hv_vcpu_run` and go to the barrier instead of re-entering the
    /// guest, so that no vCPU is running while the machine is put back.
    package var isResetRequested: Bool {
        resetRequestedFlag.load(ordering: .acquiring)
    }

    /// Called by the vCPU that took PSCI SYSTEM_RESET. Every thread is woken so
    /// that the parked ones return to the barrier as well. Returns false when a
    /// reset is already in progress or the machine is stopping, in which case
    /// the caller has nothing left to do but leave.
    @discardableResult
    package func requestReset() -> Bool {
        let accepted = mutex.withLock { () -> Bool in
            guard !exitRequested, !resetRequested else { return false }
            resetRequested = true
            resetRequestedFlag.store(true, ordering: .releasing)
            resetEpoch += 1
            resetBarrier.beginReset()
            condition.broadcast()
            return true
        }
        guard accepted else { return false }
        kickAllVCpus()
        return true
    }

    /// Whether the barrier of the reset in progress has been met. The
    /// orchestrator polls this, so that a signal can still end the run while it
    /// waits: a vCPU that sees the signal leaves without joining the barrier.
    package var resetBarrierOutcome: ResetBarrierOutcome {
        mutex.withLock { resetBarrier.outcome }
    }

    /// Records that vCPU `index` stopped for good. A reset barrier that was
    /// waiting for it can never be met, so the orchestrator stops the machine
    /// as a failure instead of polling for a thread that is gone.
    package func noteVCpuFailure(_ index: Int) {
        mutex.withLock {
            resetBarrier.fail(index)
            condition.broadcast()
        }
    }

    /// Called by a vCPU thread: joins the barrier of the reset in progress and
    /// waits there until the orchestrator has put the machine back. Returns
    /// false when the thread should end instead of restarting.
    ///
    /// A vCPU counts once per epoch, and returns as soon as a *new* reset takes
    /// over (the caller then simply joins that barrier too).
    package func awaitResetBarrier(_ index: Int) -> Bool {
        mutex.withLock {
            let epoch = resetEpoch
            if slots[index].joinedResetEpoch != epoch {
                slots[index].joinedResetEpoch = epoch
                resetBarrier.join(index)
                condition.broadcast()
            }
            while !exitRequested, resetRequested, slots[index].joinedResetEpoch == resetEpoch {
                condition.wait(mutex)
            }
            return !exitRequested
        }
    }

    /// Warm reset: every vCPU goes back to OFF, so the guest brings the
    /// secondaries up with PSCI CPU_ON, exactly as it does on a cold boot. The
    /// boot vCPU marks itself running again.
    package func resetPhases() {
        mutex.withLock {
            for index in slots.indices {
                slots[index].phase = .off
                slots[index].startPC = 0
                slots[index].context = 0
            }
        }
    }

    /// Releases the barrier: the vCPUs re-initialise their registers and run
    /// again, or end when the machine is stopping.
    package func finishReset() {
        mutex.withLock {
            resetRequested = false
            resetRequestedFlag.store(false, ordering: .releasing)
            resetBarrier.beginReset()
            condition.broadcast()
        }
    }

    package func markRunning(_ index: Int) {
        mutex.withLock { slots[index].phase = .on }
    }

    /// PSCI CPU_OFF: the vCPU stops running and waits for the next CPU_ON.
    package func markOff(_ index: Int) {
        mutex.withLock {
            slots[index].phase = .off
            slots[index].startPC = 0
            slots[index].context = 0
        }
    }

    /// ON = 0, OFF = 1, ON_PENDING = 2 (DEN 0022 AFFINITY_INFO return values).
    package func phaseCode(_ index: Int) -> UInt64 {
        mutex.withLock {
            switch slots[index].phase {
            case .on: return 0
            case .off: return 1
            case .onPending: return 2
            }
        }
    }

    package func noteInput() {
        mutex.withLock { inputPending = true }
    }

    package func consumeInputPending() -> Bool {
        mutex.withLock {
            let pending = inputPending
            inputPending = false
            return pending
        }
    }

    package func firstVTimerExit() -> Bool {
        guard !loggedVTimer.load(ordering: .relaxed) else { return false }
        return !loggedVTimer.exchange(true, ordering: .acquiringAndReleasing)
    }

    package func firstUnknownMMIO() -> Bool {
        guard !loggedUnknownMMIO.load(ordering: .relaxed) else { return false }
        return !loggedUnknownMMIO.exchange(true, ordering: .acquiringAndReleasing)
    }

    package func firstSystemRegisterTrap() -> Bool {
        guard !loggedSystemRegister.load(ordering: .relaxed) else { return false }
        return !loggedSystemRegister.exchange(true, ordering: .acquiringAndReleasing)
    }

    /// System registers already reported by the PMU trace, with their access
    /// counts. Guarded by `mutex`.
    private var performanceMonitorRegisters: [String: Int] = [:]

    /// Records one trapped PMU register. Returns the line to print when this
    /// is the first access to that register, nil otherwise.
    ///
    /// `handled` says whether the vCPU's `VirtualPMU` implemented the access;
    /// a register the model leaves out is still counted, so the summary can
    /// point at the next piece of the PMU a guest expects.
    package func notePerformanceMonitorRegister(_ register: VirtualPMURegister,
                                        handled: Bool) -> String? {
        let key = register.description
        return mutex.withLock {
            performanceMonitorRegisters[key, default: 0] += 1
            guard performanceMonitorRegisters[key] == 1 else { return nil }
            return "[v2] trapped performance monitor register \(key)"
                + (handled ? " (handled by VirtualPMU)" : " (not modelled; reads return 0)")
        }
    }

    /// One line per distinct PMU register that trapped, for the summary.
    package func performanceMonitorSummary() -> String? {
        mutex.withLock {
            guard !performanceMonitorRegisters.isEmpty else { return nil }
            let registers = performanceMonitorRegisters
                .sorted { $0.key < $1.key }
                .map { "\($0.key) x\($0.value)" }
                .joined(separator: ", ")
            return "PMU register traps: \(performanceMonitorRegisters.reduce(0) { $0 + $1.value })"
                + " in \(performanceMonitorRegisters.count) register(s): \(registers)"
        }
    }

    /// True the first time the guest writes to the read-only code flash.
    /// Decides whether an ISV=0 message for `pc` is logged, is replaced by the
    /// suppression notice, or is counted silently. See ``ISV0LogLimiter``.
    package func noteISV0(_ kind: ISV0LogKind, pc: UInt64) -> ISV0LogLimiter.Decision {
        mutex.withLock {
            switch kind {
            case .emulated: return isv0Emulations.note(pc: pc)
            case .skipped: return isv0Skips.note(pc: pc)
            }
        }
    }

    /// One line per guest PC whose ISV=0 messages were suppressed, the busiest first,
    /// at most 16 PCs. Empty when nothing was suppressed.
    package func isv0SuppressedSummary() -> [String] {
        mutex.withLock {
            let emulated = isv0Emulations.suppressedByPC
            let skipped = isv0Skips.suppressedByPC
            func total(_ pc: UInt64) -> Int { (emulated[pc] ?? 0) + (skipped[pc] ?? 0) }
            let pcs = Set(emulated.keys).union(skipped.keys).sorted { lhs, rhs in
                total(lhs) != total(rhs) ? total(lhs) > total(rhs) : lhs < rhs
            }
            return pcs.prefix(16).map { pc in
                "ISV=0 messages suppressed at pc=\(hex(pc)):"
                    + " emulations \(emulated[pc] ?? 0), aborts \(skipped[pc] ?? 0)"
            }
        }
    }

    package func firstCodeWrite() -> Bool {
        guard !loggedCodeWrite.load(ordering: .relaxed) else { return false }
        return !loggedCodeWrite.exchange(true, ordering: .acquiringAndReleasing)
    }

    /// Records the exit code of one vCPU. The first non-zero code wins, so a
    /// clean SYSTEM_RESET from another vCPU cannot hide a failure.
    package func recordExit(index: Int, code: Int32) {
        mutex.withLock {
            slots[index].exitCode = code
            if code != 0, exitCode == 0 { exitCode = code }
        }
    }

    package func setExitCode(_ code: Int32) {
        mutex.withLock {
            if code != 0, exitCode == 0 { exitCode = code }
        }
    }

    package func currentExitCode() -> Int32 {
        mutex.withLock { exitCode }
    }

    package func noteLastExit(index: Int, reason: String, pc: UInt64, esr: UInt64,
                      far: UInt64, ipa: UInt64) {
        mutex.withLock {
            slots[index].lastReason = reason
            slots[index].lastPC = pc
            slots[index].lastESR = esr
            slots[index].lastFAR = far
            slots[index].lastIPA = ipa
        }
    }

    package func countDataAbort(_ index: Int) { counters[index].dataAborts.wrappingAdd(1, ordering: .relaxed) }
    package func countHVC(_ index: Int) { counters[index].hvc.wrappingAdd(1, ordering: .relaxed) }
    package func countSystemRegisterTrap(_ index: Int) { counters[index].systemRegisterTraps.wrappingAdd(1, ordering: .relaxed) }
    package func countVTimer(_ index: Int) { counters[index].vtimer.wrappingAdd(1, ordering: .relaxed) }
    package func countWFI(_ index: Int) { counters[index].wfi.wrappingAdd(1, ordering: .relaxed) }

    /// This vCPU's exit counters, for a state dump.
    package func exitCounts(_ index: Int) -> [(name: String, value: Int)] {
        let counter = counters[index]
        return [("data_aborts", counter.dataAborts.load(ordering: .relaxed)),
                ("hvc", counter.hvc.load(ordering: .relaxed)),
                ("sysreg_traps", counter.systemRegisterTraps.load(ordering: .relaxed)),
                ("vtimer_exits", counter.vtimer.load(ordering: .relaxed)),
                ("wfi_wfe", counter.wfi.load(ordering: .relaxed))]
    }

    /// Totals over every vCPU, for the one-line end-of-run summary.
    package func summary() -> String {
        let dataAborts = counters.reduce(0) { $0 + $1.dataAborts.load(ordering: .relaxed) }
        let hvc = counters.reduce(0) { $0 + $1.hvc.load(ordering: .relaxed) }
        let traps = counters.reduce(0) { $0 + $1.systemRegisterTraps.load(ordering: .relaxed) }
        let vtimer = counters.reduce(0) { $0 + $1.vtimer.load(ordering: .relaxed) }
        let wfi = counters.reduce(0) { $0 + $1.wfi.load(ordering: .relaxed) }
        return "data aborts=\(dataAborts) hvc=\(hvc) sysreg traps=\(traps)"
            + " vtimer=\(vtimer) wfi/wfe=\(wfi)"
    }

    /// The per-vCPU breakdown printed when the VMM stops.
    package func perVCpuSummary() -> [String] {
        mutex.withLock {
            slots.enumerated().map { index, slot in
                let counter = counters[index]
                return "vCPU \(index) (MPIDR \(hex(0x8000_0000 | UInt64(index)))):"
                    + " data aborts=\(counter.dataAborts.load(ordering: .relaxed))"
                    + " hvc=\(counter.hvc.load(ordering: .relaxed))"
                    + " sysreg traps=\(counter.systemRegisterTraps.load(ordering: .relaxed))"
                    + " vtimer=\(counter.vtimer.load(ordering: .relaxed))"
                    + " wfi/wfe=\(counter.wfi.load(ordering: .relaxed))"
                    + " exit=\(slot.exitCode)"
                    + " last=\(slot.lastReason) pc=\(hex(slot.lastPC))"
            }
        }
    }
}
