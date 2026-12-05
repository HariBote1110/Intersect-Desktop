import Darwin
import Foundation
import Hypervisor
import SecantCore

// MARK: - Lifecycle (S7)
//
// A machine is one-shot: `build` once, `start` once, `stop` once, `waitUntilStopped`
// as often as needed. A stopped machine is not built again; the next run is a new
// `SecantMachine`. Two machines in one process share nothing, so the second one
// builds its own VM once the first has destroyed its VM.
//
// `start()` returns at once. The vCPU threads and one orchestrator thread run the
// machine. The orchestrator loop (the former CLI loop) watches for the stop request,
// runs warm resets and answers the screenshot and state-dump requests. When it ends,
// the teardown runs on that same thread and always finishes with `hv_vm_destroy`.

/// Where the machine is in its life.
package enum MachineLifecycle: Equatable {
    /// Created, not built.
    case idle
    /// `build` has finished; the VM and the devices exist, nothing runs yet.
    case built
    /// `start` has run; the threads are running or the teardown is in progress.
    case running
    /// The teardown has finished, or the machine was stopped before it ran.
    case stopped
}

/// Starts a thread that runs `body`. The caller joins it or detaches it.
/// When `qos` is given, the thread is created with that Darwin QoS class so
/// macOS schedules latency-sensitive work (such as vCPUs) onto performance cores.
public func startThread(qos: qos_class_t? = nil, _ body: @escaping @Sendable () -> Void) throws -> pthread_t {
    let box = Unmanaged.passRetained(ThreadBox(body))
    var thread: pthread_t?
    let result: Int32
    if let qos {
        var attr = pthread_attr_t()
        pthread_attr_init(&attr)
        defer { pthread_attr_destroy(&attr) }
        pthread_attr_set_qos_class_np(&attr, qos, 0)
        result = pthread_create(&thread, &attr, { rawPointer in
            let box = Unmanaged<ThreadBox>.fromOpaque(rawPointer).takeRetainedValue()
            box.body()
            return nil
        }, box.toOpaque())
    } else {
        result = pthread_create(&thread, nil, { rawPointer in
            let box = Unmanaged<ThreadBox>.fromOpaque(rawPointer).takeRetainedValue()
            box.body()
            return nil
        }, box.toOpaque())
    }
    guard result == 0, let thread else {
        if result != 0 { box.release() }
        throw SecantMachineError.failed("pthread_create failed with errno \(result)")
    }
    return thread
}

private final class ThreadBox: @unchecked Sendable {
    let body: @Sendable () -> Void

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }
}

/// The vCPU thread handles, passed to the orchestrator. The handles are only joined by
/// the orchestrator, after every thread has been started.
private struct ThreadHandles: @unchecked Sendable {
    let items: [pthread_t]
}

/// What `stop()` has to do once it has changed the state.
private enum StopAction {
    case nothing
    /// The machine runs: ask the vCPUs to leave `hv_vcpu_run`.
    case kickVCPUs
    /// The machine was only built: release what the set-up made, now.
    case releaseNow
}

extension SecantMachine {
    /// True from `start()` until the teardown has finished.
    public var isRunning: Bool {
        lifecycleMutex.withLock { lifecycle == .running }
    }

    /// Starts the vCPU threads and the orchestrator, then returns at once. Needs
    /// `build` to have finished, and can run once per machine.
    public func start() throws {
        try lifecycleMutex.withLock {
            switch lifecycle {
            case .built:
                lifecycle = .running
                activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "Secant VM execution"
                )
            case .idle:
                throw SecantMachineError.failed("start() needs build() to finish first")
            case .running:
                throw SecantMachineError.failed("the machine is already running")
            case .stopped:
                throw SecantMachineError.failed("a stopped machine cannot be started again; build a new one")
            }
        }

