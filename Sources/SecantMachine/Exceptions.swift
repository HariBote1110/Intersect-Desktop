import Darwin
import Foundation
import Hypervisor
import SecantCore

extension SecantMachine {
// MARK: - Exceptions

package func handleException(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                             virtualAddress: UInt64, physicalAddress: UInt64,
                             devices: Devices, pmu: VirtualPMU) throws -> RunOutcome {
    let exceptionClass = (syndrome >> 26) & 0x3f

    switch exceptionClass {
    case 0x24:
        return try handleDataAbort(index, vcpu, syndrome: syndrome, physicalAddress: physicalAddress,
                               devices: devices)
    case 0x16:
        return try handleHVC(index, vcpu, firmwareMode: devices.firmwareMode)
    case 0x18:
        return try handleSystemRegisterTrap(index, vcpu, syndrome: syndrome, pmu: pmu)
    case 0x01:
        return try handleWaitForInterrupt(index, vcpu)
    default:
        let pc = try readRegister(vcpu, HV_REG_PC)
        log("[v2] unhandled exception on vCPU \(index): EC="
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
/// Dispatch order: PCIe (MMIO window and ECAM — the hot path once the OS has
/// booted), then PL011, PL031, fw_cfg, GED, TPM, MSI frame, the two flash
/// banks, and anything else.
package func handleDataAbort(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                             physicalAddress: UInt64, devices: Devices) throws -> RunOutcome {
    control.countDataAbort(index)
    return try applyDataAbort(index, vcpu, syndrome: syndrome, physicalAddress: physicalAddress,
                              devices: devices)
}

package func applyDataAbort(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                            physicalAddress: UInt64, devices: Devices) throws -> RunOutcome {
    let isValid = (syndrome >> 24) & 0x1
    let sizeAccess = (syndrome >> 22) & 0x3
    let transferRegister = (syndrome >> 16) & 0x1f
    let is64Bit = (syndrome >> 15) & 0x1
    let isWrite = (syndrome >> 6) & 0x1
    let width = 1 << Int(sizeAccess)
    let address = physicalAddress

    defer {
        // A defer cannot throw. A failed register access stops the run: the failure is
        // recorded and the exit is requested, so this vCPU does not re-enter the guest.
        // Kept outside `dataAbortLock` because HV_REG_PC is strictly per-vCPU.
        do {
            let pc = try readRegister(vcpu, HV_REG_PC)
            try writeRegister(vcpu, HV_REG_PC, pc &+ 4)
        } catch {
            failRun(error)
        }
    }

    guard isValid == 1 else {
        // No syndrome: decode the instruction at the PC and perform its access.
        // A failure is logged and the instruction skipped, as before.
        return try dataAbortLock.withReadLock {
            try emulateWithoutSyndrome(vcpu, faultAddress: address, isWrite: isWrite == 1, devices: devices)
            return .keepRunning
        }
    }

    let valueMask: UInt64 = width >= 8 ? ~0 : (UInt64(1) << (8 * width)) - 1

    // Read the source register before taking `dataAbortLock` so per-vCPU HVF traps
    // do not extend the lock hold time.
    let writeValue: UInt64
    if isWrite == 1 {
        if transferRegister == 31 {
            writeValue = 0  // XZR as the transfer register: writing zero
        } else {
            writeValue = try readRegister(vcpu, try generalRegister(transferRegister)) & valueMask
        }
    } else {
        writeValue = 0
    }

    var readResult: UInt64?
    let outcome = try dataAbortLock.withReadLock {
        try accessDevice(address, width: width, isWrite: isWrite == 1, validSyndrome: true,
                         transferRegister: transferRegister, devices: devices,
                         transferValue: { writeValue },
                         storeResult: { readResult = $0 })
    }

    if isWrite == 0, let value = readResult, transferRegister != 31 {
        let registerValue = is64Bit == 1 ? value : (value & 0xffff_ffff)
        try writeRegister(vcpu, try generalRegister(transferRegister), registerValue)
    }

    return outcome
}

/// The device dispatch shared by ISV=1 aborts and the ISV=0 emulation: one access of
/// `width` bytes at a physical address, reading the value from `transferValue` for a write
/// and handing a read result to `storeResult`.
package func accessDevice(_ address: UInt64, width: Int, isWrite: Bool, validSyndrome: Bool,
                          transferRegister: UInt64, devices: Devices,
                          transferValue: () throws -> UInt64,
                          storeResult: (UInt64) throws -> Void) throws -> RunOutcome {
    let valueMask: UInt64 = width >= 8 ? ~0 : (UInt64(1) << (8 * width)) - 1

    // -- PCIe (MMIO window and ECAM configuration space — hot path) -------
    let inMMIOWindow = address >= pcieMMIOBase && address + UInt64(width) <= pcieMMIOBase + pcieMMIOSize
    let inECAM = !inMMIOWindow && address >= pcieECAMBase && address + UInt64(width) <= pcieECAMBase + pcieECAMSize

    if inMMIOWindow || inECAM {
        mmioStatistics.record(address, isWrite: isWrite)
        if isWrite {
            // The BAR assignment is what tells the tracer where the controller
            // lives. Slot 3, function 0, BAR 0 is ECAM + (3 << 15) + 0x10.
            if xhciTraceEnabled,
               address == pcieECAMBase + (3 << 15) + 0x10,
               width == 4,
               let base = xhciBARAddress(from: try transferValue()) {
                xhciTraceBase = base
                log("[v2] xhci BAR assigned at \(hex(base))..\(hex(base + XHCIController.barSize))")
            }
            if let base = xhciTraceBase, address >= base, address < base + XHCIController.barSize {
                logError("[xhci] W \(hex(address - base)) w\(width)"
                    + " v=\(hex(try transferValue()))\n")
            }
            // A write to the configuration space of an unimplemented function
            // has no effect (PCI Express Base Specification, configuration
            // mechanisms); the bridge reports it by returning false.
            _ = devices.pci.mmioWrite(address: address, size: width, value: try transferValue())
        } else if let value = devices.pci.mmioRead(address: address, size: width) {
            if let base = xhciTraceBase, address >= base, address < base + XHCIController.barSize {
                logError("[xhci] R \(hex(address - base)) w\(width)"
                    + " -> \(hex(value & valueMask))\n")
            }
            try storeResult(value & valueMask)
        } else {
            // A configuration read from an unimplemented function and a read
            // from an unassigned part of the MMIO window both return all ones.
            try storeResult(~0 & valueMask)
        }
        return .keepRunning
    }

    // -- PL011 ------------------------------------------------------------
    if address >= uartBase, address + UInt64(width) <= uartBase + uartSize {
        mmioStatistics.record(address, isWrite: isWrite)
        let offset = address - uartBase
        if isWrite {
            devices.pl011.write(offset: offset, size: width, value: try transferValue())
        } else {
            try storeResult(devices.pl011.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // -- PL031 RTC (firmware mode only) -----------------------------------
    if let rtc = devices.rtc, address >= rtcBase, address + UInt64(width) <= rtcBase + rtcSize {
        mmioStatistics.record(address, isWrite: isWrite)
        let offset = address - rtcBase
        if isWrite {
            rtc.write(offset: offset, size: width, value: try transferValue())
        } else {
            try storeResult(rtc.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // -- fw_cfg (V4a, firmware mode only) ---------------------------------
    if let fwCfg = devices.fwCfg, address >= fwCfgBase, address + UInt64(width) <= fwCfgBase + fwCfgSize {
        mmioStatistics.record(address, isWrite: isWrite)
        let offset = address - fwCfgBase
        if isWrite {
            let value = try transferValue()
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
                log("[v2] fw_cfg read +\(hex(offset)) size=\(width) -> \(hex(value))")
            }
            try storeResult(value & valueMask)
        }
        return .keepRunning
    }

    // -- Generic Event Device (ACPI mode only) ----------------------------
    // The event selector is read-to-clear, so a write must not reach the read path.
    if let eventDevice = devices.genericEventDevice, address >= genericEventDeviceBase,
       address + UInt64(width) <= genericEventDeviceBase + genericEventDeviceSize {
        mmioStatistics.record(address, isWrite: isWrite)
        if !isWrite {
            let offset = address - genericEventDeviceBase
            try storeResult(eventDevice.read(offset: offset, width: width) & valueMask)
        }
        return .keepRunning
    }

    // -- TPM CRB (V5, only with --tpm-state) -------------------------------
    if let tpm = devices.tpm, address >= tpmBase, address + UInt64(width) <= tpmBase + tpmSize {
        mmioStatistics.record(address, isWrite: isWrite)
        let offset = address - tpmBase
        if isWrite {
            tpm.write(offset: offset, width: width, value: try transferValue())
        } else {
            try storeResult(tpm.read(offset: offset, width: width) & valueMask)
        }
        return .keepRunning
    }

    // -- GIC MSI frame (V4a) ----------------------------------------------
    // The hypervisor normally consumes writes to the MSI frame itself, so an
    // access that reaches here means it did not: record the address and the
    // value, because they are the whole of the diagnosis.
    if fwCfgBootMode, address >= msiFrameBase, address < msiFrameBase + UInt64(max(msiRegionSizeValue, 1)) {
        mmioStatistics.record(address, isWrite: isWrite)
        let direction = isWrite ? "write" : "read"
        log("[v2] MSI frame \(direction): address=\(hex(address))"
              + " (frame+\(hex(address - msiFrameBase))) \(width) byte\(width == 1 ? "" : "s")"
              + " value=\(hex(isWrite ? try transferValue() : 0))"
              + " offset=\(hex(address - msiFrameBase))")
        try storeResult(0)
        return .keepRunning
    }

    // -- CFI flash bank 1 (firmware mode only) ----------------------------
    let flashBank1Base = flashBase + flashBankSize
    if let flash = devices.flash, address >= flashBank1Base,
       address + UInt64(width) <= flashBase + 2 * flashBankSize {
        mmioStatistics.record(address, isWrite: isWrite)
        // Only writes reach this branch while the read-only direct map is in
        // place; the counter records how much the mapping actually removed
        // and whether the abort carried a usable syndrome (ISV=1).
        varsFlashMapping?.noteDataAbort(isWrite: isWrite, validSyndrome: validSyndrome)
        let offset = address - flashBank1Base
        if isWrite {
            if let changed = flash.write(offset: offset, size: width, value: try transferValue()) {
                devices.variableStore?.commit(range: changed, contents: flash.contents)
            }
        } else {
            try storeResult(flash.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // A write into the code bank (mapped read/execute only) is a stray write:
    // warn once and carry on with the next instruction.
    if devices.firmwareMode, address >= flashBase, address < flashBank1Base, isWrite {
        mmioStatistics.record(address, isWrite: true)
        if control.firstCodeWrite() {
            log("[v2] write to the code flash at \(hex(address)) ignored"
                  + " (the code area is mapped read/execute only)")
        }
        return .keepRunning
    }

    // -- Unknown ----------------------------------------------------------
    mmioStatistics.record(address, isWrite: isWrite)
    if control.firstUnknownMMIO() {
        let direction = isWrite ? "write" : "read"
        log("[v2] unhandled MMIO \(direction) at \(hex(address)) (\(width) byte\(width == 1 ? "" : "s"),"
              + " x\(transferRegister)); reads return 0 from now on")
    }
    try storeResult(0)
    return .keepRunning
}

/// EC 0x18: trapped system register access.
///
/// The PMU registers go to this vCPU's `VirtualPMU`, which answers the ones it
/// implements and says so when a register is not its own. Anything else — and
/// any PMU register the model leaves out — keeps the V2 behaviour: reads return
/// 0 and writes are ignored.
package func handleSystemRegisterTrap(_ index: Int, _ vcpu: hv_vcpu_t, syndrome: UInt64,
                                     pmu: VirtualPMU) throws -> RunOutcome {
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
        let value = rt == 31 ? UInt64(0) : try readRegister(vcpu, try generalRegister(rt))
        if pmu.write(register, value: value) {
            if let line = control.notePerformanceMonitorRegister(register, handled: true) {
                log(line)
            }
        } else if control.firstSystemRegisterTrap() {
            log(String(format: "[v2] trapped system register %@ (x%d, write %@);"
                         + " the write is ignored",
                         register.description, rt, hex(value)))
        }
    } else if let value = pmu.read(register) {
        if rt != 31 {
            try writeRegister(vcpu, try generalRegister(rt), value)
        }
        if let line = control.notePerformanceMonitorRegister(register, handled: true) {
            log(line)
        }
    } else {
        // Not the PMU's: the V2 answer, a read of zero.
        if rt != 31 {
            try writeRegister(vcpu, try generalRegister(rt), 0)
        }
        if control.firstSystemRegisterTrap() {
            log(String(format: "[v2] trapped system register %@ (x%d, read); reads return 0",
                         register.description, rt))
        }
    }

    let pc = try readRegister(vcpu, HV_REG_PC)
    try writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}

/// EC 0x01: WFI or WFE. Sleep until the virtual timer expires (at most 10 ms)
/// or input arrives, so that an idle guest still makes progress and the host
/// does not spin.
package func handleWaitForInterrupt(_ index: Int, _ vcpu: hv_vcpu_t) throws -> RunOutcome {
    control.countWFI(index)

    let controlRegister = try readSystemRegister(vcpu, HV_SYS_REG_CNTV_CTL_EL0)
    let compareValue = try readSystemRegister(vcpu, HV_SYS_REG_CNTV_CVAL_EL0)
    var offset: UInt64 = 0
    try check("hv_vcpu_get_vtimer_offset", hv_vcpu_get_vtimer_offset(vcpu, &offset))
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
        while !control.shouldExit, !externalStopRequested(), monotonicNanos() < deadline {
            if control.consumeInputPending() {
                break
            }
            usleep(500)
        }
    }

    let pc = try readRegister(vcpu, HV_REG_PC)
    try writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}
}
