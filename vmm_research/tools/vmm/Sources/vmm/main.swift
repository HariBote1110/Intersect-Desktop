// v2 — a home-made ARM64 VMM that boots a Linux kernel on Hypervisor.framework
// with a PCIe host bridge and a modern virtio-pci block device.
//
// v3 adds a firmware boot mode (`--firmware`): an edk2 build for QEMU virt runs
// from a read/execute mapping at address zero, keeps its variables in a CFI
// flash window emulated over `--vars`, and reads the time from a PL031.
//
// v4 adds SMP: `--cpus <n>` gives the guest n vCPUs, each owned by its own
// thread, and PSCI CPU_ON / CPU_OFF start and stop them. Every vCPU but the
// first waits in an OFF state until the guest asks for it.
//
// v4a adds ACPI: in firmware mode the machine also exposes a QEMU fw_cfg MMIO
// window (QEMU `docs/specs/fw_cfg.rst`) with the ACPI and SMBIOS tables on it,
// and gives the GIC device an MSI frame so that PCI devices can use MSI instead
// of INTx. `--no-acpi` leaves the window out and returns to the V3 DT-only boot.
//
// Clean-room: written from the specifications below. No QEMU / crosvm /
// cloud-hypervisor source was copied, and none is linked.
//
//   - Arm ARM (DDI 0487): ESR_ELx syndrome fields (EC, ISV, SAS, SRT, SF, WnR),
//     PSTATE / SPSR encodings for EL1h, system register encoding (Op0/Op1/CRn/CRm/Op2)
//   - Arm GICv3 architecture specification: distributor and redistributor layout
//   - Arm PSCI specification (DEN 0022) and SMC Calling Convention (DEN 0028)
//   - Arm "Booting a Linux kernel": arm64 Image header (text_offset, image_size, magic)
//   - PCI Local Bus Specification 3.0 and PCI Express Base Specification:
//     ECAM layout, type 0/1 config headers, BAR sizing, interrupt pin swizzle
//   - virtio 1.2 specification: modern virtio-pci transport (4.1) and block
//     device (5.2)
//   - Devicetree Specification v0.4
//   - Apple, Hypervisor.framework headers (hv_vm.h, hv_vcpu.h, hv_gic*.h, hv_vcpu_types.h)
//
// The vCPU is created, run and destroyed on one dedicated thread, as HVF requires.
// With `--cpus n` there are n such threads, one per vCPU.
// The GIC device must be created before any vCPU exists.

import Darwin
import Foundation
import Hypervisor
import VMMCore
import SecantNAT

// MARK: - Machine layout (guest physical addresses)

private let ramBase: UInt64 = 0x4000_0000
private let gicDistributorBase: UInt64 = 0x0800_0000
private let gicRedistributorBase: UInt64 = 0x0a00_0000
/// Largest redistributor region the design allows: 0x0A00_0000..0x0C00_0000.
private let gicRedistributorMaximumSize: UInt64 = 0x0200_0000
private let uartBase: UInt64 = 0x0900_0000
private let uartSize: UInt64 = 0x1000
private let uartSPI: UInt32 = 1

// V3 firmware boot. Bank 0 of the flash holds the code FD and is mapped at
// address zero; bank 1, the variable store, is emulated over the --vars file.
private let flashBase: UInt64 = 0
private let flashBankSize: UInt64 = 0x0400_0000
private let rtcBase: UInt64 = 0x0901_0000
private let rtcSize: UInt64 = 0x1000
private let rtcSPI: UInt32 = 2
/// The firmware looks for the device tree at the start of RAM and keeps its SEC
/// stack at RAM + 0x7C000, so the blob has to stay below that.
private let firmwareDTBLimit: UInt64 = 0x7_C000

// V4a. The fw_cfg MMIO window sits between the RTC and the UART; the GICv2m
// style MSI frame sits just above the distributor. The MSI INTIDs (80...143)
// must not collide with the wired SPIs (PL011 33, PL031 34, INTx 35...38).
private let fwCfgBase: UInt64 = 0x0902_0000
private let fwCfgSize: UInt64 = 0x18
private let msiFrameBase: UInt64 = 0x0802_0000
private let msiINTIDBase: UInt32 = 80
private let msiINTIDCount: UInt32 = 64

// PCIe. The ECAM window is one 1 MiB configuration space per bus.
private let pcieECAMBase: UInt64 = 0x3f00_0000
private let pcieECAMSize: UInt64 = 0x0100_0000
private let pcieBusCount = 16
private let pcieMMIOBase: UInt64 = 0x1000_0000
private let pcieMMIOSize: UInt64 = 0x2f00_0000
/// First SPI number used for INTx (INTID 35 for slot 0 pin A).
private let pcieINTxSPIBase: UInt32 = 3
/// V4d integration aid. When the environment variable `VMM_TRACE_XHCI` is set,
/// every access to the xHCI controller's 16 KiB BAR is logged. The BAR address
/// is not configured here: the guest assigns it, so the address is captured
/// from the guest's write to the slot 3 BAR register (see `traceXHCIConfigWrite`).
/// Both Linux's `xhci-hcd` and edk2's `XhciDxe` drive the controller through
/// this window, so one window is enough to watch either guest.
nonisolated(unsafe) private var xhciTraceBase: UInt64?
/// Set once from the environment so the hot MMIO path only reads a `Bool`.
nonisolated(unsafe) private var xhciTraceEnabled = false

private let kernelLoadOffset: UInt64 = 0x20_0000
private let initrdAlignment: UInt64 = 0x20_0000
private let dtbRegionSize: UInt64 = 0x20_0000

private let initialCPSR: UInt64 = 0x3c5  // EL1h, D/A/I/F masked
private let maximumIdleNanos: UInt64 = 10_000_000  // 10 ms cap for WFI/WFE

/// Policy cap on `--cpus`, from the design note: Windows 11 wants two or more,
/// and eight is the most that is worth running. The start-up check takes the
/// smaller of this, the hypervisor's own maximum and the number of
/// redistributors that fit the reserved window, so a smaller GIC lowers it.
private let maximumVCpuCount = 8

// MARK: - Diagnostics

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("ERROR: " + message + "\n").utf8))
    restoreTerminal()
    exit(1)
}

private func hex(_ value: UInt64) -> String {
    String(format: "0x%llx", value)
}

private func hex32(_ value: UInt32) -> String {
    String(format: "0x%08x", value)
}

/// Decodes a guest write to the xHCI controller's BAR register.
///
/// The controller is PCI slot 3, function 0, BAR 0, so its BAR register is at
/// ECAM bus 0 / device 3 / function 0 offset 0x10: `pcieECAMBase + (3 << 15) + 0x10`.
/// A write that covers the whole dword carries the new base address; the size
/// probe (`0xFFFF_FFFF`) has no address and is ignored.
private func xhciBARAddress(from value: UInt64) -> UInt64? {
    let address = value & 0xFFFF_FFF0
    return address == 0 || address == 0xFFFF_FFF0 ? nil : address
}

private func check(_ name: String, _ result: hv_return_t) {
    guard result == 0 else {
        fail("\(name) failed with \(hex32(UInt32(bitPattern: result)))")
    }
}

private func alignUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
    precondition(alignment != 0)
    return (value &+ (alignment &- 1)) & ~(alignment &- 1)
}

// MARK: - Monitor timebase

/// CNTVCT_EL0 counts in mach absolute time units (hv_vcpu.h documents
/// `CNTVCT_EL0 = mach_absolute_time() - vtimer_offset`), so the monitor
/// frequency follows the host timebase.
private let timebaseNumer: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.numer == 0 ? 1 : info.numer
}()

private let timebaseDenom: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.denom == 0 ? 1 : info.denom
}()

private func ticksToNanos(_ ticks: UInt64) -> UInt64 {
    let product = Double(ticks) * Double(timebaseNumer)
    return UInt64(product / Double(timebaseDenom))
}

private func nanosToTicks(_ nanos: UInt64) -> UInt64 {
    let product = Double(nanos) * Double(timebaseDenom)
    return UInt64(product / Double(timebaseNumer))
}

private func monotonicNanos() -> UInt64 {
    var spec = timespec()
    clock_gettime(CLOCK_MONOTONIC, &spec)
    return UInt64(spec.tv_sec) * 1_000_000_000 &+ UInt64(spec.tv_nsec)
}

// MARK: - Terminal handling

nonisolated(unsafe) private var savedTermios = termios()
nonisolated(unsafe) private var termiosIsRaw = false
nonisolated(unsafe) private var signalReceived: Int32 = 0

private func restoreTerminal() {
    guard termiosIsRaw else { return }
    termiosIsRaw = false
    var attributes = savedTermios
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &attributes)
}

private func makeTerminalRaw() {
    guard isatty(STDIN_FILENO) != 0 else { return }
    var current = termios()
    guard tcgetattr(STDIN_FILENO, &current) == 0 else { return }
    savedTermios = current
    var raw = current
    cfmakeraw(&raw)
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { return }
    termiosIsRaw = true
}

// MARK: - Shared control block

private final class Mutex: @unchecked Sendable {
    fileprivate var raw = pthread_mutex_t()

    init() {
        pthread_mutex_init(&raw, nil)
    }

    deinit {
        pthread_mutex_destroy(&raw)
    }

    func withLock<T>(_ body: () -> T) -> T {
        pthread_mutex_lock(&raw)
        defer { pthread_mutex_unlock(&raw) }
        return body()
    }
}

/// A condition variable paired with the `Mutex` it is waited on. Used to park
/// vCPUs that PSCI has turned off, and to wake them when CPU_ON arrives.
private final class Condition: @unchecked Sendable {
    private var raw = pthread_cond_t()

    init() {
        pthread_cond_init(&raw, nil)
    }

    deinit {
        pthread_cond_destroy(&raw)
    }

    /// Waits on `mutex`, which the caller holds. Spurious wake-ups are handled
    /// by the waiters' loops, so no timed wait is needed.
    func wait(_ mutex: Mutex) {
        pthread_cond_wait(&raw, &mutex.raw)
    }

    func broadcast() {
        pthread_cond_broadcast(&raw)
    }
}

/// Per-address MMIO access counts, collected only when `--trace-mmio-stats` is
/// given. One entry per guest physical address keeps the table small: the guest
/// only exposes a handful of registers.
private final class MMIOStatistics: @unchecked Sendable {
    struct Entry {
        var reads = 0
        var writes = 0
        var total: Int { reads + writes }
    }

    private let mutex = Mutex()
    private var entries: [UInt64: Entry] = [:]
    private var enabled = false

    var isEnabled: Bool { mutex.withLock { enabled } }

    func enable() { mutex.withLock { enabled = true } }

    func record(_ address: UInt64, isWrite: Bool) {
        mutex.withLock {
            guard enabled else { return }
            var entry = entries[address] ?? Entry()
            if isWrite { entry.writes += 1 } else { entry.reads += 1 }
            entries[address] = entry
        }
    }

    /// The most frequently accessed addresses, highest count first.
    func top(_ limit: Int) -> [(address: UInt64, entry: Entry)] {
        mutex.withLock {
            entries.sorted { first, second in
                if first.value.total != second.value.total { return first.value.total > second.value.total }
                return first.key < second.key
            }
            .prefix(limit)
            .map { (address: $0.key, entry: $0.value) }
        }
    }

    func totalAccesses() -> Int {
        mutex.withLock { entries.values.reduce(0) { $0 + $1.total } }
    }

    func distinctAddresses() -> Int {
        mutex.withLock { entries.count }
    }

    /// V4e: drops every counter at a warm-reset boundary, so the end-of-run
    /// summary describes the boot that is running, not the sum of all of them.
    func clear() {
        mutex.withLock { entries.removeAll(keepingCapacity: true) }
    }
}

/// Where a vCPU is in the PSCI state machine: parked until CPU_ON, asked to
/// start but not yet running, or running.
private enum VCpuPhase {
    case off
    case onPending
    case on
}

/// Why an OFF vCPU stopped waiting: the machine starts it, stops, or begins a
/// warm reset and needs it at the barrier.
private enum ParkOutcome {
    case start(entry: UInt64, context: UInt64)
    case reset
    case exit
}

/// State shared between the orchestrator, the stdin thread and the vCPU threads.
private final class Control: @unchecked Sendable {
    private let mutex = Mutex()
    private let condition = Condition()

