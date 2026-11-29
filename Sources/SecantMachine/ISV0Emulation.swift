import Hypervisor
import SecantCore

/// The two kinds of ISV=0 message, each limited on its own.
package enum ISV0LogKind {
    /// The access was emulated.
    case emulated
    /// The access could not be emulated and the instruction was skipped.
    case skipped
}

/// Limits the ISV=0 log lines per guest PC, so a store trapped millions of times does
/// not flood the log. The first `limit` occurrences at a PC are logged, the next one
/// yields a suppression notice, and the rest are only counted.
package struct ISV0LogLimiter {
    package enum Decision: Equatable {
        /// Log the message.
        case log
        /// Log the suppression notice in place of the message.
        case suppressionNotice
        /// Log nothing; the occurrence is counted.
        case silent
    }

    /// The number of messages logged per PC before suppression starts.
    package static let defaultLimit = 8

    package let limit: Int
    /// The occurrences not logged, per PC.
    package private(set) var suppressedByPC: [UInt64: Int] = [:]
    private var countByPC: [UInt64: Int] = [:]

    package init(limit: Int) {
        self.limit = limit
    }

    /// Records one occurrence at `pc` and says what to log for it.
    package mutating func note(pc: UInt64) -> Decision {
        let count = (countByPC[pc] ?? 0) + 1
        countByPC[pc] = count
        guard count > limit else { return .log }
        suppressedByPC[pc] = count - limit
        return count == limit + 1 ? .suppressionNotice : .silent
    }
}

