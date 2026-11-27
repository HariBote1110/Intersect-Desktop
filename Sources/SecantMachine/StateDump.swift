import Darwin
import Foundation
import Hypervisor
import SecantCore

extension SecantMachine {
// MARK: - vCPU state dump (vCPU side and writer)

/// Reads one vCPU's registers and interrupt state. Runs on that vCPU's own
/// thread, where HVF allows the reads. A read the hypervisor refuses is recorded
/// as an error and the dump carries on: a state dump must never stop the VMM.
package func collectVCPUState(_ vcpu: hv_vcpu_t, index: Int, lastReason: String,
                              lastPC: UInt64, lastESR: UInt64, lastFAR: UInt64,
                              lastIPA: UInt64) throws -> String {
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
        register("x\(number)", try generalRegister(UInt64(number)))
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

/// Writes one state dump for the SIGUSR2 request. Runs on the orchestrator
/// thread, which holds no device lock. With `park-and-dump-ram` present in the
/// dump directory, the vCPUs that report stay parked while RAM is written out.
package func performStateDump(memory: GuestMemory) {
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
}