    /// Everything known about one vCPU. Guarded by `mutex`.
    fileprivate struct Slot {
        var id: hv_vcpu_t?
        var phase: VCpuPhase = .off
        var startPC: UInt64 = 0
        var context: UInt64 = 0
        var dataAborts = 0
        var hvc = 0
        var systemRegisterTraps = 0
        var vtimer = 0
        var wfi = 0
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

    private var slots = [Slot()]
    /// V4f: per vCPU, true while the vCPU waits in PSCI for CPU_ON (or for the
    /// CPU_OFF restart). Such a vCPU never reaches the top of its run loop, so a
    /// state dump reads this flag instead of waiting for a report. Guarded by
    /// `mutex`, which the waiter holds except while it sleeps on `condition`.
    private var waitingForStart = [false]
    private var exitRequested = false
    private var inputPending = false
    private var exitCode: Int32 = 0
    /// V4e: a warm reset is being coordinated. Set by `requestReset()`, cleared
    /// by `finishReset()` once the machine has been put back.
    private var resetRequested = false
    /// Which vCPUs have reached the barrier of the reset in progress, and which
    /// have stopped for good. The decisions live in `ResetBarrier`, so the
    /// barrier's outcome (waiting, satisfied, or failed because a vCPU is gone)
    /// is a tested value rather than a loop that happens not to hang.
    private var resetBarrier = ResetBarrier(vcpuCount: 1)
    /// Bumped by every `requestReset()`. A barrier belongs to one epoch, so a
    /// reset asked for while a vCPU is still leaving the previous barrier gets
    /// its own count of arrivals instead of reusing the old one.
    private var resetEpoch = 0

    private var loggedVTimer = false
    private var loggedUnknownMMIO = false
    private var loggedSystemRegister = false
    private var loggedCodeWrite = false

    var cpuCount: Int {
        mutex.withLock { slots.count }
    }

    /// Sizes the per-vCPU table. Called once, before any vCPU thread exists.
    func configure(cpuCount: Int) {
        mutex.withLock {
            precondition(cpuCount >= 1)
            slots = (0 ..< cpuCount).map { _ in Slot() }
            waitingForStart = Array(repeating: false, count: cpuCount)
            resetBarrier = ResetBarrier(vcpuCount: cpuCount)
        }
    }

    var shouldExit: Bool {
        mutex.withLock { exitRequested }
    }

    func requestExit() {
        mutex.withLock {
            exitRequested = true
            condition.broadcast()
        }
    }

    func setVCpu(_ index: Int, id: hv_vcpu_t) {
        mutex.withLock { slots[index].id = id }
    }

    /// Ask every running vCPU to leave hv_vcpu_run as soon as possible. vCPUs
    /// that are still OFF are woken so that their threads can return too.
    func kickAllVCpus() {
        let ids = mutex.withLock { slots.compactMap(\.id) }
        condition.broadcast()
        guard !ids.isEmpty else { return }
        var list = ids
        _ = hv_vcpus_exit(&list, UInt32(list.count))
    }

    // MARK: PSCI state

    /// Asks vCPU `index` to start at `entry` with `context` in x0. Returns
    /// false when the vCPU is already on (or on its way on).
    func requestStart(index: Int, entry: UInt64, context: UInt64) -> Bool {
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
    func waitForStart(_ index: Int) -> ParkOutcome {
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
    func isWaitingForStart(_ index: Int) -> Bool {
        mutex.withLock { waitingForStart[index] }
    }

    /// True while a warm reset is being coordinated. A vCPU that sees it must
    /// leave `hv_vcpu_run` and go to the barrier instead of re-entering the
    /// guest, so that no vCPU is running while the machine is put back.
    var isResetRequested: Bool {
        mutex.withLock { resetRequested }
    }

    /// Called by the vCPU that took PSCI SYSTEM_RESET. Every thread is woken so
    /// that the parked ones return to the barrier as well. Returns false when a
    /// reset is already in progress or the machine is stopping, in which case
    /// the caller has nothing left to do but leave.
    @discardableResult
    func requestReset() -> Bool {
        let accepted = mutex.withLock { () -> Bool in
            guard !exitRequested, !resetRequested else { return false }
            resetRequested = true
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
    var resetBarrierOutcome: ResetBarrierOutcome {
        mutex.withLock { resetBarrier.outcome }
    }

    /// Records that vCPU `index` stopped for good. A reset barrier that was
    /// waiting for it can never be met, so the orchestrator stops the machine
    /// as a failure instead of polling for a thread that is gone.
    func noteVCpuFailure(_ index: Int) {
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
    func awaitResetBarrier(_ index: Int) -> Bool {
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
    func resetPhases() {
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
    func finishReset() {
        mutex.withLock {
            resetRequested = false
            resetBarrier.beginReset()
            condition.broadcast()
        }
    }

    func markRunning(_ index: Int) {
        mutex.withLock { slots[index].phase = .on }
    }

    /// PSCI CPU_OFF: the vCPU stops running and waits for the next CPU_ON.
    func markOff(_ index: Int) {
        mutex.withLock {
            slots[index].phase = .off
            slots[index].startPC = 0
            slots[index].context = 0
        }
    }

    /// ON = 0, OFF = 1, ON_PENDING = 2 (DEN 0022 AFFINITY_INFO return values).
    func phaseCode(_ index: Int) -> UInt64 {
        mutex.withLock {
            switch slots[index].phase {
            case .on: return 0
            case .off: return 1
            case .onPending: return 2
            }
        }
    }

    func noteInput() {
        mutex.withLock { inputPending = true }
    }

    func consumeInputPending() -> Bool {
        mutex.withLock {
            let pending = inputPending
            inputPending = false
            return pending
        }
    }

    func firstVTimerExit() -> Bool {
        mutex.withLock {
            if loggedVTimer { return false }
            loggedVTimer = true
            return true
        }
    }

    func firstUnknownMMIO() -> Bool {
        mutex.withLock {
            if loggedUnknownMMIO { return false }
            loggedUnknownMMIO = true
            return true
        }
    }

    func firstSystemRegisterTrap() -> Bool {
        mutex.withLock {
            if loggedSystemRegister { return false }
            loggedSystemRegister = true
            return true
        }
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
    func notePerformanceMonitorRegister(_ register: VirtualPMURegister,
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
    func performanceMonitorSummary() -> String? {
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
    func firstCodeWrite() -> Bool {
        mutex.withLock {
            if loggedCodeWrite { return false }
            loggedCodeWrite = true
            return true
        }
    }

    /// Records the exit code of one vCPU. The first non-zero code wins, so a
    /// clean SYSTEM_RESET from another vCPU cannot hide a failure.
    func recordExit(index: Int, code: Int32) {
        mutex.withLock {
            slots[index].exitCode = code
            if code != 0, exitCode == 0 { exitCode = code }
        }
    }

    func setExitCode(_ code: Int32) {
        mutex.withLock {
            if code != 0, exitCode == 0 { exitCode = code }
        }
    }

    func currentExitCode() -> Int32 {
        mutex.withLock { exitCode }
    }

    func noteLastExit(index: Int, reason: String, pc: UInt64, esr: UInt64,
                      far: UInt64, ipa: UInt64) {
        mutex.withLock {
            slots[index].lastReason = reason
            slots[index].lastPC = pc
            slots[index].lastESR = esr
            slots[index].lastFAR = far
            slots[index].lastIPA = ipa
        }
    }

    func countDataAbort(_ index: Int) { mutex.withLock { slots[index].dataAborts += 1 } }
    func countHVC(_ index: Int) { mutex.withLock { slots[index].hvc += 1 } }
    func countSystemRegisterTrap(_ index: Int) { mutex.withLock { slots[index].systemRegisterTraps += 1 } }
    func countVTimer(_ index: Int) { mutex.withLock { slots[index].vtimer += 1 } }
    func countWFI(_ index: Int) { mutex.withLock { slots[index].wfi += 1 } }

    /// This vCPU's exit counters, for a state dump.
    func exitCounts(_ index: Int) -> [(name: String, value: Int)] {
        mutex.withLock {
            let slot = slots[index]
            return [("data_aborts", slot.dataAborts), ("hvc", slot.hvc),
                    ("sysreg_traps", slot.systemRegisterTraps), ("vtimer_exits", slot.vtimer),
                    ("wfi_wfe", slot.wfi)]
        }
    }

    /// Totals over every vCPU, for the one-line end-of-run summary.
    func summary() -> String {
        mutex.withLock {
            let dataAborts = slots.reduce(0) { $0 + $1.dataAborts }
            let hvc = slots.reduce(0) { $0 + $1.hvc }
            let traps = slots.reduce(0) { $0 + $1.systemRegisterTraps }
            let vtimer = slots.reduce(0) { $0 + $1.vtimer }
            let wfi = slots.reduce(0) { $0 + $1.wfi }
            return "data aborts=\(dataAborts) hvc=\(hvc) sysreg traps=\(traps)"
                + " vtimer=\(vtimer) wfi/wfe=\(wfi)"
        }
    }

    /// The per-vCPU breakdown printed when the VMM stops.
    func perVCpuSummary() -> [String] {
        mutex.withLock {
            slots.enumerated().map { index, slot in
                "vCPU \(index) (MPIDR \(hex(0x8000_0000 | UInt64(index)))):"
                    + " data aborts=\(slot.dataAborts) hvc=\(slot.hvc)"
                    + " sysreg traps=\(slot.systemRegisterTraps) vtimer=\(slot.vtimer)"
                    + " wfi/wfe=\(slot.wfi) exit=\(slot.exitCode)"
                    + " last=\(slot.lastReason) pc=\(hex(slot.lastPC))"
            }
        }
    }
}

private let control = Control()
private let mmioStatistics = MMIOStatistics()

/// Serialises the whole data-abort path: the device models are not reentrant
/// and, with more than one vCPU, two threads can fault on the same device.
private let dataAbortLock = Mutex()

// MARK: - Thread helper

private final class ThreadBox: @unchecked Sendable {
    let body: @Sendable () -> Void

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }
}

private func startThread(_ body: @escaping @Sendable () -> Void) -> pthread_t {
    let box = Unmanaged.passRetained(ThreadBox(body))
    var thread: pthread_t?
    let result = pthread_create(&thread, nil, { rawPointer in
        let box = Unmanaged<ThreadBox>.fromOpaque(rawPointer).takeRetainedValue()
        box.body()
        return nil
    }, box.toOpaque())
    guard result == 0, let thread else {
        if result != 0 { box.release() }
        fail("pthread_create failed with errno \(result)")
    }
    return thread
}

// MARK: - Command line

private struct Options {
    var kernelPath: String?
    var initrdPath: String?
    var append: String = "console=ttyAMA0 earlycon=pl011,0x9000000"
    /// Guest RAM in MiB. 4 GiB is the smallest machine Windows 11 will install
    /// on; Linux and edk2 boot fine with less, so `--memory-mib` still lowers it.
    var memoryMiB: UInt64 = 4096
    var diskPath: String?
    var diskReadOnly = false
    var traceMMIOStats = false
    var firmwarePath: String?
    var varsPath: String?
    var appendGiven = false
    var cpuCount = 1
    /// `--no-acpi`: firmware mode without fw_cfg, ACPI or the MSI frame (V3).
    var noACPI = false
    /// `--no-reboot`: a PSCI SYSTEM_RESET stops the VMM instead of rebooting
    /// the machine in place (V4e).
    var noReboot = false
    /// `--trace-fw-cfg`: log every fw_cfg select, data access and DMA request.
    var traceFwCfg = false
    /// `--screenshot <path.png>`: write the ramfb frame here at exit and on SIGUSR1.
    var screenshotPath: String?
    /// `--nvme <file>`: expose the file as an NVMe namespace in PCI slot 2.
    var nvmePath: String?
    /// `--nvme-readonly`: open the NVMe backing file read only.
    var nvmeReadOnly = false
    /// `--usb-cdrom <iso>`: expose the image as a USB mass storage CD-ROM.
    var usbCDROMPath: String?
    /// `--usb-input`: attach a USB keyboard and an absolute pointer tablet.
    var usbInput = false
    /// `--control-fifo <path>`: a FIFO that takes one control command per line
    /// (key combinations, typed text, pointer moves and clicks). Needs `--usb-input`.
    var controlFIFOPath: String?
    /// `--usb-net`: attach a USB CDC-NCM network adapter, NATed by SecantNAT.
    var usbNet = false
    /// `--state-dump-dir <dir>`: where SIGUSR2 writes the vCPU state dumps.
    var stateDumpDirectory: String?
    /// `--window`: show the guest display in a window on the main thread, with
    /// the keyboard and mouse passed to the guest (needs --firmware).
    var window = false
    /// `--virtio-gpu [WxH]`: attach a virtio-gpu 2D device on PCI slot 4, with this
    /// preferred size (default 1920x1080).
    var virtioGPUSize: (width: UInt32, height: UInt32)?
    /// `--display-size WxH`: the initial ramfb frame size, handed to the firmware
    /// through fw_cfg (`opt/org.secant/ramfb-resolution`).
    var displaySize: (width: UInt32, height: UInt32)?
    /// `--gpu-boot-framebuffer`: BAR 0 of the virtio-gpu function is a 16 MiB boot
    /// framebuffer that the firmware configures through fw_cfg; needs --virtio-gpu.
    var gpuBootFramebuffer = false
    /// `--clipboard`: a virtio console on PCI slot 6 whose port shares the text
    /// clipboard with a guest agent. `VMM_CLIPBOARD_PASTEBOARD` names the pasteboard.
    var clipboard = false
    /// `--share <dir>`: share this host directory with the guest as the virtio-fs
    /// tag `share`, on PCI slot 5.
    var sharePath: String?
    /// `--share-readonly`: every write to the share fails with EROFS.
    var shareReadOnly = false
    /// `--boot-menu-wait-ms <n>`: firmware boot-menu wait in milliseconds
    /// (default 0, boot at once); 5000 gives time to press Esc for the setup.
    var bootMenuWaitMs: UInt16 = BootMenuWait.defaultMilliseconds
}

private func printUsage() {
    let text = """
    usage: v2 --kernel <Image> [--initrd <file>] [--append <bootargs>] [--memory-mib <n>]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--cpus <n>]
              [--no-reboot]
           v2 --firmware <code.fd> --vars <file> [--memory-mib <n>] [--no-acpi]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats] [--trace-fw-cfg]
              [--cpus <n>] [--screenshot <path.png>] [--nvme <file>] [--nvme-readonly]
              [--usb-cdrom <iso>] [--usb-input] [--usb-net] [--control-fifo <path>]
              [--window] [--virtio-gpu [<WxH>]] [--clipboard] [--share <dir>]
              [--share-readonly] [--display-size <WxH>] [--no-reboot]
              [--boot-menu-wait-ms <n>]

      --kernel <Image>     uncompressed arm64 Linux Image (boot protocol header)
      --initrd <file>      initramfs / initrd archive (optional)
      --append <bootargs>  kernel command line (default: console=ttyAMA0 earlycon=pl011,0x9000000)
      --firmware <code.fd> boot an edk2 build (QEMU virt) from a read/execute mapping at 0
      --vars <file>        UEFI variable store for --firmware; created as 768 KiB of 0xFF
                           when it does not exist (required with --firmware)
      --memory-mib <n>     guest RAM in MiB (default: 4096, the Windows 11 minimum;
                           Linux and edk2 also boot with less)
      --disk <file>        raw disk image exposed as a virtio-blk device (/dev/vda)
      --disk-readonly      open the disk image read only (sets VIRTIO_BLK_F_RO)
      --cpus <n>           number of vCPUs, 1...8 (default: 1); CPU_ON brings up the rest
      --no-acpi            firmware mode without fw_cfg, ACPI tables or the MSI frame,
                           i.e. the V3 device-tree only boot
      --no-reboot          stop the VMM when the guest asks for PSCI SYSTEM_RESET,
                           instead of resetting the machine and booting again
      --screenshot <path>  write the ramfb frame as a PNG to this path when the VMM
                           stops and whenever SIGUSR1 arrives (firmware mode)
      --state-dump-dir <dir>
                           on SIGUSR2, write every vCPU's registers and GIC state to
                           <dir>/state-NNN.txt; with an empty file named
                           park-and-dump-ram in <dir>, also park the vCPUs and write
                           guest RAM to <dir>/ram-NNN.bin
      --nvme <file>        raw image exposed as an NVMe namespace (/dev/nvme0n1) in
                           PCI slot 2, MSI-X with an INTx fallback
      --nvme-readonly      open the NVMe image read only
      --usb-cdrom <iso>    expose a read only ISO image as a USB CD-ROM
                           (/dev/sr0) on PCI slot 3, MSI-X with an INTx fallback
                           (DT boots, which publish no MSI frame, use INTx)
      --usb-input          attach a USB boot keyboard and an absolute pointer
                           tablet to the same xHCI controller (terminal input
                           feeds the keyboard)
      --control-fifo <path>
                           read control commands from this FIFO, created with mkfifo
                           when missing, one per line: key <combo> (e.g. alt+tab,
                           ctrl+alt+delete), type <text>, move <x> <y>, click [left|right]
                           [<x> <y>], dblclick [<x> <y>], hold <ms>; needs --usb-input
      --usb-net            attach a USB CDC-NCM network adapter (MAC 52:54:00:12:34:56)
                           to the same xHCI controller; SecantNAT gives the guest a
                           user-mode NAT on 10.0.2.0/24 (gateway 10.0.2.2, DNS 10.0.2.3)
      --window             show the guest display in a window (firmware mode); the
                           keyboard and mouse go to the guest when --usb-input is
                           given; closing the window, or Cmd+Q, stops the VMM
      --virtio-gpu [<WxH>] attach a virtio-gpu 2D device on PCI slot 4 with this preferred
                           display size (default 1920x1080, each side 1...16384); the
                           screenshots then show its scanout instead of ramfb
      --display-size <WxH> the only frame size ramfb offers (firmware mode): width 320...7680
                           and a multiple of 8, height 240...4320; the firmware starts at it
      --gpu-boot-framebuffer  with --virtio-gpu: BAR 0 of the virtio-gpu function is the boot
                           framebuffer the firmware sets up (fw_cfg opt/org.secant/gpu-fb), shown
                           until the guest's virtio-gpu driver sets a scanout
      --clipboard          share the text clipboard with a guest agent through a virtio
                           console on PCI slot 6 (port org.secant.clipboard); the
                           VMM_CLIPBOARD_PASTEBOARD environment variable names a
                           private pasteboard instead of the general one
      --share <dir>        share a host directory with the guest as a virtio-fs device
                           (tag "share", PCI slot 5); the guest mounts it with the
                           virtio-fs driver and WinFsp (Windows) or the FUSE client (Linux)
      --share-readonly     refuse every write to the share with EROFS
      --trace-fw-cfg       log every fw_cfg select, data access and DMA request with
                           the completion word the device wrote back
      --trace-mmio-stats   count MMIO accesses per guest physical address and
                           print the ten busiest when the VMM stops
      --boot-menu-wait-ms <n>
                           firmware boot-menu wait in milliseconds (firmware mode
                           with ACPI; ignored with --no-acpi, which has no
                           fw_cfg and keeps the 5 s wait; default: 0, boot at
                           once); e.g. 5000 to give time to press Esc for the
                           firmware setup
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Parses `WxH` for `--virtio-gpu`. Each side is 1...16384 and the frame may take at
/// most 256 MiB, the limit the device applies to one resource.
private func parseVirtioGPUSize(_ text: String) -> (width: UInt32, height: UInt32)? {
    let parts = text.split(separator: "x", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let width = UInt32(parts[0]), let height = UInt32(parts[1]),
          (1...16_384).contains(width), (1...16_384).contains(height),
          UInt64(width) * UInt64(height) * 4 <= 256 << 20 else {
        return nil
    }
    return (width: width, height: height)
}

private func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        func value() -> String {
            guard !arguments.isEmpty else {
                printUsage()
                exit(2)
            }
            return arguments.removeFirst()
        }
        switch argument {
        case "--kernel":
            options.kernelPath = value()
        case "--initrd":
            options.initrdPath = value()
        case "--append":
            options.append = value()
            options.appendGiven = true
        case "--firmware":
            options.firmwarePath = value()
        case "--vars":
            options.varsPath = value()
        case "--memory-mib":
            let text = value()
            guard let size = UInt64(text), size >= 16 else {
                printUsage()
                exit(2)
            }
            options.memoryMiB = size
        case "--cpus":
            let text = value()
            guard let count = Int(text), count >= 1, count <= maximumVCpuCount else {
                FileHandle.standardError.write(Data(("ERROR: --cpus expects 1...\(maximumVCpuCount),"
                    + " got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.cpuCount = count
        case "--disk":
            options.diskPath = value()
        case "--disk-readonly":
            options.diskReadOnly = true
        case "--no-acpi":
            options.noACPI = true
        case "--no-reboot":
            options.noReboot = true
        case "--screenshot":
            options.screenshotPath = value()
        case "--state-dump-dir":
            options.stateDumpDirectory = value()
        case "--nvme":
            options.nvmePath = value()
        case "--nvme-readonly":
            options.nvmeReadOnly = true
        case "--usb-cdrom":
            options.usbCDROMPath = value()
        case "--usb-input":
            options.usbInput = true
        case "--control-fifo":
            options.controlFIFOPath = value()
        case "--usb-net":
            options.usbNet = true
        case "--window":
            options.window = true
        case "--virtio-gpu":
            var size: (width: UInt32, height: UInt32) = (1920, 1080)
            if let next = arguments.first, !next.hasPrefix("--") {
                arguments.removeFirst()
                guard let parsed = parseVirtioGPUSize(next) else {
                    FileHandle.standardError.write(Data(("ERROR: --virtio-gpu expects WxH with each side"
                        + " 1...16384, got \(next)\n").utf8))
                    printUsage()
                    exit(2)
                }
                size = parsed
            }
            options.virtioGPUSize = size
        case "--gpu-boot-framebuffer":
            options.gpuBootFramebuffer = true
        case "--display-size":
            let text = value()
            guard let size = RamFBDisplaySize.parse(text) else {
                FileHandle.standardError.write(Data(("ERROR: --display-size expects WxH with width"
                    + " 320...7680 (a multiple of 8) and height 240...4320, got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.displaySize = size
        case "--clipboard":
            options.clipboard = true
        case "--share":
            options.sharePath = value()
        case "--share-readonly":
            options.shareReadOnly = true
        case "--trace-fw-cfg":
            options.traceFwCfg = true
        case "--trace-mmio-stats":
            options.traceMMIOStats = true
        case "--boot-menu-wait-ms":
            let text = value()
            guard let milliseconds = BootMenuWait.parse(text) else {
                FileHandle.standardError.write(Data(("ERROR: --boot-menu-wait-ms expects"
                    + " 0...65535 milliseconds, got \(text)\n").utf8))
                printUsage()
                exit(2)
            }
            options.bootMenuWaitMs = milliseconds
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            FileHandle.standardError.write(Data(("ERROR: unknown argument \(argument)\n").utf8))
            printUsage()
            exit(2)
        }
    }
    if options.gpuBootFramebuffer && options.virtioGPUSize == nil {
        FileHandle.standardError.write(Data(("ERROR: --gpu-boot-framebuffer needs --virtio-gpu\n").utf8))
        printUsage()
        exit(2)
    }
    return options
}

// MARK: - Reading files

private func readFile(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else {
        fail("cannot read \(path)")
    }
    return data
}

private func littleEndianU32(_ data: Data, _ offset: Int) -> UInt32 {
    var value: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 4))
    }
    return UInt32(littleEndian: value)
}

private func littleEndianU64(_ data: Data, _ offset: Int) -> UInt64 {
    var value: UInt64 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 8))
    }
    return UInt64(littleEndian: value)
}

/// What the arm64 Linux boot protocol guarantees in the Image header.
private struct ImageHeader {
    var textOffset: UInt64
    var imageSize: UInt64
    var flags: UInt64
}

private func inspectImageHeader(_ data: Data) -> ImageHeader {
    guard data.count >= 64 else {
        fail("kernel image is only \(data.count) bytes; an arm64 Image header needs 64")
    }
    let magic = littleEndianU32(data, 56)
    // "ARMd" stored little endian, i.e. bytes 'A' 'R' 'M' 0x64.
    guard magic == 0x644d_5241 else {
        fail("bad arm64 Image magic \(hex32(magic)) at offset 56 (expected 0x644d5241 \"ARMd\")")
    }
    let header = ImageHeader(textOffset: littleEndianU64(data, 8),
                             imageSize: littleEndianU64(data, 16),
                             flags: littleEndianU64(data, 48))
    guard header.imageSize > 0 else {
        fail("arm64 Image header reports image_size 0")
    }
    guard header.imageSize <= UInt64(data.count) else {
        fail("arm64 Image header reports image_size \(header.imageSize) but the file is \(data.count) bytes")
    }
    return header
}

// MARK: - Firmware boot support

/// Size of the UEFI variable store the firmware expects: three 256 KiB blocks
/// (the variable store, the fault tolerant write area and its spare).
private let variableStoreSize: UInt64 = 0x000C_0000

nonisolated(unsafe) private var firmwareBootMode = false
/// True when the machine presents fw_cfg, the ACPI/SMBIOS tables and the MSI
/// frame, i.e. firmware mode without `--no-acpi`. Used by the diagnostics that
/// classify a stray guest physical address.
nonisolated(unsafe) private var fwCfgBootMode = false
/// Size of the GIC MSI region as HVF reports it, for the data-abort diagnostics.
nonisolated(unsafe) private var msiRegionSizeValue: UInt64 = 0

/// V4e: whether a PSCI SYSTEM_RESET reboots the machine in place. `--no-reboot`
/// turns that off and keeps the V3 behaviour, where the reset ends the VMM (CI
/// relies on it to tell "the guest asked for a reset" from "the guest crashed").
nonisolated(unsafe) private var rebootOnReset = true

/// `--trace-fw-cfg`: log every fw_cfg select, data access, DMA request and the
/// completion word the device wrote back. Off by default; it is the only way to
/// see what the firmware asked for when a boot stalls at a fw_cfg access.
nonisolated(unsafe) private var fwCfgTrace = false

/// Offsets of the fw_cfg registers the trace decodes (QEMU `docs/specs/fw_cfg.rst`).
private enum FwCfgRegister {
    static let data: UInt64 = 0x00
    static let selector: UInt64 = 0x08
    static let dmaAddress: UInt64 = 0x10
    static let dmaAddressLower: UInt64 = 0x14
}

/// Guest physical address of the DMA access structure the last store described,
/// so the trace can read back the completion word after the model has run.
nonisolated(unsafe) private var lastDMATraceAddress: UInt64 = 0

/// Logs one fw_cfg register write, decoding the selector and the DMA structure
/// when the write is one of those. Only called with `--trace-fw-cfg`.
private func traceFwCfgWrite(offset: UInt64, size: Int, value: UInt64, memory: GuestMemory) {
    switch offset {
    case FwCfgRegister.selector where size == 2:
        print("[v2] fw_cfg select \(hex(UInt64(UInt16(truncatingIfNeeded: value).byteSwapped)))")

    case FwCfgRegister.data:
        print("[v2] fw_cfg data write size=\(size) value=\(hex(value)) (ignored)")

    default:
        if offset != FwCfgRegister.dmaAddress && offset != FwCfgRegister.dmaAddressLower {
            print("[v2] fw_cfg write +\(hex(offset)) size=\(size) value=\(hex(value))")
            return
        }
        // The address register is big endian, and the low half alone only
        // executes when the upper half was already written.
        let address: UInt64?
        if offset == FwCfgRegister.dmaAddress, size == 8 {
            address = value.byteSwapped
        } else if offset == FwCfgRegister.dmaAddressLower, size == 4 {
            let lower = UInt64(UInt32(truncatingIfNeeded: value).byteSwapped)
            address = lastDMATraceAddress & ~0xFFFF_FFFF | lower
        } else {
            lastDMATraceAddress = UInt64(UInt32(truncatingIfNeeded: value).byteSwapped) << 32
            print("[v2] fw_cfg dma address upper half \(hex(lastDMATraceAddress))")
            return
        }
        guard let address, let access = memory.pointer(at: address, length: 16) else {
            print("[v2] fw_cfg dma at \(hex(lastDMATraceAddress)): structure is outside guest RAM")
            return
        }
        lastDMATraceAddress = address
        let control = UInt32(bigEndian: access.loadUnaligned(as: UInt32.self))
        let length = UInt32(bigEndian: access.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        let target = UInt64(bigEndian: access.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        var operations: [String] = []
        if control & 0x08 != 0 { operations.append("select \(hex(UInt64(control >> 16)))") }
        if control & 0x02 != 0 { operations.append("read") }
        if control & 0x04 != 0 { operations.append("skip") }
        if control & 0x10 != 0 { operations.append("write") }
        if control & 0x01 != 0 { operations.append("error") }
        print("[v2] fw_cfg dma at \(hex(address)): \(operations.joined(separator: "+"))"
              + " length=\(length) target=\(hex(target))")
    }
}

/// Logs the completion word the model wrote back into the DMA access structure,
/// plus the first bytes of a file directory transfer.
private func traceFwCfgCompletion(address: UInt64, memory: GuestMemory) {
    guard address != 0, let access = memory.pointer(at: address, length: 16) else { return }
    let control = UInt32(bigEndian: access.loadUnaligned(as: UInt32.self))
    let target = UInt64(bigEndian: access.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
    print("[v2] fw_cfg dma done: control=\(hex(UInt64(control)))"
          + (control & 0x01 != 0 ? " (ERROR)" : ""))
    // Selector 0x19 is the file directory; the first 64 bytes show its header.
    if control == 0, let buffer = memory.pointer(at: target, length: 16) {
        let bytes = (0..<16).map { buffer.loadUnaligned(fromByteOffset: $0, as: UInt8.self) }
        print("[v2]   target \(hex(target)): \(bytes.map { String(format: "%02x", $0) }.joined())")
    }
}

/// The `--vars` file, kept open so that every commit lands on disk.
private final class VariableStore: @unchecked Sendable {
    let descriptor: Int32
    private let path: String
    private let lock = NSLock()
    private var commitCount = 0
    private var eraseCount = 0
    private var writtenBytes = 0

    init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    /// Writes `bytes` back at `offset`.
    private func write(bytes: ArraySlice<UInt8>, at offset: Int) {
        var written = 0
        let count = bytes.count
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while written < count {
                let result = pwrite(descriptor, base + written, count - written, off_t(offset + written))
                if result < 0 {
                    if errno == EINTR { continue }
                    FileHandle.standardError.write(Data(("ERROR: pwrite to \(path) failed:"
                        + " errno \(errno)\n").utf8))
                    return
                }
                written += result
            }
        }
    }

    /// Fills a brand-new store: the whole file is written and synced once, and
    /// the initial fill is not counted as a guest commit.
    func initialise(contents: [UInt8]) {
        write(bytes: contents[0...], at: 0)
        _ = fsync(descriptor)
    }

    /// Writes a changed range of the flash back to the file. A range that spans
    /// a whole erase block is an erase, which is also synced.
    func commit(range: Range<Int>, contents: [UInt8]) {
        guard range.lowerBound >= 0, range.upperBound <= contents.count else { return }
        write(bytes: contents[range], at: range.lowerBound)
        let isErase = range.count >= CFIFlash.blockSize
            && range.lowerBound % CFIFlash.blockSize == 0
        if isErase {
            _ = fsync(descriptor)
        }
        lock.lock()
        commitCount += 1
        writtenBytes += range.count
        if isErase { eraseCount += 1 }
        lock.unlock()
    }

    /// One line for the end-of-run summary.
    func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "\(commitCount) commits (\(eraseCount) erases), \(writtenBytes) bytes written"
    }
}

/// Opens (or creates) the variable store. A missing or empty file is filled
/// with 0xFF, which is what an erased NOR flash reads as.
private func openVariableStore(_ path: String) -> (store: VariableStore, contents: [UInt8]) {
    let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
    guard descriptor >= 0 else {
        fail("cannot open or create \(path): errno \(errno)")
    }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else {
        close(descriptor)
        fail("fstat on \(path) failed")
    }
    guard (status.st_mode & S_IFMT) == S_IFREG else {
        close(descriptor)
        fail("--vars expects a regular file, \(path) is not one")
    }
    guard UInt64(status.st_size) <= flashBankSize else {
        close(descriptor)
        fail("variable store \(path) is \(status.st_size) bytes; the flash bank is \(flashBankSize)")
    }

    let store = VariableStore(descriptor: descriptor, path: path)
    if status.st_size == 0 {
        let blank = [UInt8](repeating: 0xFF, count: Int(variableStoreSize))
        store.initialise(contents: blank)
        print("[v2] vars: created \(path) with \(variableStoreSize) bytes of 0xFF")
        return (store, blank)
    }

    var contents = [UInt8](repeating: 0xFF, count: Int(status.st_size))
    var filled = 0
    while filled < contents.count {
        let result = pread(descriptor, &contents[filled], contents.count - filled, off_t(filled))
        if result < 0 {
            if errno == EINTR { continue }
            close(descriptor)
            fail("cannot read \(path): errno \(errno)")
        }
        if result == 0 { break }
        filled += result
    }
    print("[v2] vars: \(path) \(contents.count) bytes"
          + " (\(contents.count % CFIFlash.blockSize == 0 ? "whole blocks" : "not a multiple of the block size"))")
    return (store, contents)
}

// MARK: - Screenshot (V4b ramfb)

/// The ramfb model, output path and frame count. Never used by a signal handler.
private final class ScreenshotRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var ramfbValue: RamFB?
    private var gpuValue: VirtioGPU?
    private var bootFramebufferValue: BootFramebuffer?
    private var pathValue: URL?
    private var writtenCount = 0

    func configure(ramfb: RamFB?, path: String?) {
        lock.lock()
        ramfbValue = ramfb
        pathValue = path.map { URL(fileURLWithPath: $0) }
        lock.unlock()
    }

    /// The virtio-gpu whose scanout is shown while it has one. Without it, or while
    /// no scanout is set, the frame is the ramfb one.
    func attach(gpu: VirtioGPU?) {
        lock.lock()
        gpuValue = gpu
        lock.unlock()
    }

    /// The boot framebuffer, shown after the virtio-gpu scanout and before ramfb.
    func attach(bootFramebuffer: BootFramebuffer?) {
        lock.lock()
        bootFramebufferValue = bootFramebuffer
        lock.unlock()
    }

    /// Writes one frame. Returns a short line for the console, or nil when
    /// there was nothing to do.
    @discardableResult
    func writeFrame(reason: String) -> String? {
        lock.lock()
        let ramfb = ramfbValue
        let gpu = gpuValue
        let bootFramebuffer = bootFramebufferValue
        let path = pathValue
        lock.unlock()
        guard let path else { return nil }
        do {
            if let gpu, gpu.hasScanoutContent, let frame = gpu.snapshotRGBA() {
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: path)
            } else if let bootFramebuffer, let frame = bootFramebuffer.snapshotRGBA() {
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: path)
            } else if let ramfb {
                try ramfb.writePNG(to: path)
            } else {
                return nil
            }
            lock.lock()
            writtenCount += 1
            let number = writtenCount
            lock.unlock()
            return "[v2] screenshot \(number) (\(reason)): \(path.path)"
        } catch {
            return "[v2] screenshot (\(reason)) failed: \(error)"
        }
    }

    func summary() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard pathValue != nil else { return nil }
        return "\(writtenCount) frame(s) written to \(pathValue!.path)"
    }
}

private let screenshot = ScreenshotRequest()
// Initialised before main() installs the SIGUSR1 handler.
private let pendingScreenshot = PendingSignalFlag()

// MARK: - vCPU state dump (SIGUSR2)

/// Set by SIGUSR2. The dump itself is written on the orchestrator thread.
private let pendingStateDump = PendingSignalFlag()
/// The round the vCPU threads answer. Created before they start.
nonisolated(unsafe) private var stateRound: StateSnapshotRound?
/// `--state-dump-dir`, or nil when no dump was asked for.
nonisolated(unsafe) private var stateDumpDirectory: String?
/// The monotonic clock at start-up, so dumps can say how long the VMM has run.
nonisolated(unsafe) private var stateDumpOriginNanos: UInt64 = 0
/// Dumps taken so far. Only the orchestrator thread touches it.
nonisolated(unsafe) private var stateDumpCount = 0

// MARK: - vars flash direct mapping (V4a follow-up)

/// Keeps the vars flash bank (bank 1) mapped read-only while the CFI model is
/// in read-array mode, so that edk2's variable reads do not leave the guest.
///
/// CFIFlash reports transitions outside its own lock, so two vCPUs can deliver
/// "left" and "entered" in either order. The notification handler therefore
/// re-reads `isInReadArrayMode` under this lock and trusts the state, never
/// the argument (vmm_research/notes/v4-flash-direct-map.md, 実装メモ).
private final class VarsFlashMapping: @unchecked Sendable {
    private let lock = NSLock()
    private let flash: CFIFlash
    private let guestBase: UInt64
    private var mapped = false
    private var transitionsWrongOrder = 0
    private var mapCount = 0
    private var unmapCount = 0
    private var bank1Aborts = 0
    private var bank1WriteAborts = 0
    private var bank1WriteAbortsWithValidSyndrome = 0

    init(flash: CFIFlash, guestBase: UInt64) {
        self.flash = flash
        self.guestBase = guestBase
    }

    /// Maps the bank read-only while the model is in read-array mode.
    private func setMapping(_ wanted: Bool) {
        lock.lock()
        if mapped == wanted {
            if wanted { mapCount += 1 } else { unmapCount += 1 }
            lock.unlock()
            return
        }
        mapped = wanted
        lock.unlock()

        if wanted {
            let pointer = flash.mappablePointer
            let size = flash.mappableSize
            guard size > 0 else { return }
            let result = hv_vm_map(pointer, guestBase, size, hv_memory_flags_t(HV_MEMORY_READ))
            lock.lock()
            mapCount += 1
            if result != 0 {
                mapped = false
                lock.unlock()
                FileHandle.standardError.write(Data(("ERROR: hv_vm_map of the vars flash failed"
                    + " with \(hex32(UInt32(bitPattern: result)))\n").utf8))
                return
            }
            lock.unlock()
        } else {
            let size = flash.mappableSize
            guard size > 0 else { return }
            let result = hv_vm_unmap(guestBase, size)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_vm_unmap of the vars flash failed"
                    + " with \(hex32(UInt32(bitPattern: result)))\n").utf8))
            }
            lock.lock()
            unmapCount += 1
            lock.unlock()
        }
    }

    /// Called on every transition notification: re-read the mode, then match
    /// the mapping to it. A notification whose argument disagrees with the
    /// re-read state is out of order; it is counted for the summary.
    func notification(_ entered: Bool) {
        lock.lock()
        let actual = flash.isInReadArrayMode
        if actual != entered { transitionsWrongOrder += 1 }
        lock.unlock()
        setMapping(actual)
    }

    /// The initial state (read-array) is never reported, so the bank is mapped
    /// once before the vCPUs start.
    func install() {
        lock.lock()
        let initial = flash.isInReadArrayMode
        lock.unlock()
        setMapping(initial)
    }

    /// Counts one data abort that the bank still produced in spite of the
    /// mapping: writes while in read-array mode, everything while outside it.
    func noteDataAbort(isWrite: Bool, validSyndrome: Bool) {
        lock.lock()
        bank1Aborts += 1
        if isWrite {
            bank1WriteAborts += 1
            if validSyndrome { bank1WriteAbortsWithValidSyndrome += 1 }
        }
        lock.unlock()
    }

    func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "\(mapCount) map, \(unmapCount) unmap, \(transitionsWrongOrder)"
            + " out-of-order notifications, \(bank1Aborts) aborts on the bank"
            + " (\(bank1WriteAborts) writes, \(bank1WriteAbortsWithValidSyndrome) with ISV=1)"
    }
}

nonisolated(unsafe) private var varsFlashMapping: VarsFlashMapping?


/// Everything the exception handlers need to reach.
private struct Devices: @unchecked Sendable {
    let pl011: PL011
    let pci: PCIHostBridge
    let blockBackend: VirtioBlockBackend?
    let diskDescriptor: Int32
    let flash: CFIFlash?
    let variableStore: VariableStore?
    let rtc: PL031?
    let fwCfg: FwCfg?
    let memory: GuestMemory
    let firmwareMode: Bool
    /// V4d. Kept here so the controller and the input devices outlive the
    /// start-up scope; the USB devices are created and attached before the
    /// vCPUs start and are only touched afterwards from the input thread.
    let usbController: XHCIController?
    let usbKeyboard: USBKeyboard?
    let usbTablet: USBTablet?
    /// V4e. The models that only a warm reset has to reach: the handlers do not
    /// look at them, but the reset walks every device the guest can see.
    let ramFB: RamFB?
    let virtioPCI: VirtioPCIDevice?
    let nvme: NVMeController?
    /// V4f. The virtio-gpu transport, so that a warm reset can return it to
    /// deviceStatus 0 (the backend is reset with it).
    let virtioGPUPCI: VirtioPCIDevice?
    /// V4f. The virtio console transport that carries the clipboard.
    let virtioConsolePCI: VirtioPCIDevice?
    /// `--share`. The virtio-fs transport, returned to deviceStatus 0 by a warm reset.
    let virtioFSPCI: VirtioPCIDevice?
    /// `--gpu-boot-framebuffer`. Its configuration is forgotten by a warm reset.
    let bootFramebuffer: BootFramebuffer?
}

// MARK: - Register helpers

private func readRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t) -> UInt64 {
    var value: UInt64 = 0
    check("hv_vcpu_get_reg", hv_vcpu_get_reg(vcpu, which, &value))
    return value
}

private func writeRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t, _ value: UInt64) {
    check("hv_vcpu_set_reg", hv_vcpu_set_reg(vcpu, which, value))
}

private func readSystemRegister(_ vcpu: hv_vcpu_t, _ which: hv_sys_reg_t) -> UInt64 {
    var value: UInt64 = 0
    check("hv_vcpu_get_sys_reg", hv_vcpu_get_sys_reg(vcpu, which, &value))
    return value
}

// MARK: - vCPU state dump (vCPU side and writer)

/// Reads one vCPU's registers and interrupt state. Runs on that vCPU's own
/// thread, where HVF allows the reads. A read the hypervisor refuses is recorded
/// as an error and the dump carries on: a state dump must never stop the VMM.
private func collectVCPUState(_ vcpu: hv_vcpu_t, index: Int, lastReason: String,
                              lastPC: UInt64, lastESR: UInt64, lastFAR: UInt64,
                              lastIPA: UInt64) -> String {
    var text = VCPUStateText(index: index)

    func register(_ name: String, _ which: hv_reg_t) {
        var value: UInt64 = 0
        let result = hv_vcpu_get_reg(vcpu, which, &value)
        if result == 0 { text.add(name, value) } else { text.addFailure(name, code: result) }
    }
    func systemRegister(_ name: String, _ which: hv_sys_reg_t) {
        var value: UInt64 = 0
        let result = hv_vcpu_get_sys_reg(vcpu, which, &value)
        if result == 0 { text.add(name, value) } else { text.addFailure(name, code: result) }
    }
    func gicRegister(_ name: String, _ which: hv_gic_icc_reg_t) {
        var value: UInt64 = 0
        let result = hv_gic_get_icc_reg(vcpu, which, &value)
        if result == 0 { text.add(name, value) } else { text.addFailure(name, code: result) }
    }

    register("pc", HV_REG_PC)
    register("cpsr", HV_REG_CPSR)
    for number in 0 ... 30 {
        register("x\(number)", generalRegister(UInt64(number)))
    }

    let systemRegisters: [(String, hv_sys_reg_t)] = [
        ("sp_el0", HV_SYS_REG_SP_EL0), ("sp_el1", HV_SYS_REG_SP_EL1),
        ("elr_el1", HV_SYS_REG_ELR_EL1), ("spsr_el1", HV_SYS_REG_SPSR_EL1),
        ("esr_el1", HV_SYS_REG_ESR_EL1), ("far_el1", HV_SYS_REG_FAR_EL1),
        ("vbar_el1", HV_SYS_REG_VBAR_EL1), ("tpidr_el0", HV_SYS_REG_TPIDR_EL0),
        ("tpidr_el1", HV_SYS_REG_TPIDR_EL1), ("ttbr0_el1", HV_SYS_REG_TTBR0_EL1),
        ("ttbr1_el1", HV_SYS_REG_TTBR1_EL1), ("tcr_el1", HV_SYS_REG_TCR_EL1),
        ("sctlr_el1", HV_SYS_REG_SCTLR_EL1), ("mpidr_el1", HV_SYS_REG_MPIDR_EL1),
        ("cntv_ctl_el0", HV_SYS_REG_CNTV_CTL_EL0), ("cntv_cval_el0", HV_SYS_REG_CNTV_CVAL_EL0),
    ]
    for (name, which) in systemRegisters {
        systemRegister(name, which)
    }

    var masked = false
    let maskResult = hv_vcpu_get_vtimer_mask(vcpu, &masked)
    if maskResult == 0 { text.add("vtimer_masked", masked ? 1 : 0) } else { text.addFailure("vtimer_masked", code: maskResult) }
    var offset: UInt64 = 0
    let offsetResult = hv_vcpu_get_vtimer_offset(vcpu, &offset)
    if offsetResult == 0 { text.add("vtimer_offset", offset) } else { text.addFailure("vtimer_offset", code: offsetResult) }

    for (name, type) in [("irq_pending", HV_INTERRUPT_TYPE_IRQ), ("fiq_pending", HV_INTERRUPT_TYPE_FIQ)] {
        var pending = false
        let result = hv_vcpu_get_pending_interrupt(vcpu, type, &pending)
        if result == 0 { text.add(name, pending ? 1 : 0) } else { text.addFailure(name, code: result) }
    }

    // The GIC CPU interface. ICC_HPPIR1_EL1 has no HV_GIC_ICC_REG name in this
    // SDK; its encoding (S3_0_C12_C12_2) packs to 0xc662 like the names above.
    gicRegister("icc_pmr_el1", HV_GIC_ICC_REG_PMR_EL1)
    gicRegister("icc_rpr_el1", HV_GIC_ICC_REG_RPR_EL1)
    gicRegister("icc_ap1r0_el1", HV_GIC_ICC_REG_AP1R0_EL1)
    gicRegister("icc_igrpen1_el1", HV_GIC_ICC_REG_IGRPEN1_EL1)
    gicRegister("icc_ctlr_el1", HV_GIC_ICC_REG_CTLR_EL1)
    gicRegister("icc_bpr1_el1", HV_GIC_ICC_REG_BPR1_EL1)
    gicRegister("icc_hppir1_el1", hv_gic_icc_reg_t(rawValue: 0xc662))

    for (name, value) in control.exitCounts(index) {
        text.add(name, UInt64(value))
    }
    text.addLabel("last_exit", lastReason)
    text.add("last_pc", lastPC)
    text.add("last_esr", lastESR)
    text.add("last_far", lastFAR)
    text.add("last_ipa", lastIPA)
    return text.text
}

/// Writes all of guest RAM to `path`. Returns the byte count, or nil on failure.
private func writeGuestRAM(_ memory: GuestMemory, to path: String) -> Int? {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    guard let start = memory.pointer(at: memory.base, length: memory.size) else { return nil }
    // V4f: write(2) fails with EINVAL above INT_MAX, so a 4 GiB dump goes out
    // in 1 GiB pieces (see ChunkedWrite.swift).
    return writeInChunks(start: UnsafeRawPointer(start), count: memory.size,
                         maxChunk: 1 << 30) { pointer, length in
        write(descriptor, pointer, length)
    }
}

/// Writes one state dump for the SIGUSR2 request. Runs on the orchestrator
/// thread, which holds no device lock. With `park-and-dump-ram` present in the
/// dump directory, the vCPUs that report stay parked while RAM is written out.
private func performStateDump(memory: GuestMemory) {
    guard let directory = stateDumpDirectory, let round = stateRound else {
        print("[v4f] SIGUSR2 ignored: no --state-dump-dir was given")
        return
    }
    guard !control.isResetRequested else {
        print("[v4f] SIGUSR2 ignored: a warm reset is in progress, so no state was dumped")
        return
    }

    stateDumpCount += 1
    let number = String(format: "%03d", stateDumpCount)
    let park = FileManager.default.fileExists(atPath: directory + "/park-and-dump-ram")
    let generation = round.request(park: park)
    control.kickAllVCpus()
    let reports = round.wait(timeout: 2.0)

    let vcpuCount = control.cpuCount
    var body = "state dump \(number)\n"
    body += "time=\(ISO8601DateFormatter().string(from: Date()))\n"
    body += "monotonic_s=\(String(format: "%.6f", Double(monotonicNanos() - stateDumpOriginNanos) / 1_000_000_000))\n"
    body += "generation=\(generation)\n"
    body += "park=\(park)\n"
    body += "vcpus=\(vcpuCount)\n"
    var reported = 0
    var poweredOff = 0
    for index in 0 ..< vcpuCount {
        if let text = reports[index] {
            body += text
            reported += 1
        } else if control.isWaitingForStart(index) {
            // V4f: a secondary waiting for PSCI CPU_ON cannot report; say so.
            body += stateDumpPoweredOffLine(index: index)
            poweredOff += 1
        } else {
            body += "vcpu \(index): no report\n"
        }
    }

    let statePath = directory + "/state-\(number).txt"
    do {
        try body.write(toFile: statePath, atomically: true, encoding: .utf8)
    } catch {
        print("[v4f] state dump \(number): cannot write \(statePath): \(error)")
    }

    var line = "[v4f] state dump \(number): \(statePath) (\(reported)/\(vcpuCount) vCPUs)"
    if park {
        let ramPath = directory + "/ram-\(number).bin"
        let bytes = writeGuestRAM(memory, to: ramPath)
        // Released whatever happened to the write: a parked vCPU must never be
        // left waiting on a dump that has finished.
        round.release()
        if let bytes {
            line += ", ram \(ramPath) \(bytes) bytes"
        } else {
            line += ", ram \(ramPath) write failed"
        }
        if !isStateDumpQuiescent(vcpuCount: vcpuCount, reported: reported, poweredOff: poweredOff) {
            line += ", not quiescent"
        }
    }
    print(line)
}

/// X0..X30 are numbered consecutively from HV_REG_X0.
private func generalRegister(_ index: UInt64) -> hv_reg_t {
    guard index <= 30 else {
        fail("x\(index) is not a general purpose register")
    }
    return hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
}

private func exitReasonName(_ reason: hv_exit_reason_t) -> String {
    switch reason {
    case HV_EXIT_REASON_CANCELED: return "CANCELED"
    case HV_EXIT_REASON_EXCEPTION: return "EXCEPTION"
    case HV_EXIT_REASON_VTIMER_ACTIVATED: return "VTIMER_ACTIVATED"
    case HV_EXIT_REASON_UNKNOWN: return "UNKNOWN"
    default: return "unknown (\(reason.rawValue))"
    }
}

// MARK: - PSCI (HVC), function IDs from DEN 0022

private let psciVersion: UInt64 = 0x8400_0000
private let psciCpuSuspend: UInt64 = 0xc400_0001
private let psciCpuOff: UInt64 = 0x8400_0002
private let psciCpuOn: UInt64 = 0xc400_0003
private let psciCpuOn32: UInt64 = 0x8400_0003
private let psciAffinityInfo: UInt64 = 0xc400_0004
private let psciAffinityInfo32: UInt64 = 0x8400_0004
private let psciMigrateInfoType: UInt64 = 0x8400_0006
private let psciSystemOff: UInt64 = 0x8400_0008
private let psciSystemReset: UInt64 = 0x8400_0009
private let psciFeatures: UInt64 = 0x8400_000a
/// SMCCC_VERSION (DEN 0028). edk2 probes it before asking for PSCI features;
/// the machine has no monitor call interface to report, so it is answered with
/// NOT_SUPPORTED like the TRNG calls.
private let smcccVersion: UInt64 = 0x8000_0000
/// TRNG_VERSION / TRNG_FEATURES / TRNG_RND (0x8400_0050..0x8400_0053 and the
/// 0xC400_0053 form). edk2 probes these; answering NOT_SUPPORTED is fine.
private let psciTRNGRange: ClosedRange<UInt64> = 0x8400_0050 ... 0x8400_0053
private let psciTRNGRange64: ClosedRange<UInt64> = 0xc400_0050 ... 0xc400_0053

private let psciImplementedFunctions: Set<UInt64> = [
    psciVersion, psciCpuSuspend, psciCpuOff, psciCpuOn, psciCpuOn32,
    psciAffinityInfo, psciAffinityInfo32,
    psciMigrateInfoType, psciSystemOff, psciSystemReset, psciFeatures,
]

private let psciSuccess: UInt64 = 0
private let psciNotSupported: UInt64 = ~UInt64(0)  // -1, as a 64-bit return value
private let psciInvalidParameters: UInt64 = ~UInt64(1)  // -2
private let psciAlreadyOn: UInt64 = ~UInt64(3)  // -4

private enum RunOutcome {
    case keepRunning
    /// PSCI CPU_OFF: the vCPU stops and waits for the next CPU_ON.
    case park
    /// PSCI SYSTEM_RESET: the vCPU leaves the run loop and waits at the reset
    /// barrier (V4e).
    case reset
    /// The machine stops for good.
    case stop
}

// MARK: - MMIO statistics helpers

private func classifyMMIO(_ address: UInt64) -> String {
    if address >= uartBase, address < uartBase + uartSize {
        return "PL011 UART+\(hex(address - uartBase))"
    }
    if firmwareBootMode, address >= rtcBase, address < rtcBase + rtcSize {
        return "PL031 RTC+\(hex(address - rtcBase))"
    }
    if fwCfgBootMode, address >= fwCfgBase, address < fwCfgBase + fwCfgSize {
        return "fw_cfg+\(hex(address - fwCfgBase))"
    }
    if fwCfgBootMode, address >= msiFrameBase,
       address < msiFrameBase + UInt64(max(msiRegionSizeValue, 1)) {
        return "GIC MSI frame+\(hex(address - msiFrameBase))"
    }
    if firmwareBootMode, address >= flashBase, address < flashBase + 2 * flashBankSize {
        let bank = (address - flashBase) / flashBankSize
        return "CFI flash bank \(bank)+\(hex((address - flashBase) % flashBankSize))"
    }
    if address >= pcieECAMBase, address < pcieECAMBase + pcieECAMSize {
        let offset = address - pcieECAMBase
        let bus = offset >> 20
        var within: UInt64 = offset & 0xF_FFFF
        let device = within >> 15
        within &= 0x7FFF
        let function = within >> 12
        let register = within & 0xFFF
        return "PCIe ECAM bus \(bus) dev \(device) fn \(function) reg \(hex(register))"
    }
    if address >= pcieMMIOBase, address < pcieMMIOBase + pcieMMIOSize {
        return "PCI MMIO window+\(hex(address - pcieMMIOBase))"
    }
    return "unknown"
}

private func printMMIOStatistics() {
    guard mmioStatistics.isEnabled else { return }
    let entries = mmioStatistics.top(10)
    print("")
    print("[v2] MMIO statistics: \(mmioStatistics.totalAccesses()) accesses to"
          + " \(mmioStatistics.distinctAddresses()) distinct addresses")
    for (rank, item) in entries.enumerated() {
        print(String(format: "[v2]  %2d. %@  reads=%d writes=%d total=%d  (%@)",
                     rank + 1, hex(item.address), item.entry.reads, item.entry.writes,
                     item.entry.total, classifyMMIO(item.address)))
    }
}

// MARK: - Warm reset (V4e)

/// The images a boot loader places in RAM, kept for the next boot. The device
/// tree is always present; the kernel and the initrd only in `--kernel` mode.
private struct BootImages {
    let deviceTree: [UInt8]
    let dtbAddress: UInt64
    let kernel: Data?
    let kernelAddress: UInt64?
    let initrd: Data?
    let initrdAddress: UInt64?
}

/// Puts the machine back for a warm reboot. Called by the orchestrator while
/// every vCPU waits at the reset barrier, so no device is in use.
///
/// The reset is not a reconstruction of the machine: the RAM, the code flash,
/// the disk and the variable store keep their contents, and the vCPUs keep
/// their HVF identity. What goes back to its power-on state is everything the
/// guest can observe *apart* from those: the GIC, each device model's
/// registers, the frame buffer configuration and the counters.
///
/// The order is `WarmReset.steps` (VMMCore), which `swift test` holds still:
/// the GIC first so that a line a device lowers late meets a fresh controller,
/// the boot images next while nothing can touch RAM, the flash before its
/// direct map, and the counters last.
///
/// The RAM itself is deliberately not cleared: a guest that has booted before
/// leaves whatever it likes behind, and the firmware and the kernel both
/// initialise what they need. The pieces a boot loader puts in RAM are another
/// matter — they have to be put back exactly as a boot loader would.
private func performWarmReset(devices: Devices, images: BootImages) {
    for step in WarmReset.steps {
        switch step {
        case .gic:
            check("hv_gic_reset", hv_gic_reset())

        case .deviceTree:
            // The firmware looks for the device tree at the start of RAM, and
            // the previous boot may well have written over it.
            //
            // A directly booted Linux gets its DTB in x0, so no copy is needed
            // for it — but its Image and initrd are in RAM too, and the boot
            // that just ended freed the Image's init sections and reused the
            // memory. A boot loader would write them out again, so this does
            // the same; otherwise the reset vector holds the previous boot's
            // leftovers and the first fetch faults.
            _ = images.deviceTree.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress, bytes.count > 0,
                      let destination = devices.memory.pointer(at: images.dtbAddress,
                                                             length: bytes.count) else { return }
                memcpy(destination, base, bytes.count)
            }
            if let kernel = images.kernel, let address = images.kernelAddress {
                _ = kernel.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0,
                          let destination = devices.memory.pointer(at: address,
                                                                  length: bytes.count) else { return }
                    memcpy(destination, base, bytes.count)
                }
                if let destination = devices.memory.pointer(at: address, length: kernel.count) {
                    sys_icache_invalidate(destination, kernel.count)
                }
            }
            if let initrd = images.initrd, let address = images.initrdAddress {
                _ = initrd.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0,
                          let destination = devices.memory.pointer(at: address,
                                                                  length: bytes.count) else { return }
                    memcpy(destination, base, bytes.count)
                }
            }

        case .pl011:
            devices.pl011.reset()

        case .rtc:
            devices.rtc?.reset()

        case .fwCfg:
            devices.fwCfg?.reset()
            // The frame buffer record goes back to "not configured", and the
            // item the firmware filled in is zeroed so that the next boot's
            // QemuRamfbDxe sets it up again from scratch.
            devices.fwCfg?.clearFile("etc/ramfb")
            devices.fwCfg?.clearFile(BootFramebufferConfig.fwCfgName)

        case .ramFB:
            devices.ramFB?.reset()

        case .pciHost:
            devices.pci.reset()

        case .virtioBlock:
            devices.virtioPCI?.reset()

        case .virtioGPU:
            devices.virtioGPUPCI?.reset()
            devices.bootFramebuffer?.reset()

        case .virtioConsole:
            devices.virtioConsolePCI?.reset()
        case .virtioFS:
            devices.virtioFSPCI?.reset()

        case .nvme:
            devices.nvme?.reset()

        case .xhci:
            // One pass through HCRST: the controller's runtime registers stay
            // as the specification requires, and every attached USB device is
            // reset with it.
            devices.usbController?.reset()
            // The devices are reachable outside the controller too; resetting
            // them again is harmless and covers a controller that is absent
            // from a future configuration.
            devices.usbKeyboard?.reset()
            devices.usbTablet?.reset()

        case .varsFlash:
            devices.flash?.reset()

        case .varsMapping:
            // CFIFlash.reset() has forced read-array mode, so the bank can be
            // mapped read-only again; the mapping re-reads the mode itself and
            // does not trust the notification.
            varsFlashMapping?.install()

        case .statistics:
            mmioStatistics.clear()
        }
    }
}

// MARK: - Main

private func main(options: Options) {
    // Diagnostics and the guest console share stdout; keep the ordering and do
    // not lose lines when stdout is a file or a pipe.
    setvbuf(stdout, nil, _IONBF, 0)

    let firmwareMode = options.firmwarePath != nil
    let varsPath = options.varsPath
    if firmwareMode {
        guard options.kernelPath == nil, options.initrdPath == nil, !options.appendGiven else {
            FileHandle.standardError.write(Data(("ERROR: --firmware cannot be combined with"
                + " --kernel, --initrd or --append\n").utf8))
            printUsage()
            exit(2)
        }
        guard varsPath != nil else {
            FileHandle.standardError.write(Data("ERROR: --firmware requires --vars\n".utf8))
            printUsage()
            exit(2)
        }
    } else {
        guard options.kernelPath != nil else {
            printUsage()
            exit(2)
        }
        guard varsPath == nil else {
            FileHandle.standardError.write(Data("ERROR: --vars is only valid with --firmware\n".utf8))
            printUsage()
            exit(2)
        }
        guard !options.noACPI else {
            FileHandle.standardError.write(Data("ERROR: --no-acpi is only valid with --firmware\n".utf8))
            printUsage()
            exit(2)
        }
    }
    firmwareBootMode = firmwareMode
    rebootOnReset = !options.noReboot
    // fw_cfg, the ACPI/SMBIOS tables and the MSI frame all arrive together: with
    // `--no-acpi` the machine is the V3 one, which the guest boots from the DT.
    let acpiEnabled = firmwareMode && !options.noACPI
    fwCfgBootMode = acpiEnabled
    fwCfgTrace = options.traceFwCfg
    if options.traceMMIOStats {
        mmioStatistics.enable()
    }
    control.configure(cpuCount: options.cpuCount)
    stateRound = StateSnapshotRound(vcpuCount: options.cpuCount)
    stateDumpDirectory = options.stateDumpDirectory
    stateDumpOriginNanos = monotonicNanos()
    if let directory = options.stateDumpDirectory {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    let pageSize = UInt64(getpagesize())
    let ramSize = options.memoryMiB * 1024 * 1024
    guard ramSize % pageSize == 0 else {
        fail("guest RAM size \(ramSize) is not a multiple of the page size \(pageSize)")
    }
    guard ramSize >= 64 * 1024 * 1024 else {
        fail("--memory-mib must be at least 64")
    }

    // The guest physical map must not overlap. Check it before anything runs.
    guard pcieMMIOBase >= gicDistributorBase + 0x0100_0000 else {
        fail("PCI MMIO window at \(hex(pcieMMIOBase)) overlaps the GIC region")
    }
    guard pcieMMIOBase + pcieMMIOSize <= pcieECAMBase else {
        fail("PCI MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))"
             + " overlaps the ECAM at \(hex(pcieECAMBase))")
    }
    guard pcieECAMBase + pcieECAMSize <= ramBase else {
        fail("PCIE ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
             + " reaches guest RAM at \(hex(ramBase))")
    }
    guard UInt64(pcieBusCount) * 0x10_0000 == pcieECAMSize else {
        fail("ECAM size \(hex(pcieECAMSize)) is not \(pcieBusCount) buses of 1 MiB")
    }

    // -- 1. Kernel image or firmware --------------------------------------
    var kernelData: Data?
    var firmwareData: Data?
    var kernelEntryAddress: UInt64 = 0
    var kernelEndAddress: UInt64 = 0
    var initrdData: Data?
    var initrdAddress: UInt64?
    var initrdEnd: UInt64?

    if let firmwarePath = options.firmwarePath {
        let data = readFile(firmwarePath)
        guard !data.isEmpty else {
            fail("firmware \(firmwarePath) is empty")
        }
        guard UInt64(data.count) <= flashBankSize else {
            fail("firmware \(firmwarePath) is \(data.count) bytes;"
                 + " bank 0 of the flash is \(flashBankSize) bytes")
        }
        firmwareData = data
        print("[v2] firmware: \(firmwarePath) \(data.count) bytes at \(hex(flashBase)) (read/execute)")
    } else if let kernelPath = options.kernelPath {
        let data = readFile(kernelPath)
        let header = inspectImageHeader(data)
        kernelData = data
        kernelEntryAddress = ramBase + kernelLoadOffset + header.textOffset
        kernelEndAddress = kernelEntryAddress + header.imageSize
        print("[v2] kernel: \(kernelPath) \(data.count) bytes")
        print("[v2]   text_offset=\(hex(header.textOffset)) image_size=\(hex(header.imageSize))"
              + " flags=\(hex(header.flags))")

        if let initrdPath = options.initrdPath {
            let initrd = readFile(initrdPath)
            guard !initrd.isEmpty else {
                fail("initrd \(initrdPath) is empty")
            }
            initrdData = initrd
            print("[v2] initrd: \(initrdPath) \(initrd.count) bytes")
        }
    }

    // -- 2. Disk image ----------------------------------------------------
    var diskDescriptor: Int32 = -1
    var diskSize: UInt64 = 0
    if let diskPath = options.diskPath {
        let flags = options.diskReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(diskPath, flags)
        guard descriptor >= 0 else {
            fail("cannot open \(diskPath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            fail("fstat on \(diskPath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            fail("--disk expects a regular file, \(diskPath) is not one")
        }
        diskSize = UInt64(status.st_size)
        guard diskSize > 0, diskSize % 512 == 0 else {
            close(descriptor)
            fail("disk image \(diskPath) is \(diskSize) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        diskDescriptor = descriptor
        print("[v2] disk: \(diskPath) \(diskSize / 1024 / 1024) MiB"
              + " (\(diskSize / 512) sectors, \(options.diskReadOnly ? "read-only" : "read-write"))")
    }

    // -- 3. GIC geometry, verified against the fixed layout ---------------
    var distributorSize = 0
    var distributorAlignment = 0
    var redistributorRegionSize = 0
    var redistributorAlignment = 0
    check("hv_gic_get_distributor_size", hv_gic_get_distributor_size(&distributorSize))
    check("hv_gic_get_distributor_base_alignment", hv_gic_get_distributor_base_alignment(&distributorAlignment))
    check("hv_gic_get_redistributor_region_size", hv_gic_get_redistributor_region_size(&redistributorRegionSize))
    check("hv_gic_get_redistributor_base_alignment", hv_gic_get_redistributor_base_alignment(&redistributorAlignment))

    print("[v2] GIC distributor: size=\(hex(UInt64(distributorSize)))"
          + " base_alignment=\(hex(UInt64(distributorAlignment)))")
    print("[v2] GIC redistributor: region_size=\(hex(UInt64(redistributorRegionSize)))"
          + " base_alignment=\(hex(UInt64(redistributorAlignment)))")

    guard distributorAlignment > 0, redistributorAlignment > 0 else {
        fail("GIC reported a zero base alignment (distributor \(distributorAlignment),"
             + " redistributor \(redistributorAlignment))")
    }
    guard gicDistributorBase % UInt64(distributorAlignment) == 0 else {
        fail("distributor base \(hex(gicDistributorBase)) is not aligned to \(hex(UInt64(distributorAlignment)))")
    }

    let redistributorSize = UInt64(redistributorRegionSize)
    let redistributorAlignmentValue = UInt64(redistributorAlignment)
    guard redistributorSize <= gicRedistributorMaximumSize else {
        fail("redistributor region needs \(hex(redistributorSize)) bytes but the design"
             + " reserves only \(hex(gicRedistributorMaximumSize)) (0x0A00_0000..0x0C00_0000)")
    }
    guard gicRedistributorBase % redistributorAlignmentValue == 0 else {
        fail("redistributor base \(hex(gicRedistributorBase)) is not aligned to \(hex(redistributorAlignmentValue))")
    }

    // How many vCPUs the GIC can host, from the size of one redistributor.
    var redistributorSizePerVCpu = 0
    check("hv_gic_get_redistributor_size", hv_gic_get_redistributor_size(&redistributorSizePerVCpu))
    var maximumVCpus: UInt32 = 0
    check("hv_vm_get_max_vcpu_count", hv_vm_get_max_vcpu_count(&maximumVCpus))
    guard redistributorSizePerVCpu > 0 else {
        fail("hv_gic_get_redistributor_size reported zero")
    }
    let perVCpuSize = UInt64(redistributorSizePerVCpu)
    let redistributorsThatFit = Int(gicRedistributorMaximumSize / perVCpuSize)
    print("[v2] GIC redistributor: one vCPU takes \(hex(perVCpuSize)) bytes;"
          + " \(redistributorsThatFit) fit in \(hex(gicRedistributorMaximumSize))")
    print("[v2] vCPUs: \(options.cpuCount)"
          + " (hypervisor maximum \(maximumVCpus), GIC room \(redistributorsThatFit))")
    guard options.cpuCount <= Int(maximumVCpus) else {
        fail("--cpus \(options.cpuCount) exceeds the hypervisor maximum of \(maximumVCpus)")
    }
    guard options.cpuCount <= redistributorsThatFit else {
        fail("--cpus \(options.cpuCount) needs \(UInt64(options.cpuCount) * perVCpuSize) bytes of"
             + " redistributor space, but only \(hex(gicRedistributorMaximumSize)) is reserved")
    }

    let distributorEnd = gicDistributorBase + UInt64(distributorSize)
    let redistributorEnd = gicRedistributorBase + redistributorSize
    print("[v2]   distributor \(hex(gicDistributorBase))..\(hex(distributorEnd))"
          + " redistributor \(hex(gicRedistributorBase))..\(hex(redistributorEnd))")

    guard distributorEnd <= gicRedistributorBase else {
        fail("distributor region \(hex(gicDistributorBase))..\(hex(distributorEnd))"
             + " overlaps the redistributor base \(hex(gicRedistributorBase))")
    }
    let overlapsUART = gicRedistributorBase < uartBase + uartSize && uartBase < redistributorEnd
    guard !overlapsUART else {
        fail("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " overlaps the UART at \(hex(uartBase))")
    }
    guard redistributorEnd <= pcieMMIOBase else {
        fail("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " reaches the PCI MMIO window at \(hex(pcieMMIOBase))")
    }

    // -- 3b. GIC MSI frame (V4a): size and alignment come from HVF ----------
    var msiRegionSize = 0
    var msiRegionAlignment = 0
    check("hv_gic_get_msi_region_size", hv_gic_get_msi_region_size(&msiRegionSize))
    check("hv_gic_get_msi_region_base_alignment",
          hv_gic_get_msi_region_base_alignment(&msiRegionAlignment))
    var spiINTIDBase: UInt32 = 0
    var spiINTIDCount: UInt32 = 0
    check("hv_gic_get_spi_interrupt_range", hv_gic_get_spi_interrupt_range(&spiINTIDBase, &spiINTIDCount))

    print("[v2] GIC MSI region: size=\(hex(UInt64(msiRegionSize)))"
          + " base_alignment=\(hex(UInt64(msiRegionAlignment)))"
          + " (HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1))")
    msiRegionSizeValue = UInt64(msiRegionSize)

    if acpiEnabled {
        guard msiRegionSize > 0, msiRegionAlignment > 0 else {
            fail("the GIC MSI region reports size \(msiRegionSize) and alignment"
                 + " \(msiRegionAlignment); both must be non-zero")
        }
        let msiSize = UInt64(msiRegionSize)
        let msiAlignment = UInt64(msiRegionAlignment)
        guard msiFrameBase % msiAlignment == 0 else {
            fail("MSI frame base \(hex(msiFrameBase)) is not aligned to \(hex(msiAlignment))")
        }
        // The frame lives between the distributor and the redistributors, which
        // is the only hole in the interrupt-controller region.
        guard msiFrameBase >= distributorEnd else {
            fail("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) overlaps the"
                 + " distributor region, which ends at \(hex(distributorEnd))")
        }
        guard msiFrameBase + msiSize <= gicRedistributorBase else {
            fail("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) does not fit"
                 + " below the redistributor base \(hex(gicRedistributorBase))")
        }
        guard msiINTIDBase >= spiINTIDBase,
              msiINTIDBase + msiINTIDCount <= spiINTIDBase + spiINTIDCount else {
            fail("MSI INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1) are outside"
                 + " the HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1)")
        }
        print("[v2] MSI frame at \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)),"
              + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
    } else {
        print("[v2] MSI frame: disabled (--no-acpi)")
    }

    // -- 4. Guest memory placement ---------------------------------------
    var dtbAddress: UInt64
    if firmwareMode {
        // The firmware is handed the device tree at the very start of RAM.
        dtbAddress = alignUp(ramBase, 8)
        let ramEnd = ramBase + ramSize

        print("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(options.memoryMiB) MiB)")
        print("[v2] firmware entry PC 0x0, DTB at \(hex(dtbAddress))")
        print("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
              + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")
        print("[v2] flash bank 0 \(hex(flashBase))..\(hex(flashBase + flashBankSize)) (code, RX),"
              + " bank 1 \(hex(flashBase + flashBankSize))..\(hex(flashBase + 2 * flashBankSize))"
              + " (variables, MMIO)")
        print("[v2] PL031 RTC at \(hex(rtcBase)) (SPI \(rtcSPI))")

        // The two flash banks and the RTC must stay clear of everything else.
        guard flashBase + 2 * flashBankSize <= gicDistributorBase else {
            fail("the flash banks end at \(hex(flashBase + 2 * flashBankSize)),"
                 + " above the GIC distributor at \(hex(gicDistributorBase))")
        }
        guard rtcBase >= uartBase + uartSize, rtcBase + rtcSize <= gicRedistributorBase else {
            fail("the PL031 at \(hex(rtcBase)) does not fit between the UART and the redistributors")
        }
        if acpiEnabled {
            // The fw_cfg window sits right above the RTC, in the hole between the
            // UART and the redistributors.
            guard fwCfgBase >= rtcBase + rtcSize, fwCfgBase + fwCfgSize <= gicRedistributorBase else {
                fail("the fw_cfg window \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                     + " does not fit between the PL031 (ends \(hex(rtcBase + rtcSize)))"
                     + " and the redistributors (\(hex(gicRedistributorBase)))")
            }
            print("[v2] fw_cfg at \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                  + " (ACPI and SMBIOS tables)")
        } else {
            print("[v2] fw_cfg: disabled (--no-acpi), the guest boots from the device tree")
        }
    } else {
        let kernelAddress = kernelEntryAddress
        let kernelEnd = kernelEndAddress
        if let data = initrdData {
            let address = alignUp(kernelEnd, initrdAlignment)
            initrdAddress = address
            initrdEnd = address + UInt64(data.count)
        }
        dtbAddress = alignUp(ramBase + ramSize - dtbRegionSize, 8)
        let ramEnd = ramBase + ramSize

        print("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(options.memoryMiB) MiB)")
        print("[v2] kernel at \(hex(kernelAddress))..\(hex(kernelEnd)), entry PC \(hex(kernelAddress))")
        if let initrdAddress, let initrdEnd {
            print("[v2] initrd at \(hex(initrdAddress))..\(hex(initrdEnd))")
        }
        print("[v2] DTB region at \(hex(dtbAddress)) (size \(hex(dtbRegionSize)))")
        print("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
              + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")

        guard kernelEnd <= dtbAddress else {
            fail("kernel (ends at \(hex(kernelEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
        }
        if let initrdEnd {
            guard initrdEnd <= dtbAddress else {
                fail("initrd (ends at \(hex(initrdEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
            }
        }
        guard dtbAddress >= ramBase else {
            fail("DTB region at \(hex(dtbAddress)) is below the start of RAM")
        }
    }

    // -- 5. VM, GIC, RAM --------------------------------------------------
    check("hv_vm_create", hv_vm_create(nil))

    let gicConfig = hv_gic_config_create()
    check("hv_gic_config_set_distributor_base",
          hv_gic_config_set_distributor_base(gicConfig, gicDistributorBase))
    check("hv_gic_config_set_redistributor_base",
          hv_gic_config_set_redistributor_base(gicConfig, gicRedistributorBase))
    if acpiEnabled {
        check("hv_gic_config_set_msi_region_base",
              hv_gic_config_set_msi_region_base(gicConfig, msiFrameBase))
        check("hv_gic_config_set_msi_interrupt_range",
              hv_gic_config_set_msi_interrupt_range(gicConfig, msiINTIDBase, msiINTIDCount))
        print("[v2] GIC MSI region configured: base \(hex(msiFrameBase)),"
              + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
    }
    check("hv_gic_create", hv_gic_create(gicConfig))
    print("[v2] GICv3 created")

    let ramPointer = mmap(nil, Int(ramSize), PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANON, -1, 0)
    guard ramPointer != MAP_FAILED, let ramPointer else {
        fail("mmap of \(ramSize) bytes failed")
    }
    memset(ramPointer, 0, Int(ramSize))

    let memoryFlags: hv_memory_flags_t =
        hv_memory_flags_t(HV_MEMORY_READ) |
        hv_memory_flags_t(HV_MEMORY_WRITE) |
        hv_memory_flags_t(HV_MEMORY_EXEC)
    check("hv_vm_map", hv_vm_map(ramPointer, ramBase, Int(ramSize), memoryFlags))
    print("[v2] mapped \(options.memoryMiB) MiB at \(hex(ramBase)) (RWX)")

    func hostPointer(_ guestAddress: UInt64) -> UnsafeMutableRawPointer {
        ramPointer.advanced(by: Int(guestAddress - ramBase))
    }

    // -- 6. Load the kernel, the initrd and the device tree ---------------
    if let kernelData {
        _ = kernelData.withUnsafeBytes { bytes in
            memcpy(hostPointer(kernelEntryAddress), bytes.baseAddress!, bytes.count)
        }
        sys_icache_invalidate(hostPointer(kernelEntryAddress), kernelData.count)
    }

    if let data = initrdData, let initrdAddress {
        _ = data.withUnsafeBytes { bytes in
            memcpy(hostPointer(initrdAddress), bytes.baseAddress!, bytes.count)
        }
    }

    let layout = MachineLayout(
        ramBase: ramBase,
        ramSize: ramSize,
        gicDistributorBase: gicDistributorBase,
        gicDistributorSize: UInt64(distributorSize),
        gicRedistributorBase: gicRedistributorBase,
        gicRedistributorSize: UInt64(redistributorRegionSize),
        uartBase: uartBase,
        uartSize: uartSize,
        uartSPI: uartSPI,
        initrdStart: initrdAddress,
        initrdEnd: initrdEnd,
        bootArgs: options.append,
        pcieECAMBase: pcieECAMBase,
        pcieECAMSize: pcieECAMSize,
        pcieBusCount: pcieBusCount,
        pcieMMIOBase: pcieMMIOBase,
        pcieMMIOSize: pcieMMIOSize,
        pcieINTxSPIBase: pcieINTxSPIBase,
        bootMode: firmwareMode ? .firmware : .kernel,
        flashBase: flashBase,
        flashBankSize: flashBankSize,
        rtcBase: rtcBase,
        rtcSize: rtcSize,
        rtcSPI: rtcSPI,
        cpuCount: options.cpuCount,
        fwCfgBase: acpiEnabled ? fwCfgBase : nil,
        fwCfgSize: fwCfgSize
    )
    let deviceTree = buildDeviceTree(layout)
    let dtbLimit = firmwareMode ? firmwareDTBLimit : dtbRegionSize
    guard UInt64(deviceTree.count) <= dtbLimit else {
        fail("device tree is \(deviceTree.count) bytes, larger than the \(dtbLimit) byte region")
    }
    _ = deviceTree.withUnsafeBytes { bytes in
        memcpy(hostPointer(dtbAddress), bytes.baseAddress!, bytes.count)
    }
    print("[v2] device tree: \(deviceTree.count) bytes at \(hex(dtbAddress))")
    if firmwareMode {
        print("[v2] boot mode: firmware (x0..x3 = 0; the DTB at \(hex(dtbAddress)) is found"
              + " at the start of RAM)")
    } else {
        print("[v2] bootargs: \(options.append)")
    }

    // -- 6b. Flash bank 0 (code, read/execute) and bank 1 (variables) -----
    var firmwareMapping: UnsafeMutableRawPointer?
    var firmwareMappedSize: UInt64 = 0
    var flash: CFIFlash?
    var variableStore: VariableStore?
    let rtc: PL031? = firmwareMode ? PL031(now: { UInt32(Date().timeIntervalSince1970) }) : nil
    if let firmwareData {
        // Round the image up to a whole page and map it read/execute only: the
        // guest can fetch from it but every write traps.
        let rounded = alignUp(UInt64(firmwareData.count), pageSize)
        let pointer = mmap(nil, Int(rounded), PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANON, -1, 0)
        guard pointer != MAP_FAILED, let pointer else {
            fail("mmap of \(rounded) bytes for the firmware failed")
        }
        memset(pointer, 0, Int(rounded))
        _ = firmwareData.withUnsafeBytes { bytes in
            memcpy(pointer, bytes.baseAddress!, bytes.count)
        }
        let codeFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_EXEC)
        check("hv_vm_map(firmware)", hv_vm_map(pointer, flashBase, Int(rounded), codeFlags))
        firmwareMapping = pointer
        firmwareMappedSize = rounded
        print("[v2] mapped firmware at \(hex(flashBase))..\(hex(flashBase + rounded)) (RX)")

        // In read-array mode the bank reads like ordinary memory, so it is
        // mapped read-only for the guest whenever the model is in that mode;
        // a write (a CFI command) arrives as a data abort and is emulated by
        // CFIFlash, which writes changes back to the file.
        guard let varsPath else {
            fail("--firmware requires --vars")
        }
        let (store, contents) = openVariableStore(varsPath)
        variableStore = store
        let model = CFIFlash(contents: contents, windowSize: flashBankSize)
        model.onWarning = { message in
            print("[v2] \(message)")
        }
        flash = model
        let bank1Base = flashBase + flashBankSize
        let mapping = VarsFlashMapping(flash: model, guestBase: bank1Base)
        // VMM_FLASH_DIRECT_MAP=0 leaves the bank unmapped so that every
        // access is emulated: the before/after measurement for this change,
        // and the documented fallback if a read-only mapping ever proves
        // unusable on some host.
        if ProcessInfo.processInfo.environment["VMM_FLASH_DIRECT_MAP"] == "0" {
            print("[v2] CFI flash bank 1 direct map disabled (VMM_FLASH_DIRECT_MAP=0)")
        } else {
            model.onReadArrayModeChange = { entered in
                mapping.notification(entered)
            }
            mapping.install()
            varsFlashMapping = mapping
        }
        print("[v2] CFI flash bank 1 at \(hex(bank1Base))"
              + "..\(hex(flashBase + 2 * flashBankSize)) (window \(flashBankSize)),"
              + " read-only direct map \(model.mappableSize) bytes while in read-array mode")
    }

    // -- 7. Devices -------------------------------------------------------
    let pl011 = PL011(raiseInterrupt: { level in
        let result = hv_gic_set_spi(32 + uartSPI, level)
        if result != 0 {
            FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi failed with "
                + hex32(UInt32(bitPattern: result)) + "\n").utf8))
        }
    }, transmit: { byte in
        var value = byte
        _ = withUnsafeBytes(of: &value) { write(STDOUT_FILENO, $0.baseAddress, 1) }
    })

    let pciBridge = PCIHostBridge(
        ecamBase: pcieECAMBase,
        busCount: pcieBusCount,
        mmioWindow: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
        spiForSlotPin: { slot, pin in
            pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: slot, pin: pin)
        },
        raiseSPI: { spi, level in
            let result = hv_gic_set_spi(32 + spi, level)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi("
                    + String(32 + spi) + ") failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n").utf8))
            }
        })
    print("[v2] PCIe host bridge: class 0x060000 in slot 0")

    let memory = GuestMemory(base: ramBase, pointer: ramPointer, size: Int(ramSize))

    // -- 6b'. Boot framebuffer (--gpu-boot-framebuffer): one host buffer that
    // BAR 0 of the virtio-gpu function maps at the BAR address.
    var bootFramebuffer: BootFramebuffer?
    if options.gpuBootFramebuffer {
        guard acpiEnabled else {
            fail("--gpu-boot-framebuffer needs the firmware's fw_cfg; it is not available with --no-acpi")
        }
        let framebufferFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_WRITE)
        bootFramebuffer = BootFramebuffer(
            window: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
            map: { base, host, size in
                let result = hv_vm_map(host, base, size, framebufferFlags)
                if result != 0 {
                    FileHandle.standardError.write(Data(("ERROR: hv_vm_map of the boot framebuffer at "
                        + "\(hex(base)) failed with \(hex32(UInt32(bitPattern: result)))\n").utf8))
                    return false
                }
                return true
            },
            unmap: { base, size in
                let result = hv_vm_unmap(base, size)
                if result != 0 {
                    FileHandle.standardError.write(Data(("ERROR: hv_vm_unmap of the boot framebuffer at "
                        + "\(hex(base)) failed with \(hex32(UInt32(bitPattern: result)))\n").utf8))
                }
            })
    }

    // -- 6c. fw_cfg (V4a): ACPI and SMBIOS tables -------------------------
    var fwCfg: FwCfg?
    /// V4e. Kept outside the fw_cfg scope so that a warm reset can release the
    /// frame buffer even though the exception handlers never look at it.
    var ramFB: RamFB?
    if acpiEnabled {
        let device = FwCfg(memory: memory)

        // ACPI. edk2's AcpiPlatformDxe processes the loader script and installs
        // the leaf tables again through EFI_ACPI_TABLE_PROTOCOL; the RSDP and
        // the XSDT in the file are only there for the firmware to find.
        let acpiPlatform = ACPIPlatform(
            cpuCount: options.cpuCount,
            gicDistributorBase: gicDistributorBase,
            gicRedistributorBase: gicRedistributorBase,
            gicRedistributorStride: perVCpuSize,
            msiFrameBase: msiFrameBase,
            msiSPIBase: msiINTIDBase,
            msiSPICount: msiINTIDCount,
            uartBase: uartBase,
            uartINTID: 32 + uartSPI,
            ecamBase: pcieECAMBase,
            busCount: pcieBusCount,
            mmio32Base: pcieMMIOBase,
            mmio32Size: pcieMMIOSize,
            intxINTIDBase: 32 + pcieINTxSPIBase)
        let acpi = buildACPI(acpiPlatform)
        device.addFile("etc/acpi/rsdp", contents: acpi.rsdp)
        device.addFile("etc/acpi/tables", contents: acpi.tables)
        device.addFile("etc/table-loader", contents: acpi.loader)
        print("[v2] fw_cfg: etc/acpi/rsdp \(acpi.rsdp.count) bytes,"
              + " etc/acpi/tables \(acpi.tables.count) bytes,"
              + " etc/table-loader \(acpi.loader.count) bytes (\(options.cpuCount) CPUs)")

        // Boot menu wait. Selector 0x000e is edk2's QemuFwCfgItemBootMenu; 1
        // enables the menu so it reads etc/boot-menu-wait, whose little endian
        // milliseconds decide the Boot Manager timeout. Serving 0 there means
        // the firmware does not linger 5 s (its Timeout default) before booting.
        guard device.setItem(BootMenuWait.menuSelector, contents: BootMenuWait.menuEnabledContents) else {
            fail("fw_cfg refused the boot menu item")
        }
        device.addFile(BootMenuWait.fileName,
                       contents: BootMenuWait.contents(options.bootMenuWaitMs))
        print("[v2] fw_cfg: \(BootMenuWait.fileName) \(options.bootMenuWaitMs) ms")

        // SMBIOS. The UUID is fresh on every boot, which is what a real machine
        // does when it is not keeping one in NVRAM.
        let uuid = UUID()
        let smbios = buildSMBIOS(SMBIOSPlatform(
            cpuCount: options.cpuCount, ramBase: ramBase, ramSize: ramSize, uuid: uuid))
        device.addFile("etc/smbios/smbios-anchor", contents: smbios.anchor)
        device.addFile("etc/smbios/smbios-tables", contents: smbios.tables)
        print("[v2] fw_cfg: etc/smbios/smbios-anchor \(smbios.anchor.count) bytes,"
              + " etc/smbios/smbios-tables \(smbios.tables.count) bytes (UUID \(uuid.uuidString))")

        // V4b ramfb. The record is writable, so QemuRamfbDxe can publish the
        // frame buffer it chose; a change reconfigures the model at once.
        // With --virtio-gpu it stays published: edk2 and early boot draw to ramfb,
        // and the screenshot and window show the virtio-gpu scanout only once the
        // guest has transferred pixels to it (VirtioGPU.hasScanoutContent).
        if let bootFramebuffer {
            // Boot framebuffer mode: the same 28 byte record goes to
            // opt/org.secant/gpu-fb, and the model accepts it only at BAR 0.
            // etc/ramfb is not published, so the firmware sees one display.
            bootFramebuffer.onWarning = { message in
                print("[v2] \(message)")
            }
            device.addFile(BootFramebufferConfig.fwCfgName,
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               bootFramebuffer.configure(contents)
                           })
            print("[v2] fw_cfg: \(BootFramebufferConfig.fwCfgName) \(RamFBConfig.byteCount) bytes"
                  + " (writable, XR24, BAR 0)")
        } else {
            let ramfb = RamFB(memory: memory)
            ramfb.onWarning = { message in
                print("[v2] \(message)")
            }
            device.addFile("etc/ramfb",
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               ramfb.configure(contents)
                           })
            print("[v2] fw_cfg: etc/ramfb \(RamFBConfig.byteCount) bytes (writable, XR24)")
            ramFB = ramfb
        }
        if let size = options.displaySize {
            device.addFile(RamFBDisplaySize.fwCfgName,
                           contents: RamFBDisplaySize.fwCfgContents(of: size))
            print("[v2] fw_cfg: \(RamFBDisplaySize.fwCfgName) \(size.width)x\(size.height)")
        }
        screenshot.configure(ramfb: ramFB, path: options.screenshotPath)
        fwCfg = device
    }

    // -- 6d. NVMe (V4c): a second disk on MSI-X ---------------------------
    var nvmeDescriptor: Int32 = -1
    /// V4e: kept so that a warm reset can reach the controller's queues.
    var nvmeController: NVMeController?
    if let nvmePath = options.nvmePath {
        let flags = options.nvmeReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(nvmePath, flags)
        guard descriptor >= 0 else {
            fail("cannot open \(nvmePath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            fail("fstat on \(nvmePath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            fail("--nvme expects a regular file, \(nvmePath) is not one")
        }
        guard status.st_size > 0, status.st_size % 512 == 0 else {
            close(descriptor)
            fail("NVMe image \(nvmePath) is \(status.st_size) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        nvmeDescriptor = descriptor
        do {
            let serial = URL(fileURLWithPath: nvmePath).lastPathComponent
            let controller = try NVMeController(fileDescriptor: descriptor,
                                                 readOnly: options.nvmeReadOnly,
                                                 memory: memory, serial: serial)
            // hv_gic.h: "@param intid Interrupt identifier for the message
            // based SPI." The GICv2m frame the MADT publishes (base 80, 64
            // vectors) makes Linux compose messages with data = the INTID
            // itself, so the model's payload goes through unchanged; the
            // observed value is 80 for the first vector (see the trace).
            nonisolated(unsafe) var tracedMSIMessages = 0
            controller.connectMSI { address, intid in
                if tracedMSIMessages < 8 {
                    tracedMSIMessages += 1
                    print("[v2] nvme MSI: address=\(hex(address)) data(=INTID)=\(intid)")
                }
                let result = hv_gic_send_msi(address, intid)
                if result != 0 {
                    FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                        + hex(address) + ", intid \(intid)) failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n").utf8))
                }
            }
            pciBridge.attach(controller, slot: 2)
            nvmeController = controller
            print("[v2] nvme: \(nvmePath) \(status.st_size / 1024 / 1024) MiB"
                  + " (\(status.st_size / 512) blocks, serial \(serial),"
                  + " \(options.nvmeReadOnly ? "read-only" : "read-write")), slot 2, MSI-X")
        } catch {
            close(descriptor)
            fail("NVMe controller setup failed: \(error)")
        }
    }

    // Virtio-pci MSI-X messages. The guest writes the INTID into the table, so
    // the data goes to the GIC unchanged, as for NVMe.
    let virtioMSISink: (UInt64, UInt32) -> Void = { address, data in
        let result = hv_gic_send_msi(address, data)
        if result != 0 {
            FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                + hex(address) + ", intid \(data)) failed with "
                + hex32(UInt32(bitPattern: result)) + "\n").utf8))
        }
    }

    var blockBackend: VirtioBlockBackend?
    /// V4e: the transport, so that a warm reset can return it to deviceStatus 0.
    var virtioPCIDevice: VirtioPCIDevice?
    var usbController: XHCIController?
    var usbKeyboard: USBKeyboard?
    var usbTablet: USBTablet?
    var usbCDROMDescriptor: Int32 = -1
    // The host side of the USB network: SecantNAT, run on its own thread.
    var usbNetwork: SecantNetwork?
    if options.usbCDROMPath != nil || options.usbInput || options.usbNet {
        let controller = XHCIController(memory: memory)

        // The guest picks the vector and INTID when it programs the MSI-X
        // table; the numbers below only say which of the GICv2m frame's vectors
        // the model expects it to choose (NVMe first, xHCI next when both are
        // present), so the log can be compared against the guest's choice.
        let vector = nvmeDescriptor >= 0 ? UInt32(1) : UInt32(0)
        let intid = msiINTIDBase + vector
        controller.connectMSI { address, data in
            let result = hv_gic_send_msi(address, data)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_gic_send_msi(address "
                    + hex(address) + ", intid \(data)) failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n").utf8))
            }
        }

        // A ring slot the guest is still writing is re-read shortly after the
        // doorbell or poll gave up on it. An OUT endpoint would otherwise wait
        // for the guest's next doorbell and an IN one for the device, which
        // leaves a torn CBW or read stuck until the guest times out. The
        // executor is the one the BOT device uses and for the same reason: run
        // `body` off the locking thread, under `dataAbortLock`, so a re-read can
        // never touch the controller while a warm reset is putting it back.
        // A re-read that a reset overtook finds the endpoint or slot gone and
        // does nothing.
        controller.retryScheduler = { body in
            DispatchQueue.global().asyncAfter(deadline: .now() + .microseconds(200)) {
                dataAbortLock.withLock { body() }
            }
        }
        pciBridge.attach(controller, slot: 3)

        // Every device sits on a USB 2 root port. The model's keyboard and
        // tablet are full speed devices (the guest reports `full-speed`), and a
        // USB 2 port accepts them, so the port is described by its generation
        // and not by the link speed of the device behind it.
        // Port 1 keyboard, 2 tablet, 3 CD-ROM.
        var port = 1
        if options.usbInput {
            let keyboard = USBKeyboard()
            let tablet = USBTablet()
            controller.attach(keyboard, port: 1)
            controller.attach(tablet, port: 2)
            usbKeyboard = keyboard
            usbTablet = tablet
            port = 3
            print("[v2] usb: keyboard on port 1 (full speed), absolute pointer"
                  + " tablet on port 2 (full speed), HID")
        }
        if let isoPath = options.usbCDROMPath {
            // Read only: the ISO is never written to. SCSICDROM through
            // USBMassStorageBOT gives the guest a plain SCSI CD-ROM.
            let descriptor = open(isoPath, O_RDONLY)
            guard descriptor >= 0 else {
                fail("cannot open \(isoPath): errno \(errno)")
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                close(descriptor)
                fail("fstat on \(isoPath) failed")
            }
            guard (status.st_mode & S_IFMT) == S_IFREG else {
                close(descriptor)
                fail("--usb-cdrom expects a regular file, \(isoPath) is not one")
            }
            do {
                let media = try SCSICDROM(fileDescriptor: descriptor)
                let bot = USBMassStorageBOT(media: media)
                // The device announces host-bound data from whatever thread
                // queued it. Running the resulting poll under `dataAbortLock`
                // keeps it out of a warm reset, which holds the same lock while
                // it puts the controller back; the announcement is already
                // asynchronous, so a vCPU that holds the lock can still make
                // one without deadlocking on itself.
                bot.notificationExecutor = { body in
                    DispatchQueue.global().async {
                        dataAbortLock.withLock { body() }
                    }
                }
                controller.attach(bot, port: port)
                usbCDROMDescriptor = descriptor
                print("[v2] usb-cdrom: \(isoPath) \(status.st_size / 1024) KiB"
                      + " (\(status.st_size / Int64(SCSICDROM.sectorSize)) sectors of"
                      + " \(SCSICDROM.sectorSize) bytes, read-only), port \(port)")
                port += 1
            } catch {
                close(descriptor)
                fail("USB CD-ROM setup failed: \(error)")
            }
        }
        if options.usbNet {
            // The adapter's own address is the one the guest reports; the host
            // side is the SecantNAT gateway, which the NAT answers for itself.
            let device = USBNCMDevice(guestMACAddress: [0x52, 0x54, 0x00, 0x12, 0x34, 0x56])
            // SecantNAT's replies come from its own thread: hand them to the
            // device, which announces them through the executor below.
            do {
                let network = try SecantNetwork(onFrame: { [weak device] frame in
                    device?.receive(frame: frame)
                })
                device.onTransmit = { frame in network.send(frame: frame) }
                usbNetwork = network
            } catch {
                fail("USB network setup failed: \(error)")
            }
            // The announcement runs off the thread that queued the frame, under
            // `dataAbortLock`, the same rule the mass-storage device follows, so
            // a poll never touches the controller while a warm reset is putting
            // it back.
            device.notificationExecutor = { body in
                DispatchQueue.global().async {
                    dataAbortLock.withLock { body() }
                }
            }
            controller.attach(device, port: port)
            port += 1
            print("[v2] usb-net: USB CDC-NCM on port \(port - 1) (full speed),"
                  + " guest MAC 52:54:00:12:34:56, SecantNAT on 10.0.2.0/24")
        }
        usbController = controller
        print("[v2] xhci: PCI slot 3, one \(XHCIController.barSize) byte BAR,"
              + " MSI-X (expected vector \(vector), INTID \(intid); the guest"
              + " chooses the table entry),"
              + " \(XHCIController.portCount) USB 2 ports")
    }

    if ProcessInfo.processInfo.environment["VMM_TRACE_XHCI"] != nil {
        xhciTraceEnabled = true
        print("[v2] tracing the xHCI BAR: the guest's BAR assignment is logged,"
              + " then every access to the \(hex(XHCIController.barSize)) byte window")
    }

    if diskDescriptor >= 0 {
        do {
            let backend = try VirtioBlockBackend(fileDescriptor: diskDescriptor,
                                                 readOnly: options.diskReadOnly,
                                                 memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory)
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 1)
            blockBackend = backend
            virtioPCIDevice = device
            print("[v2] virtio-blk: slot 1, INTx pin A -> SPI"
                  + " \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1))"
                  + " (INTID \(32 + pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1)))")
        } catch {
            fail("virtio-blk backend setup failed: \(error)")
        }
    }

    // -- 7b. virtio-gpu (V4f): a 2D display on PCI slot 4 -----------------
    var virtioGPUBackend: VirtioGPU?
    var virtioGPUPCIDevice: VirtioPCIDevice?
    if let size = options.virtioGPUSize {
        let backend = VirtioGPU(width: size.width, height: size.height, memory: memory)
        let device = VirtioPCIDevice(backend: backend, memory: memory, bootFramebuffer: bootFramebuffer)
        device.connectMSI(virtioMSISink)
        pciBridge.attach(device, slot: 4)
        virtioGPUBackend = backend
        virtioGPUPCIDevice = device
        screenshot.attach(gpu: backend)
        screenshot.attach(bootFramebuffer: bootFramebuffer)
        // Slot 4 shares the swizzle of slot 0, so pin A lands on SPI 3 (INTID 35), the
        // same line the ACPI _PRT and the device tree name for it.
        let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 4, pin: 1)
        print("[v2] virtio-gpu: slot 4, preferred \(size.width)x\(size.height),"
              + " INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
        if bootFramebuffer != nil {
            print("[v2] virtio-gpu: BAR 0 is the 16 MiB boot framebuffer (prefetchable),"
                  + " registers on BAR 2")
        }
    }

    // -- 7c. virtio-console (V4f): the clipboard port on PCI slot 6 -------
    var virtioConsoleBackend: VirtioConsole?
    var virtioConsolePCIDevice: VirtioPCIDevice?
    if options.clipboard {
        let backend = VirtioConsole(memory: memory)
        let device = VirtioPCIDevice(backend: backend, memory: memory)
        device.connectMSI(virtioMSISink)
        pciBridge.attach(device, slot: 6)
        // The bridge answers `send` by asking the transport to service port 1's
        // receive queue. The device is kept by `Devices`, so the weak capture holds.
        backend.requestService = { [weak device] index in device?.serviceQueueFromHost(index: index) }
        virtioConsoleBackend = backend
        virtioConsolePCIDevice = device
        // The bridge keeps itself alive through its timer and the console callback.
        _ = ClipboardBridge(console: backend)
        let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 6, pin: 1)
        print("[v4f] virtio-console: clipboard port slot 6")
        print("[v4f] virtio-console: INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
    }
    // -- 7c. virtio-fs (V4f): a host directory on PCI slot 5 --------------
    var virtioFSBackend: VirtioFS?
    var virtioFSPCIDevice: VirtioPCIDevice?
    if let sharePath = options.sharePath {
        do {
            let backend = try VirtioFS(shareRoot: sharePath, readOnly: options.shareReadOnly, memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory)
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 5)
            virtioFSBackend = backend
            virtioFSPCIDevice = device
        } catch {
            fail("virtio-fs: cannot open the shared directory \(sharePath): \(error)")
        }
        // Slot 5 has the swizzle of slot 1 (the same four-slot cycle), so pin A
        // shares SPI \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 5, pin: 1)) with
        // virtio-blk; the _PRT and the interrupt map cover slot 5 the same way.
        print("[v4f] virtio-fs: \(sharePath) tag=share slot 5"
              + (options.shareReadOnly ? " read-only" : "")
              + " INTx pin A -> SPI \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 5, pin: 1))")
    } else if options.shareReadOnly {
        fail("--share-readonly needs --share <dir>")
    }

    let devices = Devices(pl011: pl011, pci: pciBridge, blockBackend: blockBackend,
                          diskDescriptor: diskDescriptor, flash: flash,
                          variableStore: variableStore, rtc: rtc, fwCfg: fwCfg, memory: memory,
                          firmwareMode: firmwareMode,
                          usbController: usbController, usbKeyboard: usbKeyboard,
                          usbTablet: usbTablet,
                          ramFB: ramFB, virtioPCI: virtioPCIDevice, nvme: nvmeController,
                          virtioGPUPCI: virtioGPUPCIDevice,
                          virtioConsolePCI: virtioConsolePCIDevice,
                          virtioFSPCI: virtioFSPCIDevice,
                          bootFramebuffer: bootFramebuffer)

    // -- 8. Threads -------------------------------------------------------
    makeTerminalRaw()
    installSignalHandlers()

    let entryPC = firmwareMode ? 0 : kernelEntryAddress
    let dtbEntryAddress = dtbAddress

    // One thread per vCPU: hv_vcpu_create and hv_vcpu_run must run on the
    // thread that owns the vCPU, so the whole life of a vCPU stays here.
    var vcpuThreads: [pthread_t] = []
    vcpuThreads.reserveCapacity(options.cpuCount)
    for index in 0 ..< options.cpuCount {
        let thread = startThread {
            let code = runVirtualCPU(index: index, entryPC: entryPC,
                                     dtbAddress: dtbEntryAddress, devices: devices)
            control.recordExit(index: index, code: code)
            // A vCPU that stopped on its own (SYSTEM_OFF, a fatal fault) takes the
            // whole machine down; the others leave hv_vcpu_run through the kick.
            //
            // A failure is also recorded against the reset barrier: a reset that
            // another vCPU asks for before the exit request is seen must not wait
            // for a thread that is gone.
            if code != 0 {
                control.noteVCpuFailure(index)
            }
            control.requestExit()
        }
        vcpuThreads.append(thread)
    }
    let stdinThreadID = startThread {
        readStandardInput(pl011: pl011, keyboard: devices.usbKeyboard)
    }
    // `--control-fifo` needs the USB devices, so it only starts with `--usb-input`.
    var controlThreadID: pthread_t?
    if let path = options.controlFIFOPath {
        if let keyboard = devices.usbKeyboard, let tablet = devices.usbTablet {
            let descriptor = openControlFIFO(path: path)
            let ramFB = devices.ramFB
            controlThreadID = startThread {
                readControlFIFO(descriptor: descriptor, keyboard: keyboard,
                                tablet: tablet, ramFB: ramFB)
            }
            print("[ctl] control FIFO \(path)")
        } else {
            print("[ctl] --control-fifo needs --usb-input; ignored")
        }
    }

    // `--window`: the display window opens on the main thread, where AppKit
    // runs. Its frames come through a gate that closes before guest RAM is
    // unmapped at the end of the run.
    let displayFrames: DisplayFrameGate? = options.window
        ? DisplayFrameGate(ramFB: devices.ramFB, gpu: virtioGPUBackend,
                           bootFramebuffer: devices.bootFramebuffer,
                           isPaused: { control.isResetRequested })
        : nil
    if let displayFrames {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                DisplayWindowController.open(
                    captureSource: { displayFrames.capture(into: $0) },
                    keyboard: devices.usbKeyboard, tablet: devices.usbTablet,
                    onStop: { control.requestExit() })
            }
        }
        print("[ui] --window: display window open, input \(devices.usbKeyboard == nil ? "off" : "on")")
    }

    // -- 9. Orchestrate ----------------------------------------------------
    //
    // Two waiting states. Normally the loop only watches for the exit request
    // (and SIGUSR1). A PSCI SYSTEM_RESET, however, sets the reset request and
    // every vCPU leaves hv_vcpu_run; the loop then waits for the last arrival,
    // puts the machine back on this thread and releases the barrier.
    //
    // The reset still runs under `dataAbortLock`, even though no vCPU is in a
    // data abort at that point: it keeps the reset single-caller against the
    // data-abort path, as the device models require.
    //
    // Two input paths run on their own threads and are *not* serialised by that
    // lock, so each is safe through its own device locks instead:
    //
    // - The stdin thread calls `pl011.receive`, which takes only the PL011's
    //   own lock, so a keystroke can land in the middle of the reset. What makes
    //   that harmless is the order, not the lock. The GIC is reset first and
    //   every step after it only settles state inside one device model, so the
    //   line a late `receive` asserts is tracked by the PL011 itself and reaches
    //   a GIC that is already fresh; the byte is either kept as input for the
    //   new boot or dropped by `PL011.reset()` when that step comes after it.
    //
    // - The same thread can also call `pressOnKeyboard`, which queues reports on
    //   `USBKeyboard` and lets the controller poll them. `USBKeyboard` guards
    //   its queue with its own lock, and the poll (`XHCIController.pollDevice`)
    //   runs under the controller's lock, so a report is either queued before
    //   the xHCI reset and dropped by `USBKeyboard.reset()`/`XHCIController.reset()`,
    //   or queued after it as input for the new boot. The device announces the
    //   data from its own thread, but the VMM installs an executor that takes
    //   `dataAbortLock` before polling, and an announcement overtaken by a reset
    //   is dropped by the device's generation counter.
    //
    // Neither case can leave a device or RAM in a half-reset state.
    let started = monotonicNanos()
    var resetGuard = WarmResetLoopGuard()
    var resetCount = 0
    // Everything a boot loader writes into RAM, so that a warm reset can put
    // it back: the device tree always, the kernel and initrd in --kernel mode.
    let bootImages = BootImages(deviceTree: deviceTree, dtbAddress: dtbAddress,
                                kernel: kernelData, kernelAddress: kernelData == nil ? nil : kernelEntryAddress,
                                initrd: initrdData, initrdAddress: initrdAddress)
    orchestrate: while !control.shouldExit && signalReceived == 0 {
        if control.isResetRequested {
            // Drop a screenshot that was asked for during the reset: the frame
            // buffer is about to be released, so a frame written now would be
            // the previous boot's, or nothing at all.
            _ = pendingScreenshot.consume()

            // No vCPU runs from here until finishReset(), so nothing can touch
            // the devices or the GIC while they are being put back. The wait is
            // polled rather than a condition wait: a vCPU that stops for the
            // signal never arrives, and the run has to be able to end.
            //
            // A vCPU that stopped for good can never arrive either. Waiting for
            // it would spin here for ever, so that case ends the run as a
            // failure — the same rule as any other vCPU failure: one vCPU
            // stopping takes the whole machine down.
            barrier: while true {
                switch control.resetBarrierOutcome {
                case .failed:
                    print("[v4e] warm reset abandoned: a vCPU stopped for good before the"
                          + " barrier, so the machine cannot be put back")
                    control.setExitCode(1)
                    break orchestrate
                case .satisfied:
                    break barrier
                case .waiting:
                    if control.shouldExit || signalReceived != 0 {
                        break orchestrate
                    }
                }
                usleep(1000)
            }

            // The guard is consulted before anything is put back, so a firmware
            // that resets in a loop ends the run instead of restarting for ever.
            let mayReboot = resetGuard.allowReset(at: monotonicNanos())
            guard mayReboot else {
                print("[v4e] warm reset refused: \(resetGuard.resetsInWindow) resets"
                      + " within \(resetGuard.window / 1_000_000_000) s, treating this as a"
                      + " reset loop and stopping the VMM")
                control.setExitCode(1)
                break orchestrate
            }

            resetCount += 1
            print("[v4e] warm reset #\(resetCount)")

            dataAbortLock.withLock {
                performWarmReset(devices: devices, images: bootImages)
            }
            control.resetPhases()
            control.finishReset()
            continue orchestrate
        }

        usleep(10_000)
        // SIGUSR1 only sets a flag; the frame is written here, off the signal
        // handler, so that ImageIO never runs inside it.
        if pendingScreenshot.consume() {
            if let line = screenshot.writeFrame(reason: "SIGUSR1") {
                print(line)
            }
        }
        if pendingStateDump.consume() {
            performStateDump(memory: devices.memory)
        }
    }
    let elapsed = monotonicNanos() - started

    control.requestExit()
    control.kickAllVCpus()
    restoreTerminal()

    for thread in vcpuThreads {
        pthread_join(thread, nil)
    }
    pthread_join(stdinThreadID, nil)
    if let controlThreadID {
        pthread_join(controlThreadID, nil)
    }
    // The display window stops reading guest RAM here, before it is unmapped.
    displayFrames?.close()

    // The last frame is written once the vCPUs have stopped, while guest RAM
    // is still mapped: the frame buffer lives in guest RAM, so this has to
    // happen before the teardown below pulls it out from under ImageIO.
    if screenshot.writeFrame(reason: "exit") != nil {
        // The line is printed below, with the rest of the summary.
    }

    if nvmeDescriptor >= 0 {
        close(nvmeDescriptor)
    }
    if usbCDROMDescriptor >= 0 {
        close(usbCDROMDescriptor)
    }
    usbNetwork?.stop()

    hv_vm_destroy()
    munmap(ramPointer, Int(ramSize))
    if let firmwareMapping {
        // munmap needs the same length; it was rounded up to a page when mapped.
        munmap(firmwareMapping, Int(firmwareMappedSize))
    }
    if diskDescriptor >= 0 {
        close(diskDescriptor)
    }
    if let variableStore {
        _ = fsync(variableStore.descriptor)
        close(variableStore.descriptor)
    }

    if let summary = screenshot.summary() {
        print("[v2] screenshot: \(summary)")
    }
    if let virtioGPUBackend {
        print("[v2] \(virtioGPUBackend.summary())")
    }
    if let virtioConsoleBackend {
        print("[v4f] \(virtioConsoleBackend.summary())")
    }
    if let virtioFSBackend {
        print("[v4f] \(virtioFSBackend.summary())")
    }
    if let varsFlashMapping {
        print("[v2] vars flash mapping: \(varsFlashMapping.summary())")
    }

    let exitCode = control.currentExitCode()
    print("")
    print("[v2] stopped after \(String(format: "%.2f", Double(elapsed) / 1e9)) s: \(control.summary())")
    for line in control.perVCpuSummary() {
        print("[v2] \(line)")
    }
    if let variableStore {
        print("[v2] variable store: \(variableStore.summary())")
    }
    if let pmu = control.performanceMonitorSummary() {
        print("[v2] \(pmu)")
    }
    printMMIOStatistics()
    if signalReceived != 0 {
        exit(128 + signalReceived)
    }
    exit(exitCode)
}

// MARK: - Signals

nonisolated(unsafe) private var signalHandlerInstalled = false

private func installSignalHandlers() {
    guard !signalHandlerInstalled else { return }
    signalHandlerInstalled = true
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { number in
        signalReceived = number
    }
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGALRM] {
        sigaction(number, &action, nil)
    }
    // SIGUSR1 asks for a screenshot; it must not stop the VMM, so it is
    // handled separately from the signals that do.
    var userAction = sigaction()
    userAction.__sigaction_u.__sa_handler = { _ in
        pendingScreenshot.raise()
    }
    sigemptyset(&userAction.sa_mask)
    userAction.sa_flags = 0
    sigaction(SIGUSR1, &userAction, nil)
    // SIGUSR2 asks for a vCPU state dump, handled the same way: a flag only.
    var dumpAction = sigaction()
    dumpAction.__sigaction_u.__sa_handler = { _ in
        pendingStateDump.raise()
    }
    sigemptyset(&dumpAction.sa_mask)
    dumpAction.sa_flags = 0
    sigaction(SIGUSR2, &dumpAction, nil)
    atexit {
        restoreTerminal()
    }
}

// MARK: - Standard input

/// Terminal input thread: raw byte stream into the PL011 receive FIFO.
/// Ctrl-] (0x1D) asks the VMM to stop.
///
/// With `--usb-input` the same bytes are also pressed on the USB keyboard, so a
/// key reaches edk2's USB console as well as its serial console. A
/// `TerminalKeyDecoder` folds the escape sequences a terminal sends for the
/// arrow and editing keys, so one arrow press arrives as one key instead of
/// Escape, `[` and a shifted letter. Each key is pressed and released so that
/// the next one arrives as a fresh report; a short pause leaves room for the
/// guest's interrupt endpoint to collect it.
private func readStandardInput(pl011: PL011, keyboard: USBKeyboard?) {
    defer { restoreTerminal() }

    var buffer = [UInt8](repeating: 0, count: 256)
    var decoder = TerminalKeyDecoder()
    readLoop: while !control.shouldExit && signalReceived == 0 {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 100)
        if ready < 0 {
            if errno == EINTR { continue }
            break readLoop
        }
        if ready == 0 { continue }

        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count <= 0 {
            // EOF (e.g. stdin connected to /dev/null) or a read error: the
            // guest keeps running without console input.
            break readLoop
        }
        for index in 0 ..< count {
            let byte = buffer[index]
            // One key press takes tens of milliseconds, so an exit request or a
            // Ctrl-] that arrives mid-chunk has to be seen between keys rather
            // than after the whole burst.
            if control.shouldExit || signalReceived != 0 {
                break readLoop
            }
            if byte == 0x1d {
                FileHandle.standardError.write(Data("[v2] Ctrl-] received, stopping\n".utf8))
                control.requestExit()
                control.kickAllVCpus()
                break readLoop
            }
            // The UART model holds 32 bytes; pace the feed so that a burst
            // (pasted line) is not lost while the guest drains the FIFO.
            if index > 0 {
                usleep(300)
            }
            control.noteInput()
            pl011.receive(byte)
            if let keyboard, let key = decoder.feed(byte) {
                pressOnKeyboard(key, keyboard: keyboard)
            }
        }
        // The chunk ends here: a lone Escape now confirms, and an unfinished
        // sequence waits for the next chunk.
        if let keyboard, let key = decoder.flush() {
            pressOnKeyboard(key, keyboard: keyboard)
        }
    }
}

/// Types one key on the USB keyboard as a press followed by a release, with
/// every modifier the key names held around it.
///
/// The keyboard queue holds state *changes*, so pressing without releasing
/// would leave the key down and the same character could not be typed twice.
/// `USBKeymap.pressSequence` decides the order: modifiers down (control, shift,
/// alt, meta), the key down and up, then the modifiers up in reverse. The
/// interrupt interval is cosmetic in this model (the guest's TD is completed by
/// the data-ready callback), so the pause is only there to let the guest collect
/// both reports before the next key.
private func pressOnKeyboard(_ key: USBKeymap.Key, keyboard: USBKeyboard) {
    var releasing = false
    for stroke in USBKeymap.pressSequence(for: key) {
        // Hold the whole chord for one interval before the first release, so
        // the guest has collected every part of it, then pause after the last
        // release before the next key.
        if !stroke.down && !releasing {
            releasing = true
            usleep(20_000)
        }
        if stroke.down {
            keyboard.keyDown(usage: stroke.usage)
        } else {
            keyboard.keyUp(usage: stroke.usage)
        }
    }
    usleep(20_000)
}

// MARK: - Control FIFO

/// Opens `--control-fifo`, creating the FIFO with mkfifo when it is missing. It
/// is opened O_RDWR, so a writer closing its end never makes the reader see
/// end-of-file.
private func openControlFIFO(path: String) -> Int32 {
    var status = stat()
    if stat(path, &status) == 0 {
        guard (status.st_mode & S_IFMT) == S_IFIFO else {
            fail("--control-fifo \(path) exists and is not a FIFO")
        }
    } else if mkfifo(path, 0o600) != 0 {
        fail("cannot create control FIFO \(path): errno \(errno)")
    }
    let descriptor = open(path, O_RDWR)
    guard descriptor >= 0 else {
        fail("cannot open control FIFO \(path): errno \(errno)")
    }
    return descriptor
}

/// Reads control commands from the FIFO, one per line, until the VMM stops.
///
/// Like the stdin thread, it calls the keyboard and the tablet directly: both
/// take their own locks, so no lock is held here across a command.
private func readControlFIFO(descriptor: Int32, keyboard: USBKeyboard,
                             tablet: USBTablet, ramFB: RamFB?) {
    defer { close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 256)
    var pending: [UInt8] = []
    /// The last pointer position sent, so a click without coordinates lands
    /// where the pointer already is.
    var pointer: (x: UInt16, y: UInt16) = (0, 0)
    readLoop: while !control.shouldExit && signalReceived == 0 {
        var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pollDescriptor, 1, 100)
        if ready < 0 {
            if errno == EINTR { continue }
            break readLoop
        }
        if ready == 0 { continue }

        let count = read(descriptor, &buffer, buffer.count)
        if count <= 0 { break readLoop }
        pending.append(contentsOf: buffer[0..<count])
        while let newline = pending.firstIndex(of: 0x0A) {
            var line = String(decoding: pending[..<newline], as: UTF8.self)
            pending.removeFirst(newline + 1)
            if line.hasSuffix("\r") { line.removeLast() }
            runControlLine(line, pointer: &pointer, keyboard: keyboard,
                           tablet: tablet, ramFB: ramFB)
            if control.shouldExit || signalReceived != 0 { break readLoop }
        }
    }
}

/// Runs one line of the control FIFO. Blank lines and comments are skipped; a
/// malformed line prints `[ctl] ignored` and never stops the VMM.
private func runControlLine(_ line: String, pointer: inout (x: UInt16, y: UInt16),
                            keyboard: USBKeyboard, tablet: USBTablet, ramFB: RamFB?) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.hasPrefix("#") { return }
    guard let command = ControlCommand.parse(line) else {
        print("[ctl] ignored: \(line)")
        return
    }
    switch command {
    case let .key(modifiers, usage):
        // Each step is held for about 20 ms, so the guest collects every report.
        for stroke in ControlCommand.keyStrokes(modifiers: modifiers, usage: usage) {
            if stroke.down {
                keyboard.keyDown(usage: stroke.usage)
            } else {
                keyboard.keyUp(usage: stroke.usage)
            }
            usleep(20_000)
        }

    case let .hold(milliseconds):
        holdControl(milliseconds: milliseconds)

    case let .type(text):
        // Every byte must have a key, or nothing is typed at all.
        let keys = text.utf8.map { USBKeymap.key(for: $0) }
        guard keys.allSatisfy({ $0 != nil }) else {
            print("[ctl] ignored: \(line)")
            return
        }
        for key in keys.compactMap({ $0 }) {
            pressOnKeyboard(key, keyboard: keyboard)
        }

    case let .move(position):
        pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)

    case let .click(button, position):
        if let position {
            pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)
        }
        clickPointer(button, at: pointer, tablet: tablet)

    case let .doubleClick(position):
        if let position {
            pointer = movePointer(to: position, tablet: tablet, ramFB: ramFB)
        }
        clickPointer(.left, at: pointer, tablet: tablet)
        usleep(50_000)
        clickPointer(.left, at: pointer, tablet: tablet)
    }
}

/// Waits `milliseconds`, in steps, so that a stop request is seen during a long
/// hold.
private func holdControl(milliseconds: Int) {
    var remaining = milliseconds
    while remaining > 0 && !control.shouldExit && signalReceived == 0 {
        let step = min(remaining, 100)
        usleep(useconds_t(step * 1000))
        remaining -= step
    }
}

/// Moves the tablet pointer to a frame pixel. The frame is the ramfb one, or
/// 1024 by 768 when no frame is configured yet.
private func movePointer(to position: PointerPosition, tablet: USBTablet,
                         ramFB: RamFB?) -> (x: UInt16, y: UInt16) {
    var width = ControlCommand.defaultFrameWidth
    var height = ControlCommand.defaultFrameHeight
    if let config = ramFB?.config {
        width = Int(config.width)
        height = Int(config.height)
    }
    let (x, y) = ControlCommand.scaled(x: position.x, y: position.y,
                                       width: width, height: height)
    tablet.pointerMove(x: x, y: y, buttons: 0, wheel: 0)
    return (x, y)
}

/// Presses and releases one button at the pointer's position, about 30 ms apart.
private func clickPointer(_ button: PointerButton, at pointer: (x: UInt16, y: UInt16),
                          tablet: USBTablet) {
    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: button.mask, wheel: 0)
    usleep(30_000)
    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)
}

// MARK: - vCPU thread

/// System registers a PSCI CPU_ON target sees in their reset state. At reset
/// the MMU is off, no exception vector is installed, floating point is trapped
/// and the virtual timer is disabled. Only registers whose reset value is a
/// plain zero are listed: the architecture keeps reserved bits set in a few
/// others, and writing zero there is refused.
private let resetSystemRegisters: [(hv_sys_reg_t, UInt64)] = [
    (HV_SYS_REG_SCTLR_EL1, 0),
    (HV_SYS_REG_TTBR0_EL1, 0),
    (HV_SYS_REG_TTBR1_EL1, 0),
    (HV_SYS_REG_TCR_EL1, 0),
    (HV_SYS_REG_MAIR_EL1, 0),
    (HV_SYS_REG_AMAIR_EL1, 0),
    (HV_SYS_REG_VBAR_EL1, 0),
    (HV_SYS_REG_SP_EL0, 0),
    (HV_SYS_REG_SP_EL1, 0),
    (HV_SYS_REG_ELR_EL1, 0),
    (HV_SYS_REG_SPSR_EL1, 0),
    (HV_SYS_REG_CPACR_EL1, 0),
    (HV_SYS_REG_CONTEXTIDR_EL1, 0),
    (HV_SYS_REG_CNTKCTL_EL1, 0),
    (HV_SYS_REG_TPIDR_EL0, 0),
    (HV_SYS_REG_TPIDR_EL1, 0),
    (HV_SYS_REG_CNTV_CTL_EL0, 0),
    (HV_SYS_REG_CNTV_CVAL_EL0, 0),
]

/// V4f: the Hypervisor.framework name of each CPU-interface register that a
/// warm reset restores. Must be called by the vCPU's own thread.
private func hypervisorGICRegister(_ register: GICCPUInterfaceRegister) -> hv_gic_icc_reg_t {
    switch register {
    case .pmr: return HV_GIC_ICC_REG_PMR_EL1
    case .bpr0: return HV_GIC_ICC_REG_BPR0_EL1
    case .bpr1: return HV_GIC_ICC_REG_BPR1_EL1
    case .ap0r0: return HV_GIC_ICC_REG_AP0R0_EL1
    case .ap1r0: return HV_GIC_ICC_REG_AP1R0_EL1
    case .ctlr: return HV_GIC_ICC_REG_CTLR_EL1
    case .igrpen0: return HV_GIC_ICC_REG_IGRPEN0_EL1
    case .igrpen1: return HV_GIC_ICC_REG_IGRPEN1_EL1
    case .sre1: return HV_GIC_ICC_REG_SRE_EL1
    }
}

/// V4f: reads the restorable CPU-interface registers of `vcpu`. Must be called
/// by the vCPU's own thread, before the vCPU first runs.
private func snapshotGICCPUInterface(vcpu: hv_vcpu_t, index: Int) -> GICCPUInterfaceSnapshot {
    var snapshot = GICCPUInterfaceSnapshot()
    for register in GICCPUInterfaceRegister.restoreOrder {
        var value: UInt64 = 0
        let result = hv_gic_get_icc_reg(vcpu, hypervisorGICRegister(register), &value)
        if result == 0 {
            snapshot[register] = value
        } else {
            print("[v4f] vCPU \(index): ICC \(register.name) snapshot failed \(result)")
        }
    }
    return snapshot
}

/// V4f: writes a snapshot back in `GICCPUInterfaceRegister.restoreOrder`. A
/// failed write is reported and the restore carries on; it must not stop the VMM.
private func restoreGICCPUInterface(vcpu: hv_vcpu_t, index: Int, snapshot: GICCPUInterfaceSnapshot) {
    for register in GICCPUInterfaceRegister.restoreOrder {
        guard let value = snapshot[register] else { continue }
        let result = hv_gic_set_icc_reg(vcpu, hypervisorGICRegister(register), value)
        if result != 0 {
            print("[v4f] vCPU \(index): ICC \(register.name) restore failed \(result)")
        }
    }
}

/// Creates, runs and destroys one vCPU. All of that happens on this thread, as
/// HVF requires. vCPU 0 is the boot CPU; the others stay off until PSCI CPU_ON
/// names them, and go back to waiting when the guest issues CPU_OFF.
private func runVirtualCPU(index: Int, entryPC: UInt64, dtbAddress: UInt64,
                           devices: Devices) -> Int32 {
    var vcpu: hv_vcpu_t = 0
    var exitInfoPointer: UnsafeMutablePointer<hv_vcpu_exit_t>?
    guard hv_vcpu_create(&vcpu, &exitInfoPointer, nil) == 0, let exitInfo = exitInfoPointer else {
        fail("hv_vcpu_create failed for vCPU \(index)")
    }
    defer { hv_vcpu_destroy(vcpu) }
    control.setVCpu(index, id: vcpu)

    // One performance monitor per vCPU. Its registers only ever arrive here as
    // system register traps on this thread, so the model needs no sharing.
    let pmu = VirtualPMU()

    // Affinity: vCPU i is 0.0.i, i.e. 0x8000_0000 | i. The GIC routes
    // redistributors by MPIDR affinity and the value must be final before the
    // vCPU runs, so it is set here and never changed afterwards.
    let mpidr = 0x8000_0000 | UInt64(index)
    check("hv_vcpu_set_sys_reg(MPIDR_EL1)",
          hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, mpidr))

    // V4f: the PMU is advertised as PMUv3 (PMUVer 1).
    //
    // Windows' cdboot reads `PMCR_EL0` before it asks whether a PMU exists, so
    // advertising PMUVer 0 turned that read into an undefined instruction and
    // the boot application ended up in edk2's `b .` stub. Hypervisor.framework
    // accepts PMUVer 1 with EL2 disabled, and every PMU register access then
    // arrives as a system register trap, where the vCPU's `VirtualPMU` answers
    // it (a cycle counter and nothing else).
    let dfr0 = readSystemRegister(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1)
    let pmuVerOne = (dfr0 & ~UInt64(0xF << 8)) | UInt64(1 << 8)
    if pmuVerOne != dfr0 {
        check("hv_vcpu_set_sys_reg(ID_AA64DFR0_EL1.PMUVer=1)",
              hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1, pmuVerOne))
        if index == 0 {
            print("[v2] vCPU 0: ID_AA64DFR0_EL1 \(hex(dfr0)) -> \(hex(pmuVerOne))"
                  + " (PMUVer 1; EL2 stays disabled and PMU accesses trap to VirtualPMU)")
        }
    } else if index == 0 {
        print("[v2] vCPU 0: ID_AA64DFR0_EL1 already reports PMUVer 1 (\(hex(dfr0)))")
    }

    // hv_vcpu.h: while the VTimer mask is set the vCPU does not exit when the
    // timer expires. Clear it once at start-up so the very first expiry is
    // reported (and delivered by the GIC device).
    var vtimerMasked = true
    check("hv_vcpu_get_vtimer_mask", hv_vcpu_get_vtimer_mask(vcpu, &vtimerMasked))
    if index == 0 {
        print("[v2] vtimer mask at start: \(vtimerMasked)")
    }
    if vtimerMasked {
        check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
    }

    // V4f: the CPU-interface registers as they stand before the guest runs. A
    // warm reset does not put them back (hv_gic_reset leaves them alone), so
    // reset(to:x0:) writes these values back on this thread.
    let giccStartUp = snapshotGICCPUInterface(vcpu: vcpu, index: index)

    /// Places the vCPU at `entry` in EL1h with every interrupt masked, as the
    /// PSCI specification requires of a CPU_ON target.
    ///
    /// The system registers are cleared to their reset values as well. Linux
    /// brings a secondary CPU up with the MMU off and jumps to its physical
    /// address; a vCPU that has already run (hotplug offline, then online
    /// again) would otherwise keep the old TTBR/TCR and fetch through a stale
    /// translation, which faults at the physical entry address.
    func reset(to entry: UInt64, x0: UInt64) {
        for register in 0 ... 30 {
            writeRegister(vcpu, generalRegister(UInt64(register)), register == 0 ? x0 : 0)
        }
        writeRegister(vcpu, HV_REG_PC, entry)
        writeRegister(vcpu, HV_REG_CPSR, initialCPSR)

        for (which, value) in resetSystemRegisters {
            check("hv_vcpu_set_sys_reg(\(which))",
                  hv_vcpu_set_sys_reg(vcpu, which, value))
        }
        // An exit reason of VTIMER_ACTIVATED sets the mask; a fresh or restarted
        // CPU must see its own timer expiry, so clear it again.
        check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
        // A warm reset puts the PMU back to its reset values as well; the
        // registers live in the VMM, not in the vCPU, so HVF will not do it.
        pmu.reset()
        // V4f: the GIC CPU interface of this vCPU, back to its start-up values.
        restoreGICCPUInterface(vcpu: vcpu, index: index, snapshot: giccStartUp)
    }

    if index == 0 {
        reset(to: entryPC, x0: devices.firmwareMode ? 0 : dtbAddress)
        if devices.firmwareMode {
            print("[v2] vCPU 0: PC=\(hex(entryPC)) x0..x3=0 CPSR=\(hex(initialCPSR))")
        } else {
            print("[v2] vCPU 0: PC=\(hex(entryPC)) x0(dtb)=\(hex(dtbAddress)) CPSR=\(hex(initialCPSR))")
        }
        print("[v2] running (Ctrl-] stops the VMM)")
        print("")
        control.markRunning(0)
    } else {
        print("[v2] vCPU \(index): MPIDR=\(hex(mpidr)) waiting for PSCI CPU_ON")
        // A reset can arrive before this vCPU was ever started, in which case it
        // joins that barrier and comes back to wait for CPU_ON of the new boot.
        waiting: while true {
            switch control.waitForStart(index) {
            case .start(let entry, let context):
                reset(to: entry, x0: context)
                print("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry)) context=\(hex(context))")
                control.markRunning(index)
                break waiting
            case .reset:
                guard control.awaitResetBarrier(index) else { return 0 }
                continue waiting
            case .exit:
                return 0
            }
        }
    }

    return runVirtualCPUBoots(index: index, entryPC: entryPC, dtbAddress: dtbAddress,
                              vcpu: vcpu, exitInfo: exitInfo, devices: devices,
                              pmu: pmu, placeRegisters: reset)
}

/// One boot of a vCPU: run until the machine stops or asks for a warm reset,
/// then wait at the reset barrier and, once the machine has been put back,
/// initialise this vCPU's registers on its own thread and run again.
///
/// The registers are written here rather than by the orchestrator because HVF
/// only lets the owning thread touch its vCPU. vCPU 0 restarts at the reset
/// vector; the others go back to OFF, so the guest brings them up with PSCI
/// CPU_ON exactly as it does on a cold boot.
private func runVirtualCPUBoots(index: Int, entryPC: UInt64, dtbAddress: UInt64,
                                vcpu: hv_vcpu_t,
                                exitInfo: UnsafeMutablePointer<hv_vcpu_exit_t>,
                                devices: Devices,
                                pmu: VirtualPMU,
                                placeRegisters: (UInt64, UInt64) -> Void) -> Int32 {
    var lastReason = "none"
    var lastPC = entryPC
    var lastESR: UInt64 = 0
    var lastFAR: UInt64 = 0
    var lastIPA: UInt64 = 0
    var exitCode: Int32 = 0
    var consecutiveVTimerExits = 0

    boot: while true {
        var resetReady = false

        runLoop: while true {
            if control.shouldExit || signalReceived != 0 {
                break boot
            }
            if control.isResetRequested {
                resetReady = true
                break runLoop
            }
            // A state dump asked for by SIGUSR2. Read on this thread, the owner
            // of the vCPU, before the guest runs again; a parked dump holds the
            // vCPU in report() until the RAM has been written.
            if let round = stateRound, let generation = round.pending(for: index) {
                let text = collectVCPUState(vcpu, index: index, lastReason: lastReason,
                                            lastPC: lastPC, lastESR: lastESR,
                                            lastFAR: lastFAR, lastIPA: lastIPA)
                round.report(index: index, generation: generation, text: text)
            }
            let result = hv_vcpu_run(vcpu)
            guard result == 0 else {
                if control.shouldExit || signalReceived != 0 {
                    break boot
                }
                fail("hv_vcpu_run failed with \(hex32(UInt32(bitPattern: result)))"
                     + " on vCPU \(index) at PC=\(hex(readRegister(vcpu, HV_REG_PC)))")
            }

            let exit = exitInfo.pointee
            lastReason = exitReasonName(exit.reason)
            lastESR = exit.exception.syndrome
            lastFAR = exit.exception.virtual_address
            lastIPA = exit.exception.physical_address
            switch exit.reason {
            case HV_EXIT_REASON_EXCEPTION:
                consecutiveVTimerExits = 0
                let outcome = handleException(index, vcpu, syndrome: lastESR,
                                              virtualAddress: lastFAR, physicalAddress: lastIPA,
                                              devices: devices, pmu: pmu)
                lastPC = readRegister(vcpu, HV_REG_PC)
                switch outcome {
                case .stop:
                    break runLoop
                case .reset:
                    // PSCI SYSTEM_RESET: the machine is put back by the
                    // orchestrator while every vCPU waits at the barrier.
                    resetReady = true
                    break runLoop
                case .park:
                    // PSCI CPU_OFF: this vCPU becomes OFF and waits for the next
                    // CPU_ON. CPU 0 may be offlined the same way.
                    control.markOff(index)
                    switch control.waitForStart(index) {
                    case .start(let entry, let context):
                        placeRegisters(entry, context)
                        print("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry))"
                              + " context=\(hex(context))")
                        control.markRunning(index)
                        lastReason = "none"
                        lastPC = entry
                        consecutiveVTimerExits = 0
                    case .reset:
                        resetReady = true
                        break runLoop
                    case .exit:
                        break boot
                    }
                case .keepRunning:
                    break
                }

            case HV_EXIT_REASON_VTIMER_ACTIVATED:
                control.countVTimer(index)
                consecutiveVTimerExits += 1
                if index == 0, control.firstVTimerExit() {
                    print("[v2] virtual timer activated; the HVF GIC device delivers the"
                          + " EL1 virtual timer interrupt, so the timer mask is cleared immediately")
                }
                if consecutiveVTimerExits > 1000 {
                    print("[v2] virtual timer kept activating for 1000 consecutive exits;"
                          + " the guest never reprogrammed CNTV_CVAL_EL0, giving up")
                    lastPC = readRegister(vcpu, HV_REG_PC)
                    exitCode = 1
                    break runLoop
                }
                // hv_vcpu.h: the exit masks the timer automatically and the caller
                // is expected to make the guest interrupt pending; with the GIC
                // device the interrupt is delivered by the GIC itself, so the mask is
                // cleared again right away and the guest reprograms CNTV_CVAL_EL0
                // when it services the interrupt.
                check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
                lastPC = readRegister(vcpu, HV_REG_PC)

            case HV_EXIT_REASON_CANCELED:
                if control.shouldExit || signalReceived != 0 {
                    break boot
                }
                // kickAllVCpus() also cancels a vCPU that is about to start a
                // warm reset: it must not re-enter the guest.
                if control.isResetRequested {
                    resetReady = true
                    break runLoop
                }
                // A stray cancellation: resume the guest.
                continue

            default:
                lastPC = readRegister(vcpu, HV_REG_PC)
                print("[v2] unexpected exit on vCPU \(index): reason=\(lastReason)"
                      + " esr=\(hex(lastESR)) far=\(hex(lastFAR)) ipa=\(hex(lastIPA))"
                      + " pc=\(hex(lastPC))")
                exitCode = 1
                break boot
            }
        }

        guard resetReady else { break boot }
        // No vCPU enters hv_vcpu_run from here until the orchestrator has reset
        // the GIC and the devices and released the barrier.
        guard control.awaitResetBarrier(index) else { break boot }

        if index == 0 {
            placeRegisters(entryPC, devices.firmwareMode ? 0 : dtbAddress)
            print("[v4e] vCPU 0: restarted at PC=\(hex(entryPC))"
                  + (devices.firmwareMode ? " (reset vector)" : " (kernel entry)"))
            control.markRunning(0)
            lastReason = "none"
            lastPC = entryPC
            lastESR = 0
            lastFAR = 0
            lastIPA = 0
            consecutiveVTimerExits = 0
            continue boot
        }

        // Secondary: back to OFF, waiting for the guest's CPU_ON.
        awaitingStart: while true {
            switch control.waitForStart(index) {
            case .start(let entry, let context):
                placeRegisters(entry, context)
                print("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry)) context=\(hex(context))")
                control.markRunning(index)
                lastReason = "none"
                lastPC = entry
                lastESR = 0
                lastFAR = 0
                lastIPA = 0
                consecutiveVTimerExits = 0
                break awaitingStart
            case .reset:
                // Another reset arrived before this CPU was started again: join
                // that barrier too, then keep waiting to be switched on.
                guard control.awaitResetBarrier(index) else { break boot }
                lastReason = "none"
                continue awaitingStart
            case .exit:
                break boot
            }
        }
        continue boot
    }

    print("")
    print("[v2] vCPU \(index) last exit: \(lastReason) pc=\(hex(lastPC)) esr=\(hex(lastESR))"
          + " far=\(hex(lastFAR)) ipa=\(hex(lastIPA))")
    control.noteLastExit(index: index, reason: lastReason, pc: lastPC,
                         esr: lastESR, far: lastFAR, ipa: lastIPA)
    return exitCode
}

// MARK: - PSCI identity mapping

/// Resolves the MPIDR a guest passes to CPU_ON / AFFINITY_INFO to a vCPU index.
/// Linux hands over the `reg` value from the device tree, which is the bare
/// affinity (Aff0..Aff2) with no RES1 bit, while MPIDR_EL1 reads back as
/// 0x8000_0000 | Aff0, so both spellings are accepted.
private func vCpuIndex(forMPIDR mpidr: UInt64) -> Int? {
    let affinity = mpidr & 0x00ff_ffff
    let upper = mpidr & 0xff00_0000
    guard upper == 0 || upper == 0x8000_0000 else { return nil }
    guard affinity < UInt64(control.cpuCount) else { return nil }
    return Int(affinity)
}


// MARK: - Exceptions

private func handleException(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                             virtualAddress: UInt64, physicalAddress: UInt64,
                             devices: Devices, pmu: VirtualPMU) -> RunOutcome {
    let exceptionClass = (syndrome >> 26) & 0x3f

    switch exceptionClass {
    case 0x24:
        return handleDataAbort(index, vcpu, syndrome: syndrome, physicalAddress: physicalAddress,
                               devices: devices)
    case 0x16:
        return handleHVC(index, vcpu, firmwareMode: devices.firmwareMode)
    case 0x18:
        return handleSystemRegisterTrap(index, vcpu, syndrome: syndrome, pmu: pmu)
    case 0x01:
        return handleWaitForInterrupt(index, vcpu)
    default:
        let pc = readRegister(vcpu, HV_REG_PC)
        print("[v2] unhandled exception on vCPU \(index): EC="
              + String(format: "0x%llx", exceptionClass)
              + " esr=\(hex(syndrome)) far=\(hex(virtualAddress)) ipa=\(hex(physicalAddress))"
              + " pc=\(hex(pc))")
        return .stop
    }
}

/// EC 0x24: data abort from a lower exception level, taken because the
/// accessed IPA is not mapped. With ISV=1 the ESR carries the transfer
/// details needed to emulate the access.
///
/// Dispatch order: PL011, PL031, the two flash banks, then PCIe (ECAM and the
/// BARs inside the MMIO window), then anything else.
private func handleDataAbort(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                             physicalAddress: UInt64, devices: Devices) -> RunOutcome {
    control.countDataAbort(index)

    // The device models are not reentrant and, with several vCPUs, two threads
    // can fault on the same device at once. One lock around the whole path is
    // the simplest correct answer; performance can come later.
    return dataAbortLock.withLock {
        applyDataAbort(index, vcpu, syndrome: syndrome, physicalAddress: physicalAddress,
                       devices: devices)
    }
}

private func applyDataAbort(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                            physicalAddress: UInt64, devices: Devices) -> RunOutcome {
    let isValid = (syndrome >> 24) & 0x1
    let sizeAccess = (syndrome >> 22) & 0x3
    let transferRegister = (syndrome >> 16) & 0x1f
    let is64Bit = (syndrome >> 15) & 0x1
    let isWrite = (syndrome >> 6) & 0x1
    let width = 1 << Int(sizeAccess)
    let address = physicalAddress

    defer {
        let pc = readRegister(vcpu, HV_REG_PC)
        writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    }

    guard isValid == 1 else {
        // A write to the read-only mapped vars bank with ISV=0 could not be
        // emulated at all; the counter makes such a break visible in the
        // summary instead of it disappearing into the skip below.
        if devices.firmwareMode, address >= flashBase + flashBankSize,
           address < flashBase + 2 * flashBankSize {
            varsFlashMapping?.noteDataAbort(isWrite: isWrite == 1, validSyndrome: false)
        }
        print("[v2] data abort without a valid syndrome register (ISV=0) at \(hex(address));"
              + " skipping the instruction")
        return .keepRunning
    }

    let valueMask: UInt64 = width >= 8 ? ~0 : (UInt64(1) << (8 * width)) - 1

    func storeResult(_ value: UInt64) {
        guard isWrite == 0, transferRegister != 31 else { return }
        let registerValue = is64Bit == 1 ? value : (value & 0xffff_ffff)
        writeRegister(vcpu, generalRegister(transferRegister), registerValue)
    }

    func transferValue() -> UInt64 {
        if transferRegister == 31 {
            return 0  // XZR as the transfer register: writing zero
        }
        return readRegister(vcpu, generalRegister(transferRegister)) & valueMask
    }

    // -- PL011 ------------------------------------------------------------
    if address >= uartBase, address + UInt64(width) <= uartBase + uartSize {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        let offset = address - uartBase
        if isWrite == 1 {
            devices.pl011.write(offset: offset, size: width, value: transferValue())
        } else {
            storeResult(devices.pl011.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // -- PL031 RTC (firmware mode only) -----------------------------------
    if let rtc = devices.rtc, address >= rtcBase, address + UInt64(width) <= rtcBase + rtcSize {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        let offset = address - rtcBase
        if isWrite == 1 {
            rtc.write(offset: offset, size: width, value: transferValue())
        } else {
            storeResult(rtc.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // -- fw_cfg (V4a, firmware mode only) ---------------------------------
    if let fwCfg = devices.fwCfg, address >= fwCfgBase, address + UInt64(width) <= fwCfgBase + fwCfgSize {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        let offset = address - fwCfgBase
        if isWrite == 1 {
            let value = transferValue()
            if fwCfgTrace {
                traceFwCfgWrite(offset: offset, size: width, value: value,
                                memory: devices.memory)
            }
            fwCfg.write(offset: offset, size: width, value: value)
            if fwCfgTrace, offset == FwCfgRegister.dmaAddress || offset == FwCfgRegister.dmaAddressLower {
                traceFwCfgCompletion(address: lastDMATraceAddress, memory: devices.memory)
            }
        } else {
            let value = fwCfg.read(offset: offset, size: width)
            if fwCfgTrace {
                print("[v2] fw_cfg read +\(hex(offset)) size=\(width) -> \(hex(value))")
            }
            storeResult(value & valueMask)
        }
        return .keepRunning
    }

    // -- GIC MSI frame (V4a) ----------------------------------------------
    // The hypervisor normally consumes writes to the MSI frame itself, so an
    // access that reaches here means it did not: record the address and the
    // value, because they are the whole of the diagnosis.
    if fwCfgBootMode, address >= msiFrameBase, address < msiFrameBase + UInt64(max(msiRegionSizeValue, 1)) {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        let direction = isWrite == 1 ? "write" : "read"
        print("[v2] MSI frame \(direction): address=\(hex(address))"
              + " (frame+\(hex(address - msiFrameBase))) \(width) byte\(width == 1 ? "" : "s")"
              + " value=\(hex(isWrite == 1 ? transferValue() : 0))"
              + " offset=\(hex(address - msiFrameBase))")
        storeResult(0)
        return .keepRunning
    }

    // -- CFI flash bank 1 (firmware mode only) ----------------------------
    let flashBank1Base = flashBase + flashBankSize
    if let flash = devices.flash, address >= flashBank1Base,
       address + UInt64(width) <= flashBase + 2 * flashBankSize {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        // Only writes reach this branch while the read-only direct map is in
        // place; the counter records how much the mapping actually removed
        // and whether the abort carried a usable syndrome (ISV=1).
        varsFlashMapping?.noteDataAbort(isWrite: isWrite == 1, validSyndrome: isValid == 1)
        let offset = address - flashBank1Base
        if isWrite == 1 {
            if let changed = flash.write(offset: offset, size: width, value: transferValue()) {
                devices.variableStore?.commit(range: changed, contents: flash.contents)
            }
        } else {
            storeResult(flash.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // A write into the code bank (mapped read/execute only) is a stray write:
    // warn once and carry on with the next instruction.
    if devices.firmwareMode, address >= flashBase, address < flashBank1Base, isWrite == 1 {
        mmioStatistics.record(address, isWrite: true)
        if control.firstCodeWrite() {
            print("[v2] write to the code flash at \(hex(address)) ignored"
                  + " (the code area is mapped read/execute only)")
        }
        return .keepRunning
    }

    // -- PCIe (ECAM configuration space and the MMIO window) --------------
    let inECAM = address >= pcieECAMBase && address + UInt64(width) <= pcieECAMBase + pcieECAMSize
    let inMMIOWindow = address >= pcieMMIOBase && address + UInt64(width) <= pcieMMIOBase + pcieMMIOSize

    if inECAM || inMMIOWindow {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        if isWrite == 1 {
            // The BAR assignment is what tells the tracer where the controller
            // lives. Slot 3, function 0, BAR 0 is ECAM + (3 << 15) + 0x10.
            if xhciTraceEnabled,
               address == pcieECAMBase + (3 << 15) + 0x10,
               width == 4,
               let base = xhciBARAddress(from: transferValue()) {
                xhciTraceBase = base
                print("[v2] xhci BAR assigned at \(hex(base))..\(hex(base + XHCIController.barSize))")
            }
            if let base = xhciTraceBase, address >= base, address < base + XHCIController.barSize {
                FileHandle.standardError.write(Data(("[xhci] W \(hex(address - base)) w\(width)"
                    + " v=\(hex(transferValue()))\n").utf8))
            }
            // A write to the configuration space of an unimplemented function
            // has no effect (PCI Express Base Specification, configuration
            // mechanisms); the bridge reports it by returning false.
            _ = devices.pci.mmioWrite(address: address, size: width, value: transferValue())
        } else if let value = devices.pci.mmioRead(address: address, size: width) {
            if let base = xhciTraceBase, address >= base, address < base + XHCIController.barSize {
                FileHandle.standardError.write(Data(("[xhci] R \(hex(address - base)) w\(width)"
                    + " -> \(hex(value & valueMask))\n").utf8))
            }
            storeResult(value & valueMask)
        } else {
            // A configuration read from an unimplemented function and a read
            // from an unassigned part of the MMIO window both return all ones.
            storeResult(~0 & valueMask)
        }
        return .keepRunning
    }

    // -- Unknown ----------------------------------------------------------
    mmioStatistics.record(address, isWrite: isWrite == 1)
    if control.firstUnknownMMIO() {
        let direction = isWrite == 1 ? "write" : "read"
        print("[v2] unhandled MMIO \(direction) at \(hex(address)) (\(width) byte\(width == 1 ? "" : "s"),"
              + " x\(transferRegister)); reads return 0 from now on")
    }
    storeResult(0)
    return .keepRunning
}

/// EC 0x16: HVC from a lower exception level. Used as the PSCI conduit.
private func handleHVC(_ index: Int, _ vcpu: hv_vcpu_t, firmwareMode: Bool) -> RunOutcome {
    control.countHVC(index)

    let function = readRegister(vcpu, HV_REG_X0)
    let argument1 = readRegister(vcpu, HV_REG_X1)
    let pc = readRegister(vcpu, HV_REG_PC)

    switch function {
    case psciVersion:
        writeRegister(vcpu, HV_REG_X0, 0x0001_0000)  // PSCI 1.0
    case psciCpuSuspend:
        writeRegister(vcpu, HV_REG_X0, 0)  // accepted, nothing to do
    case psciCpuOff:
        // The caller stops until the next CPU_ON. Returning .park makes its
        // thread wait on the same condition the OFF vCPUs use.
        print("[v2] vCPU \(index): PSCI CPU_OFF at pc=\(hex(pc))")
        return .park
    case psciCpuOn, psciCpuOn32:
        writeRegister(vcpu, HV_REG_X0, cpuOn(index, vcpu, pc: pc))
    case psciAffinityInfo, psciAffinityInfo32:
        // Only level 0 is implemented: the affinity of one vCPU.
        let level = readRegister(vcpu, HV_REG_X2)
        if level != 0 {
            writeRegister(vcpu, HV_REG_X0, psciInvalidParameters)
        } else if let target = vCpuIndex(forMPIDR: argument1) {
            writeRegister(vcpu, HV_REG_X0, control.phaseCode(target))
        } else {
            writeRegister(vcpu, HV_REG_X0, psciInvalidParameters)
        }
    case psciMigrateInfoType:
        writeRegister(vcpu, HV_REG_X0, 2)  // not required
    case psciSystemOff:
        print("[v2] vCPU \(index): PSCI SYSTEM_OFF at pc=\(hex(pc))")
        stopEveryVCpu()
        return .stop
    case psciSystemReset:
        if !rebootOnReset {
            // V3 behaviour, kept for `--no-reboot` and for CI: the guest asked
            // for a reset and the VMM says so by exiting with status 0.
            if firmwareMode {
                print("[v2] vCPU \(index): PSCI SYSTEM_RESET at pc=\(hex(pc)) (reset requested; stopping)")
                control.setExitCode(0)
            } else {
                print("[v2] vCPU \(index): PSCI SYSTEM_RESET at pc=\(hex(pc)) (reset)")
            }
            stopEveryVCpu()
            return .stop
        }
        // Warm reset: no exit code, and every vCPU is asked out of hv_vcpu_run
        // so that the orchestrator can put the machine back.
        print("[v2] vCPU \(index): PSCI SYSTEM_RESET at pc=\(hex(pc)) (resetting)")
        if control.requestReset() {
            return .reset
        }
        // Either the machine is stopping, or another vCPU already asked for a
        // reset: in both cases this vCPU belongs with the others, so it joins
        // the barrier rather than ending the run on its own.
        return control.shouldExit ? .stop : .reset
    case psciFeatures:
        if firmwareMode {
            // Only the functions the machine really implements are reported, so
            // that edk2 does not try SYSTEM_RESET2 or the TRNG interface.
            let known: Set<UInt64> = [
                psciVersion, psciCpuSuspend, psciCpuOff, psciCpuOn, psciCpuOn32,
                psciAffinityInfo, psciAffinityInfo32,
                psciSystemOff, psciSystemReset, psciFeatures,
            ]
            writeRegister(vcpu, HV_REG_X0, known.contains(argument1) ? 0 : psciNotSupported)
        } else {
            writeRegister(vcpu, HV_REG_X0, psciImplementedFunctions.contains(argument1) ? 0 : psciNotSupported)
        }
    case let value where psciTRNGRange.contains(value) || psciTRNGRange64.contains(value):
        writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    case smcccVersion:
        // SMCCC_VERSION (DEN 0028): edk2 probes once per boot. Answering
        // NOT_SUPPORTED keeps it on the PSCI 0.2 function identifiers.
        writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    default:
        if firmwareMode {
            print("[v2] unknown PSCI function \(hex(function)) at pc=\(hex(pc)); returning NOT_SUPPORTED")
        }
        writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    }

    // HVC leaves PC on the following instruction already.
    return .keepRunning
}

/// PSCI CPU_ON (DEN 0022 §5.4): x1 = target MPIDR, x2 = entry, x3 = context.
/// Returns the PSCI status for x0.
private func cpuOn(_ index: Int, _ vcpu: hv_vcpu_t, pc: UInt64) -> UInt64 {
    let target = readRegister(vcpu, HV_REG_X1)
    let entry = readRegister(vcpu, HV_REG_X2)
    let context = readRegister(vcpu, HV_REG_X3)

    guard let targetIndex = vCpuIndex(forMPIDR: target) else {
        print("[v2] vCPU \(index): PSCI CPU_ON for unknown MPIDR \(hex(target)) at pc=\(hex(pc))")
        return psciInvalidParameters
    }
    guard control.requestStart(index: targetIndex, entry: entry, context: context) else {
        print("[v2] vCPU \(index): PSCI CPU_ON for MPIDR \(hex(target)): already on")
        return psciAlreadyOn
    }
    print("[v2] vCPU \(index): PSCI CPU_ON MPIDR \(hex(target)) -> vCPU \(targetIndex),"
          + " PC=\(hex(entry)) context=\(hex(context))")
    return psciSuccess
}

/// SYSTEM_OFF / SYSTEM_RESET from any vCPU stops the whole machine: every
/// running vCPU leaves hv_vcpu_run and every OFF one stops waiting.
private func stopEveryVCpu() {
    control.requestExit()
    control.kickAllVCpus()
}

/// EC 0x18: trapped system register access.
///
/// The PMU registers go to this vCPU's `VirtualPMU`, which answers the ones it
/// implements and says so when a register is not its own. Anything else — and
/// any PMU register the model leaves out — keeps the V2 behaviour: reads return
/// 0 and writes are ignored.
private func handleSystemRegisterTrap(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                                     pmu: VirtualPMU) -> RunOutcome {
    control.countSystemRegisterTrap(index)

    // ISS: Op0[21:20] Op2[19:17] Op1[16:14] CRn[13:10] Rt[9:5] CRm[4:1] Direction[0]
    let op0 = (syndrome >> 20) & 0x3
    let op2 = (syndrome >> 17) & 0x7
    let op1 = (syndrome >> 14) & 0x7
    let crn = (syndrome >> 10) & 0xf
    let rt = (syndrome >> 5) & 0x1f
    let crm = (syndrome >> 1) & 0xf
    let isWrite = syndrome & 0x1

    let register = VirtualPMURegister(op0: op0, op1: op1, crn: crn, crm: crm, op2: op2)

    if isWrite == 1 {
        let value = rt == 31 ? UInt64(0) : readRegister(vcpu, generalRegister(rt))
        if pmu.write(register, value: value) {
            if let line = control.notePerformanceMonitorRegister(register, handled: true) {
                print(line)
            }
        } else if control.firstSystemRegisterTrap() {
            print(String(format: "[v2] trapped system register %@ (x%d, write %@);"
                         + " the write is ignored",
                         register.description, rt, hex(value)))
        }
    } else if let value = pmu.read(register) {
        if rt != 31 {
            writeRegister(vcpu, generalRegister(rt), value)
        }
        if let line = control.notePerformanceMonitorRegister(register, handled: true) {
            print(line)
        }
    } else {
        // Not the PMU's: the V2 answer, a read of zero.
        if rt != 31 {
            writeRegister(vcpu, generalRegister(rt), 0)
        }
        if control.firstSystemRegisterTrap() {
            print(String(format: "[v2] trapped system register %@ (x%d, read); reads return 0",
                         register.description, rt))
        }
    }

    let pc = readRegister(vcpu, HV_REG_PC)
    writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}

/// EC 0x01: WFI or WFE. Sleep until the virtual timer expires (at most 10 ms)
/// or input arrives, so that an idle guest still makes progress and the host
/// does not spin.
private func handleWaitForInterrupt(_ index: Int, _ vcpu: hv_vcpu_t) -> RunOutcome {
    control.countWFI(index)

    let controlRegister = readSystemRegister(vcpu, HV_SYS_REG_CNTV_CTL_EL0)
    let compareValue = readSystemRegister(vcpu, HV_SYS_REG_CNTV_CVAL_EL0)
    var offset: UInt64 = 0
    check("hv_vcpu_get_vtimer_offset", hv_vcpu_get_vtimer_offset(vcpu, &offset))
    let counter = mach_absolute_time() &- offset

    let enabled = (controlRegister & 0x1) != 0
    let masked = (controlRegister & 0x2) != 0
    var sleepTicks: UInt64 = 0
    if enabled, !masked {
        let remaining = Int64(bitPattern: compareValue &- counter)
        if remaining > 0 {
            sleepTicks = min(UInt64(remaining), nanosToTicks(maximumIdleNanos))
        }
    }

    if sleepTicks > 0 {
        let deadline = monotonicNanos() &+ ticksToNanos(sleepTicks)
        while !control.shouldExit, signalReceived == 0, monotonicNanos() < deadline {
            if control.consumeInputPending() {
                break
            }
            usleep(500)
        }
    }

    let pc = readRegister(vcpu, HV_REG_PC)
    writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}

// MARK: - Entry point

private let parsedOptions = parseOptions()
if parsedOptions.window {
    guard parsedOptions.firmwarePath != nil else {
        FileHandle.standardError.write(Data("ERROR: --window needs --firmware\n".utf8))
        printUsage()
        exit(2)
    }
    // AppKit needs the main thread, so the whole VMM (set-up, vCPU threads,
    // control loop) runs on a secondary thread and this thread runs the
    // application loop. The VMM ends the process itself with exit().
    runDisplayApplication {
        _ = startThread { main(options: parsedOptions) }
    }
} else {
    main(options: parsedOptions)
}