/// The vCPU and machine state the ISV=0 emulator reads and writes, backed by
/// Hypervisor.framework. The stage-1 controls are read once, when the environment is made.
package final class HypervisorISV0Environment: ISV0Environment {
    private let machine: SecantMachine
    private let vcpu: hv_vcpu_t
    private let devices: Devices
    private let stage1: Stage1Registers

    init(machine: SecantMachine, vcpu: hv_vcpu_t, devices: Devices) throws {
        self.machine = machine
        self.vcpu = vcpu
        self.devices = devices
        self.stage1 = Stage1Registers(
            sctlr: try machine.readSystemRegister(vcpu, HV_SYS_REG_SCTLR_EL1),
            ttbr0: try machine.readSystemRegister(vcpu, HV_SYS_REG_TTBR0_EL1),
            ttbr1: try machine.readSystemRegister(vcpu, HV_SYS_REG_TTBR1_EL1),
            tcr: try machine.readSystemRegister(vcpu, HV_SYS_REG_TCR_EL1))
    }

    package func translate(_ va: UInt64) -> Result<UInt64, Stage1TranslationFault> {
        let memory = devices.memory
        return Stage1Walker.translate(va, registers: stage1, readDescriptor: { memory.read64($0) })
    }

    package func fetchWord(ipa: UInt64) -> UInt32? {
        devices.memory.read32(ipa)
    }

    package func generalRegister(_ index: Int) throws -> UInt64 {
        try machine.readRegister(vcpu, try machine.generalRegister(UInt64(index)))
    }

    package func setGeneralRegister(_ index: Int, _ value: UInt64) throws {
        try machine.writeRegister(vcpu, try machine.generalRegister(UInt64(index)), value)
    }

    /// The stack pointer in use: SP_EL1 when running at EL1 with SPSel set, else SP_EL0.
    package func stackPointer() throws -> UInt64 {
        try machine.readSystemRegister(vcpu, try stackPointerRegister())
    }

    package func setStackPointer(_ value: UInt64) throws {
        try check("hv_vcpu_set_sys_reg", hv_vcpu_set_sys_reg(vcpu, try stackPointerRegister(), value))
    }

    package func simdRegister(_ index: Int) throws -> (low: UInt64, high: UInt64) {
        var value = hv_simd_fp_uchar16_t()
        try check("hv_vcpu_get_simd_fp_reg", hv_vcpu_get_simd_fp_reg(vcpu, try simdRegisterID(index), &value))
        return withUnsafeBytes(of: value) { bytes in
            (low: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
             high: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
        }
    }

    package func setSIMDRegister(_ index: Int, low: UInt64, high: UInt64) throws {
        var value = hv_simd_fp_uchar16_t()
        withUnsafeMutableBytes(of: &value) { bytes in
            bytes.storeBytes(of: low.littleEndian, toByteOffset: 0, as: UInt64.self)
            bytes.storeBytes(of: high.littleEndian, toByteOffset: 8, as: UInt64.self)
        }
        try check("hv_vcpu_set_simd_fp_reg", hv_vcpu_set_simd_fp_reg(vcpu, try simdRegisterID(index), value))
    }

    package func deviceAccess(ipa: UInt64, width: Int, isWrite: Bool, value: UInt64, register: Int) throws -> UInt64 {
        var result: UInt64 = 0
        _ = try machine.accessDevice(ipa, width: width, isWrite: isWrite, validSyndrome: false,
                                     transferRegister: UInt64(register), devices: devices,
                                     transferValue: { value },
                                     storeResult: { result = $0 })
        return result
    }

    private func stackPointerRegister() throws -> hv_sys_reg_t {
        let cpsr = try machine.readRegister(vcpu, HV_REG_CPSR)
        let exceptionLevel = (cpsr >> 2) & 0x3
        let useSPEL1 = cpsr & 0x1 == 1
        switch (exceptionLevel, useSPEL1) {
        case (0, _), (1, false):
            return HV_SYS_REG_SP_EL0
        case (1, true):
            return HV_SYS_REG_SP_EL1
        default:
            throw SecantMachineError.failed("ISV=0 emulation: stack pointer at EL\(exceptionLevel) is not supported")
        }
    }

    private func simdRegisterID(_ index: Int) throws -> hv_simd_fp_reg_t {
        guard (0...31).contains(index) else {
            throw SecantMachineError.failed("v\(index) is not a SIMD&FP register")
        }
        return hv_simd_fp_reg_t(rawValue: HV_SIMD_FP_REG_Q0.rawValue + UInt32(index))
    }
}

extension SecantMachine {
    /// An ISV=0 data abort: decode the instruction at the PC and perform its access through
    /// the device dispatch. A failure is logged with its reason and the instruction is
    /// skipped, as before; only a failed hypervisor call propagates.
    package func emulateWithoutSyndrome(_ vcpu: hv_vcpu_t, faultAddress: UInt64, isWrite: Bool,
                                        devices: Devices) throws {
        let pc = try readRegister(vcpu, HV_REG_PC)
        do {
            let environment = try HypervisorISV0Environment(machine: self, vcpu: vcpu, devices: devices)
            let emulation = try ISV0Emulator.emulate(pc: pc, faultAddress: faultAddress,
                                                     environment: environment)
            switch control.noteISV0(.emulated, pc: pc) {
            case .log:
                log("[v2] mmio: emulated ISV=0 \(emulation.transfer.summary) at pc=\(hex(pc))"
                      + " ipa=\(hex(emulation.firstIPA))")
            case .suppressionNotice:
                log("[v2] further ISV=0 emulations at pc=\(hex(pc)) suppressed")
            case .silent:
                break
            }
        } catch let failure as ISV0EmulationFailure {
            // A vars-bank access that could not be emulated stays visible in the summary.
            if devices.firmwareMode, faultAddress >= flashBase + flashBankSize,
               faultAddress < flashBase + 2 * flashBankSize {
                varsFlashMapping?.noteDataAbort(isWrite: isWrite, validSyndrome: false)
            }
            switch control.noteISV0(.skipped, pc: pc) {
            case .log:
                log("[v2] data abort without a valid syndrome register (ISV=0) at \(hex(faultAddress));"
                      + " skipping the instruction (pc=\(hex(pc)), \(describe(failure)))")
            case .suppressionNotice:
                log("[v2] further ISV=0 aborts at pc=\(hex(pc)) suppressed")
            case .silent:
                break
            }
        }
    }

    private func describe(_ failure: ISV0EmulationFailure) -> String {
        switch failure {
        case .instructionUnreadable(let ipa):
            return "instruction at ipa=\(hex(ipa)) is unreadable"
        case .unsupported(let word):
            return "unsupported instruction \(hex(UInt64(word)))"
        case .translationFailed(let va, let fault):
            return "stage-1 translation of \(hex(va)) failed: \(fault)"
        case .faultAddressMismatch(let expected, let actual):
            return "access at ipa=\(hex(actual)) is not on the faulting page \(hex(expected))"
        }
    }
}
