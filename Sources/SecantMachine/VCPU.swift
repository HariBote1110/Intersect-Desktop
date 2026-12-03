import Darwin
import Foundation
import Hypervisor
import SecantCore

extension SecantMachine {
// MARK: - vCPU thread

/// V4f: the Hypervisor.framework name of each CPU-interface register that a
/// warm reset restores. Must be called by the vCPU's own thread.
package func hypervisorGICRegister(_ register: GICCPUInterfaceRegister) -> hv_gic_icc_reg_t {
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
package func snapshotGICCPUInterface(vcpu: hv_vcpu_t, index: Int) -> GICCPUInterfaceSnapshot {
    var snapshot = GICCPUInterfaceSnapshot()
    for register in GICCPUInterfaceRegister.restoreOrder {
        var value: UInt64 = 0
        let result = hv_gic_get_icc_reg(vcpu, hypervisorGICRegister(register), &value)
        if result == 0 {
            snapshot[register] = value
        } else {
            log("[v4f] vCPU \(index): ICC \(register.name) snapshot failed \(result)")
        }
    }
    return snapshot
}

/// V4f: writes a snapshot back in `GICCPUInterfaceRegister.restoreOrder`. A
/// failed write is reported and the restore carries on; it must not stop the VMM.
package func restoreGICCPUInterface(vcpu: hv_vcpu_t, index: Int, snapshot: GICCPUInterfaceSnapshot) {
    for register in GICCPUInterfaceRegister.restoreOrder {
        guard let value = snapshot[register] else { continue }
        let result = hv_gic_set_icc_reg(vcpu, hypervisorGICRegister(register), value)
        if result != 0 {
            log("[v4f] vCPU \(index): ICC \(register.name) restore failed \(result)")
        }
    }
}

/// Creates, runs and destroys one vCPU. All of that happens on this thread, as
/// HVF requires. vCPU 0 is the boot CPU; the others stay off until PSCI CPU_ON
/// names them, and go back to waiting when the guest issues CPU_OFF.
package func runVirtualCPU(index: Int, entryPC: UInt64, dtbAddress: UInt64,
                           devices: Devices) throws -> Int32 {
    var vcpu: hv_vcpu_t = 0
    var exitInfoPointer: UnsafeMutablePointer<hv_vcpu_exit_t>?
    guard hv_vcpu_create(&vcpu, &exitInfoPointer, nil) == 0, let exitInfo = exitInfoPointer else {
        throw SecantMachineError.failed("hv_vcpu_create failed for vCPU \(index)")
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
    try check("hv_vcpu_set_sys_reg(MPIDR_EL1)",
          hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, mpidr))

    // V4f: the PMU is advertised as PMUv3 (PMUVer 1).
    //
    // Windows' cdboot reads `PMCR_EL0` before it asks whether a PMU exists, so
    // advertising PMUVer 0 turned that read into an undefined instruction and
    // the boot application ended up in edk2's `b .` stub. Hypervisor.framework
    // accepts PMUVer 1 with EL2 disabled, and every PMU register access then
    // arrives as a system register trap, where the vCPU's `VirtualPMU` answers
    // it (a cycle counter and nothing else).
    let dfr0 = try readSystemRegister(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1)
    let pmuVerOne = (dfr0 & ~UInt64(0xF << 8)) | UInt64(1 << 8)
    if pmuVerOne != dfr0 {
        try check("hv_vcpu_set_sys_reg(ID_AA64DFR0_EL1.PMUVer=1)",
              hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1, pmuVerOne))
        if index == 0 {
            log("[v2] vCPU 0: ID_AA64DFR0_EL1 \(hex(dfr0)) -> \(hex(pmuVerOne))"
                  + " (PMUVer 1; EL2 stays disabled and PMU accesses trap to VirtualPMU)")
        }
    } else if index == 0 {
        log("[v2] vCPU 0: ID_AA64DFR0_EL1 already reports PMUVer 1 (\(hex(dfr0)))")
    }

    // hv_vcpu.h: while the VTimer mask is set the vCPU does not exit when the
    // timer expires. Clear it once at start-up so the very first expiry is
    // reported (and delivered by the GIC device).
    var vtimerMasked = true
    try check("hv_vcpu_get_vtimer_mask", hv_vcpu_get_vtimer_mask(vcpu, &vtimerMasked))
    if index == 0 {
        log("[v2] vtimer mask at start: \(vtimerMasked)")
    }
    if vtimerMasked {
        try check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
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
    func reset(to entry: UInt64, x0: UInt64) throws {
        for register in 0 ... 30 {
            try writeRegister(vcpu, try generalRegister(UInt64(register)), register == 0 ? x0 : 0)
        }
        try writeRegister(vcpu, HV_REG_PC, entry)
        try writeRegister(vcpu, HV_REG_CPSR, initialCPSR)

        for (which, value) in resetSystemRegisters {
            try check("hv_vcpu_set_sys_reg(\(which))",
                  hv_vcpu_set_sys_reg(vcpu, which, value))
        }
        // An exit reason of VTIMER_ACTIVATED sets the mask; a fresh or restarted
        // CPU must see its own timer expiry, so clear it again.
        try check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
        // A warm reset puts the PMU back to its reset values as well; the
        // registers live in the VMM, not in the vCPU, so HVF will not do it.
        pmu.reset()
        // V4f: the GIC CPU interface of this vCPU, back to its start-up values.
        restoreGICCPUInterface(vcpu: vcpu, index: index, snapshot: giccStartUp)
    }

    if index == 0 {
        try reset(to: entryPC, x0: devices.firmwareMode ? 0 : dtbAddress)
        if devices.firmwareMode {
            log("[v2] vCPU 0: PC=\(hex(entryPC)) x0..x3=0 CPSR=\(hex(initialCPSR))")
        } else {
            log("[v2] vCPU 0: PC=\(hex(entryPC)) x0(dtb)=\(hex(dtbAddress)) CPSR=\(hex(initialCPSR))")
        }
        log("[v2] running (Ctrl-] stops the VMM)")
        log("")
        control.markRunning(0)
    } else {
        log("[v2] vCPU \(index): MPIDR=\(hex(mpidr)) waiting for PSCI CPU_ON")
        // A reset can arrive before this vCPU was ever started, in which case it
        // joins that barrier and comes back to wait for CPU_ON of the new boot.
        waiting: while true {
            switch control.waitForStart(index) {
            case .start(let entry, let context):
                try reset(to: entry, x0: context)
                log("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry)) context=\(hex(context))")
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

    return try runVirtualCPUBoots(index: index, entryPC: entryPC, dtbAddress: dtbAddress,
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
package func runVirtualCPUBoots(index: Int, entryPC: UInt64, dtbAddress: UInt64,
                                vcpu: hv_vcpu_t,
                                exitInfo: UnsafeMutablePointer<hv_vcpu_exit_t>,
                                devices: Devices,
                                pmu: VirtualPMU,
                                placeRegisters: (UInt64, UInt64) throws -> Void) throws -> Int32 {
    var lastReasonRaw: hv_exit_reason_t?
    var lastPC = entryPC
    var lastESR: UInt64 = 0
    var lastFAR: UInt64 = 0
    var lastIPA: UInt64 = 0
    var exitCode: Int32 = 0
    var consecutiveVTimerExits = 0

    func formattedLastReason() -> String {
        lastReasonRaw.map(exitReasonName) ?? "none"
    }

    boot: while true {
        var resetReady = false

        runLoop: while true {
            if control.shouldExit || externalStopRequested() {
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
                lastPC = (try? readRegister(vcpu, HV_REG_PC)) ?? lastPC
                let text = try collectVCPUState(vcpu, index: index, lastReason: formattedLastReason(),
                                            lastPC: lastPC, lastESR: lastESR,
                                            lastFAR: lastFAR, lastIPA: lastIPA)
                round.report(index: index, generation: generation, text: text)
            }
            let result = hv_vcpu_run(vcpu)
            guard result == 0 else {
                if control.shouldExit || externalStopRequested() {
                    break boot
                }
                throw SecantMachineError.failed("hv_vcpu_run failed with \(hex32(UInt32(bitPattern: result)))"
                     + " on vCPU \(index) at PC=\(hex(try readRegister(vcpu, HV_REG_PC)))")
            }

            let exit = exitInfo.pointee
            lastReasonRaw = exit.reason
            lastESR = exit.exception.syndrome
            lastFAR = exit.exception.virtual_address
            lastIPA = exit.exception.physical_address
            switch exit.reason {
            case HV_EXIT_REASON_EXCEPTION:
                consecutiveVTimerExits = 0
                let outcome = try handleException(index, vcpu, syndrome: lastESR,
                                              virtualAddress: lastFAR, physicalAddress: lastIPA,
                                              devices: devices, pmu: pmu)
                switch outcome {
                case .stop:
                    lastPC = try readRegister(vcpu, HV_REG_PC)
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
                        try placeRegisters(entry, context)
                        log("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry))"
                              + " context=\(hex(context))")
                        control.markRunning(index)
                        lastReasonRaw = nil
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
                    log("[v2] virtual timer activated; the HVF GIC device delivers the"
                          + " EL1 virtual timer interrupt, so the timer mask is cleared immediately")
                }
                if consecutiveVTimerExits > 1000 {
                    log("[v2] virtual timer kept activating for 1000 consecutive exits;"
                          + " the guest never reprogrammed CNTV_CVAL_EL0, giving up")
                    lastPC = try readRegister(vcpu, HV_REG_PC)
                    exitCode = 1
                    break runLoop
                }
                // hv_vcpu.h: the exit masks the timer automatically and the caller
                // is expected to make the guest interrupt pending; with the GIC
                // device the interrupt is delivered by the GIC itself, so the mask is
                // cleared again right away and the guest reprograms CNTV_CVAL_EL0
                // when it services the interrupt.
                try check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))

            case HV_EXIT_REASON_CANCELED:
                if control.shouldExit || externalStopRequested() {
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
                lastPC = try readRegister(vcpu, HV_REG_PC)
                let reason = formattedLastReason()
                log("[v2] unexpected exit on vCPU \(index): reason=\(reason)"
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
            try placeRegisters(entryPC, devices.firmwareMode ? 0 : dtbAddress)
            log("[v4e] vCPU 0: restarted at PC=\(hex(entryPC))"
                  + (devices.firmwareMode ? " (reset vector)" : " (kernel entry)"))
            control.markRunning(0)
            lastReasonRaw = nil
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
                try placeRegisters(entry, context)
                log("[v2] vCPU \(index): PSCI CPU_ON PC=\(hex(entry)) context=\(hex(context))")
                control.markRunning(index)
                lastReasonRaw = nil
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
                lastReasonRaw = nil
                continue awaitingStart
            case .exit:
                break boot
            }
        }
        continue boot
    }

    lastPC = (try? readRegister(vcpu, HV_REG_PC)) ?? lastPC
    let lastReason = formattedLastReason()
    log("")
    log("[v2] vCPU \(index) last exit: \(lastReason) pc=\(hex(lastPC)) esr=\(hex(lastESR))"
          + " far=\(hex(lastFAR)) ipa=\(hex(lastIPA))")
    control.noteLastExit(index: index, reason: lastReason, pc: lastPC,
                         esr: lastESR, far: lastFAR, ipa: lastIPA)
    return exitCode
}
}
