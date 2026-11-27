import Darwin
import Foundation
import Hypervisor
import SecantCore

extension SecantMachine {
// MARK: - PSCI identity mapping

/// Resolves the MPIDR a guest passes to CPU_ON / AFFINITY_INFO to a vCPU index.
/// Linux hands over the `reg` value from the device tree, which is the bare
/// affinity (Aff0..Aff2) with no RES1 bit, while MPIDR_EL1 reads back as
/// 0x8000_0000 | Aff0, so both spellings are accepted.
package func vCpuIndex(forMPIDR mpidr: UInt64) -> Int? {
    let affinity = mpidr & 0x00ff_ffff
    let upper = mpidr & 0xff00_0000
    guard upper == 0 || upper == 0x8000_0000 else { return nil }
    guard affinity < UInt64(control.cpuCount) else { return nil }
    return Int(affinity)
}

/// EC 0x16: HVC from a lower exception level. Used as the PSCI conduit.
package func handleHVC(_ index: Int, _ vcpu: hv_vcpu_t, firmwareMode: Bool) throws -> RunOutcome {
    control.countHVC(index)

    let function = try readRegister(vcpu, HV_REG_X0)
    let argument1 = try readRegister(vcpu, HV_REG_X1)
    let pc = try readRegister(vcpu, HV_REG_PC)

    switch function {
    case psciVersion:
        try writeRegister(vcpu, HV_REG_X0, 0x0001_0000)  // PSCI 1.0
    case psciCpuSuspend:
        try writeRegister(vcpu, HV_REG_X0, 0)  // accepted, nothing to do
    case psciCpuOff:
        // The caller stops until the next CPU_ON. Returning .park makes its
        // thread wait on the same condition the OFF vCPUs use.
        print("[v2] vCPU \(index): PSCI CPU_OFF at pc=\(hex(pc))")
        return .park
    case psciCpuOn, psciCpuOn32:
        try writeRegister(vcpu, HV_REG_X0, try cpuOn(index, vcpu, pc: pc))
    case psciAffinityInfo, psciAffinityInfo32:
        // Only level 0 is implemented: the affinity of one vCPU.
        let level = try readRegister(vcpu, HV_REG_X2)
        if level != 0 {
            try writeRegister(vcpu, HV_REG_X0, psciInvalidParameters)
        } else if let target = vCpuIndex(forMPIDR: argument1) {
            try writeRegister(vcpu, HV_REG_X0, control.phaseCode(target))
        } else {
            try writeRegister(vcpu, HV_REG_X0, psciInvalidParameters)
        }
    case psciMigrateInfoType:
        try writeRegister(vcpu, HV_REG_X0, 2)  // not required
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
            try writeRegister(vcpu, HV_REG_X0, known.contains(argument1) ? 0 : psciNotSupported)
        } else {
            try writeRegister(vcpu, HV_REG_X0, psciImplementedFunctions.contains(argument1) ? 0 : psciNotSupported)
        }
    case let value where psciTRNGRange.contains(value) || psciTRNGRange64.contains(value):
        try writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    case smcccVersion:
        // SMCCC_VERSION (DEN 0028): edk2 probes once per boot. Answering
        // NOT_SUPPORTED keeps it on the PSCI 0.2 function identifiers.
        try writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    default:
        if firmwareMode {
            print("[v2] unknown PSCI function \(hex(function)) at pc=\(hex(pc)); returning NOT_SUPPORTED")
        }
        try writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    }

    // HVC leaves PC on the following instruction already.
    return .keepRunning
}

/// PSCI CPU_ON (DEN 0022 §5.4): x1 = target MPIDR, x2 = entry, x3 = context.
/// Returns the PSCI status for x0.
package func cpuOn(_ index: Int, _ vcpu: hv_vcpu_t, pc: UInt64) throws -> UInt64 {
    let target = try readRegister(vcpu, HV_REG_X1)
    let entry = try readRegister(vcpu, HV_REG_X2)
    let context = try readRegister(vcpu, HV_REG_X3)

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
package func stopEveryVCpu() {
    control.requestExit()
    control.kickAllVCpus()
}
}
