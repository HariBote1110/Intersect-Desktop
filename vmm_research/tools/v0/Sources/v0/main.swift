// v0 — minimal Hypervisor.framework experiment (one vCPU, a handful of instructions).
//
// The vCPU is created, run and destroyed on this thread, as HVF requires.
//
// References (specification only, no VMM source was copied):
//   - Apple, Hypervisor.framework headers (hv_vm.h, hv_vcpu.h, hv_vcpu_types.h)
//   - Arm ARM (DDI 0487): ESR_EL2 syndrome fields (EC, ISV, SAS, SRT, WnR), AArch64 encodings
//   - Arm ARM: PSTATE / SPSR encoding for EL1h (M[3:0] = 0b0101, DAIF = 0b1111)

import Darwin
import Foundation
import Hypervisor

// MARK: - Guest image layout

private let guestIPA: hv_ipa_t = 0x4000_0000
private let guestRAMSize = 2 * 1024 * 1024
private let guestEntryPC: UInt64 = 0x4000_0000
private let guestInitialCPSR: UInt64 = 0x3C5  // EL1h, D/A/I/F masked

// Encodings are fixed and verified; do not edit.
private let guestCode: [UInt32] = [
    0xD2824680,  // movz x0, #0x1234
    0xD2A12001,  // movz x1, #0x0900, lsl #16   (x1 = 0x0900_0000, deliberately unmapped)
    0xB9000020,  // str  w0, [x1]               (-> data abort, VM exit)
    0xD4000002,  // hvc  #0                     (-> HVC, VM exit)
    0x14000000,  // b .
]

// MARK: - Diagnostics

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("ERROR: " + message + "\n").utf8))
    exit(1)
}

private func hex(_ value: UInt64) -> String {
    String(format: "0x%llx", value)
}

/// Every Hypervisor.framework call goes through here so that no error is ignored.
private func check(_ name: String, _ result: hv_return_t) {
    guard result == 0 else {
        fail("\(name) failed with 0x" + String(format: "%08x", UInt32(bitPattern: result)))
    }
}

private func readRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t) -> UInt64 {
    var value: UInt64 = 0
    check("hv_vcpu_get_reg", hv_vcpu_get_reg(vcpu, which, &value))
    return value
}