        let devices: Devices = self.devices
        let entryPC = configuration.firmwarePath != nil ? 0 : kernelEntryAddress
        let dtbEntryAddress = dtbAddress
        var threads: [pthread_t] = []
        do {
            // One thread per vCPU: hv_vcpu_create and hv_vcpu_run must run on the
            // thread that owns the vCPU, so the whole life of a vCPU stays there.
            // USER_INITIATED prioritises P-core scheduling without starving macOS UI.
            for index in 0 ..< configuration.cpuCount {
                threads.append(try startThread(qos: QOS_CLASS_USER_INITIATED) {
                    self.runVCPUThread(index: index, entryPC: entryPC,
                                       dtbAddress: dtbEntryAddress, devices: devices)
                })
            }
            let handles = ThreadHandles(items: threads)
            let orchestrator = try startThread {
                self.orchestrate(vCPUThreads: handles)
            }
            _ = pthread_detach(orchestrator)
        } catch {
            abandonStart(vCPUThreads: threads)
            throw error
        }
    }

    /// Asks the machine to stop. Returns at once, may be called from any thread, and
    /// may be called any number of times. `waitUntilStopped()` waits for the teardown.
    public func stop() {
        let action = lifecycleMutex.withLock { () -> StopAction in
            switch lifecycle {
            case .stopped:
                return .nothing
            case .running:
                return .kickVCPUs
            case .idle:
                lifecycle = .stopped
                return .nothing
            case .built:
                lifecycle = .stopped
                return .releaseNow
            }
        }
        control.requestExit()
        switch action {
        case .nothing:
            break
        case .kickVCPUs:
            control.kickAllVCpus()
        case .releaseNow:
            releaseResources()
            lifecycleMutex.withLock {
                finalExitCode = control.currentExitCode()
                lifecycleCondition.broadcast()
            }
        }
    }

    /// Blocks until the teardown has finished and returns the exit code the CLI exits
    /// with (the 128+signal case is the CLI's decision). A machine that never ran
    /// returns 0 at once; a repeated call returns the same code.
    public func waitUntilStopped() -> Int32 {
        lifecycleMutex.withLock {
            while lifecycle == .running {
                lifecycleCondition.wait(lifecycleMutex)
            }
            return finalExitCode
        }
    }

    /// Records the first failure of the run. Returns true only for the first one.
    @discardableResult
    package func recordRunFailure(_ error: Error) -> Bool {
        lifecycleMutex.withLock {
            guard runFailureStorage == nil else { return false }
            runFailureStorage = error
            return true
        }
    }

    /// The first failure of the run, if any.
    public var runFailure: Error? {
        lifecycleMutex.withLock { runFailureStorage }
    }

    /// A thread-level failure: the first one is printed and kept, and the run stops
    /// with exit code 1. The teardown then runs as for any other stop.
    package func failRun(_ error: Error) {
        if recordRunFailure(error) {
            logError("ERROR: \(error)\n")
        }
        control.setExitCode(1)
        control.requestExit()
        control.kickAllVCpus()
    }

    // MARK: Threads

    private func runVCPUThread(index: Int, entryPC: UInt64, dtbAddress: UInt64,
                               devices: Devices) {
        let code: Int32
        do {
            code = try runVirtualCPU(index: index, entryPC: entryPC,
                                     dtbAddress: dtbAddress, devices: devices)
        } catch {
            failRun(error)
            code = 1
        }
        control.recordExit(index: index, code: code)
        // A vCPU that stopped on its own (SYSTEM_OFF, a fatal fault) takes the whole
        // machine down; the others leave hv_vcpu_run through the kick.
        //
        // A failure is also recorded against the reset barrier: a reset that another
        // vCPU asks for before the exit request is seen must not wait for a thread
        // that is gone.
        if code != 0 {
            control.noteVCpuFailure(index)
        }
        control.requestExit()
    }

    /// The `start()` failure path: the threads already started are stopped and
    /// joined, and the set-up is released, so the machine ends as stopped.
    private func abandonStart(vCPUThreads: [pthread_t]) {
        control.setExitCode(1)
        control.requestExit()
        control.kickAllVCpus()
        for thread in vCPUThreads {
            pthread_join(thread, nil)
        }
        control.clearVCpuIDs()
        releaseResources()
        lifecycleMutex.withLock {
            lifecycle = .stopped
            finalExitCode = control.currentExitCode()
            lifecycleCondition.broadcast()
        }
    }

    // MARK: Orchestrator

    /// Two waiting states. Normally the loop only watches for the exit request (and the
    /// screenshot and state-dump requests). A PSCI SYSTEM_RESET, however, sets the reset
    /// request and every vCPU leaves hv_vcpu_run; the loop then waits for the last
    /// arrival, puts the machine back on this thread and releases the barrier.
    ///
    /// The reset still runs under `dataAbortLock`, even though no vCPU is in a data
    /// abort at that point: it keeps the reset single-caller against the data-abort
    /// path, as the device models require.
    ///
    /// The stdin and control FIFO threads (the CLI's) are not serialised by that lock.
    /// Each is safe through its own device locks: a keystroke or a key report either
    /// lands before the device's reset and is dropped by it, or after it as input for
    /// the new boot.
    private func orchestrate(vCPUThreads: ThreadHandles) {
        let devices: Devices = self.devices
        let bootImages: BootImages = self.bootImages
        let started = monotonicNanos()
        var resetGuard = WarmResetLoopGuard()
        var resetCount = 0
        loop: while !control.shouldExit && !externalStopRequested() {
            if control.isResetRequested {
                // Drop a screenshot that was asked for during the reset: the frame buffer
                // is about to be released, so a frame written now would be the previous
                // boot's, or nothing at all.
                _ = takeScreenshotRequest()

                // No vCPU runs from here until finishReset(), so nothing can touch the
                // devices or the GIC while they are being put back. The wait is polled:
                // a vCPU that stops for the signal never arrives, and the run has to be
                // able to end.
                //
                // A vCPU that stopped for good can never arrive either, so that case ends
                // the run as a failure: one vCPU stopping takes the whole machine down.
                barrier: while true {
                    switch control.resetBarrierOutcome {
                    case .failed:
                        log("[v4e] warm reset abandoned: a vCPU stopped for good before the"
                              + " barrier, so the machine cannot be put back")
                        control.setExitCode(1)
                        break loop
                    case .satisfied:
                        break barrier
                    case .waiting:
                        if control.shouldExit || externalStopRequested() {
                            break loop
                        }
                    }
                    usleep(1000)
                }

                // The guard is consulted before anything is put back, so a firmware that
                // resets in a loop ends the run instead of restarting for ever.
                let mayReboot = resetGuard.allowReset(at: monotonicNanos())
                guard mayReboot else {
                    log("[v4e] warm reset refused: \(resetGuard.resetsInWindow) resets"
                          + " within \(resetGuard.window / 1_000_000_000) s, treating this as a"
                          + " reset loop and stopping the VMM")
                    control.setExitCode(1)
                    break loop
                }

                resetCount += 1
                log("[v4e] warm reset #\(resetCount)")

                do {
                    try dataAbortLock.withWriteLock {
                        try performWarmReset(devices: devices, images: bootImages)
                    }
                } catch {
                    failRun(error)
                    break loop
                }
                control.resetPhases()
                control.finishReset()
                continue loop
            }

            usleep(10_000)
            // The request is raised from a signal handler; the frame is written here, off
            // the handler, so that ImageIO never runs inside it.
            if takeScreenshotRequest() {
                if let line = screenshot.writeFrame(reason: "SIGUSR1") {
                    log(line)
                }
            }
            if takeStateDumpRequest() {
                performStateDump(memory: devices.memory)
            }
        }
        let elapsed = monotonicNanos() - started
        teardown(vCPUThreads: vCPUThreads, elapsed: elapsed)
    }

    /// The teardown, on the orchestrator thread. Order: stop the vCPUs, let the host
    /// restore its state, join the vCPU threads, write the last screenshot while guest
    /// RAM is still mapped, release the devices and the VM, print the summary, and
    /// publish the exit code.
    private func teardown(vCPUThreads: ThreadHandles, elapsed: UInt64) {
        control.requestExit()
        control.kickAllVCpus()
        onStopBegun()

        for thread in vCPUThreads.items {
            pthread_join(thread, nil)
        }
        control.clearVCpuIDs()
        onVCPUsStopped()

        // The frame buffer lives in guest RAM, so the last frame is written before RAM
        // is unmapped below.
        _ = screenshot.writeFrame(reason: "exit")
        detachAllUSBDevices()
        releaseResources()

        if let summary = screenshot.summary() {
            log("[v2] screenshot: \(summary)")
        }
        if let gpuBackend = virtioGPUBackend {
            log("[v2] \(gpuBackend.summary())")
        }
        if let console = clipboardConsole {
            log("[v4f] \(console.summary())")
        }
        if let fsBackend = virtioFSBackend {
            log("[v4f] \(fsBackend.summary())")
        }
        if let mapping = varsFlashMapping {
            log("[v2] vars flash mapping: \(mapping.summary())")
        }
        emitVirtioTraceSummaries()

        let exitCode = control.currentExitCode()
        log("")
        log("[v2] stopped after \(String(format: "%.2f", Double(elapsed) / 1e9)) s: \(control.summary())")
        for line in control.perVCpuSummary() {
            log("[v2] \(line)")
        }
        for line in control.isv0SuppressedSummary() {
            log("[v2] \(line)")
        }
        if let store = variableStore {
            log("[v2] variable store: \(store.summary())")
        }
        if let pmu = control.performanceMonitorSummary() {
            log("[v2] \(pmu)")
        }
        printMMIOStatistics()

        lifecycleMutex.withLock {
            lifecycle = .stopped
            finalExitCode = exitCode
            lifecycleCondition.broadcast()
        }
    }

    /// Releases what `build` and the run hold: the descriptors, the USB network, the VM,
    /// guest RAM and the firmware mapping. The VM is destroyed here, after every vCPU
    /// has been joined, so `hv_vm_destroy` never meets a live vCPU. Each step is skipped
    /// when it was never done, so this also serves a `build` that failed half-way.
    package func releaseResources() {
        let token = lifecycleMutex.withLock { () -> NSObjectProtocol? in
            let current = activityToken
            activityToken = nil
            return current
        }
        if let token {
            ProcessInfo.processInfo.endActivity(token)
        }
        // The TPM first: save any state that changed, then let go of the engine, which
        // frees the process-wide claim a restart needs.
        tpmDevice = nil
        if let host = tpmHost {
            host.persistIfChanged()
            tpmHost = nil
        }
        if nvmeDescriptor >= 0 {
            close(nvmeDescriptor)
            nvmeDescriptor = -1
        }
        if usbCDROMDescriptor >= 0 {
            close(usbCDROMDescriptor)
            usbCDROMDescriptor = -1
        }
        if usbAnswerMediaDescriptor >= 0 {
            close(usbAnswerMediaDescriptor)
            usbAnswerMediaDescriptor = -1
        }
        usbNetwork?.stop()
        usbNetwork = nil
        hdaController?.stop()
        hdaController = nil

        if virtualMachineCreated {
            hv_vm_destroy()
            virtualMachineCreated = false
        }
        if let ramPointer {
            munmap(ramPointer, Int(ramSize))
            self.ramPointer = nil
        }
        if let mapping = firmwareMapping {
            // munmap needs the same length; it was rounded up to a page when mapped.
            munmap(mapping, Int(firmwareMappedSize))
            firmwareMapping = nil
        }
        if diskDescriptor >= 0 {
            close(diskDescriptor)
            diskDescriptor = -1
        }
        if let store = variableStore {
            _ = fsync(store.descriptor)
            close(store.descriptor)
        }
    }
}