private func writeRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t, _ value: UInt64) {
    check("hv_vcpu_set_reg", hv_vcpu_set_reg(vcpu, which, value))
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

/// Register number of x0..x30, which HVF numbers consecutively from HV_REG_X0.
private func generalRegister(_ index: UInt64) -> hv_reg_t {
    guard index <= 30 else {
        fail("x\(index) is not a general purpose register")
    }
    return hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
}

// MARK: - 1. Create the VM

print("[v0] macOS host, arm64; creating VM")
check("hv_vm_create", hv_vm_create(nil))

// MARK: - 2. Allocate and map 2 MiB of guest RAM

let pageSize = Int(getpagesize())
guard guestRAMSize % pageSize == 0 else {
    fail("guest RAM size \(guestRAMSize) is not a multiple of the page size \(pageSize)")
}

let ram = mmap(nil, guestRAMSize, PROT_READ | PROT_WRITE,
               MAP_PRIVATE | MAP_ANON, -1, 0)
guard ram != MAP_FAILED, let ram else {
    fail("mmap of \(guestRAMSize) bytes failed")
}

let memoryFlags: hv_memory_flags_t =
    hv_memory_flags_t(HV_MEMORY_READ) |
    hv_memory_flags_t(HV_MEMORY_WRITE) |
    hv_memory_flags_t(HV_MEMORY_EXEC)
check("hv_vm_map", hv_vm_map(ram, guestIPA, guestRAMSize, memoryFlags))
print("[v0] mapped 2 MiB at guest IPA \(hex(UInt64(guestIPA))) (RWX)")

// MARK: - 3. Place the code at the start of guest RAM

_ = guestCode.withUnsafeBufferPointer { words in
    memcpy(ram, words.baseAddress!, words.count * MemoryLayout<UInt32>.size)
}
sys_icache_invalidate(ram, guestCode.count * MemoryLayout<UInt32>.size)
print("[v0] wrote \(guestCode.count) instructions at \(hex(guestEntryPC))")

// MARK: - 4. Create the vCPU (same thread for create / run / destroy)

var vcpu: hv_vcpu_t = 0
var exitInfoPointer: UnsafeMutablePointer<hv_vcpu_exit_t>?
check("hv_vcpu_create", hv_vcpu_create(&vcpu, &exitInfoPointer, nil))
guard let exitInfo = exitInfoPointer else {
    fail("hv_vcpu_create returned a null exit-info pointer")
}

writeRegister(vcpu, HV_REG_PC, guestEntryPC)
writeRegister(vcpu, HV_REG_CPSR, guestInitialCPSR)
print("[v0] vCPU ready: PC=\(hex(guestEntryPC)) CPSR=\(hex(guestInitialCPSR)) (EL1h, DAIF masked)")
print("")

// MARK: - 5. Run loop

var sawDataAbort = false
var sawHVC = false

runLoop: while true {
    check("hv_vcpu_run", hv_vcpu_run(vcpu))
    let exit = exitInfo.pointee
    let reason = exit.reason

    guard reason == HV_EXIT_REASON_EXCEPTION else {
        fail("unexpected VM exit reason \(exitReasonName(reason)); "
             + "exception syndrome=\(hex(exit.exception.syndrome))"
             + " far=\(hex(exit.exception.virtual_address))"
             + " ipa=\(hex(exit.exception.physical_address))")
    }

    let esr = exit.exception.syndrome
    let ec = (esr >> 26) & 0x3F
    let far = exit.exception.virtual_address
    let ipa = exit.exception.physical_address

    switch ec {
    case 0x24:  // data abort from a lower exception level
        // ESR_ELx: ISV[24], SAS[23:22], SRT[20:16], WnR[6]
        let isv = (esr >> 24) & 0x1
        let sas = (esr >> 22) & 0x3
        let srt = (esr >> 16) & 0x1F
        let wnr = (esr >> 6) & 0x1
        let widthInBytes = 1 << sas

        var accessDescription = wnr == 1 ? "write" : "read"
        accessDescription += ", \(widthInBytes) byte\(widthInBytes == 1 ? "" : "s")"
        print("data abort (EC=0x24):")
        print("  esr=\(hex(esr)) isv=\(isv) wnr=\(wnr) srt=x\(srt) sas=\(sas)")
        print("  far=\(hex(far)) ipa=\(hex(ipa))")
        print("  mmio access: address=\(hex(ipa)) \(accessDescription)")

        if isv == 1 {
            let register = generalRegister(srt)
            let rawValue = readRegister(vcpu, register)
            let valueMask: UInt64 = widthInBytes >= 8 ? ~0 : (UInt64(1) << (8 * widthInBytes)) - 1
            let value = rawValue & valueMask
            print("  source register x\(srt)=\(hex(value)) (raw \(hex(rawValue)))")
        } else {
            print("  syndrome carries no valid transfer register (ISV=0)")
        }

        let pc = readRegister(vcpu, HV_REG_PC)
        writeRegister(vcpu, HV_REG_PC, pc &+ 4)
        print("  resuming at PC=\(hex(pc &+ 4))")
        print("")
        sawDataAbort = true

    case 0x16:  // HVC from a lower exception level
        let pc = readRegister(vcpu, HV_REG_PC)
        let immediate = esr & 0xFFFF
        print("HVC (EC=0x16): imm=\(hex(immediate)) pc=\(hex(pc)) esr=\(hex(esr))")
        sawHVC = true
        break runLoop

    default:
        fail("unexpected exception EC=0x" + String(format: "%x", ec)
             + " esr=\(hex(esr)) far=\(hex(far)) ipa=\(hex(ipa))")
    }
}

// MARK: - 6. Tear down (same thread) and report

check("hv_vcpu_destroy", hv_vcpu_destroy(vcpu))
check("hv_vm_destroy", hv_vm_destroy())
munmap(ram, guestRAMSize)

print("")
print("[v0] result: data abort seen=\(sawDataAbort), HVC seen=\(sawHVC)")

guard sawDataAbort, sawHVC else {
    fail("expected both a data abort exit and an HVC exit")
}

print("[v0] PASS: MMIO write trapped and HVC exit observed")
exit(0)
