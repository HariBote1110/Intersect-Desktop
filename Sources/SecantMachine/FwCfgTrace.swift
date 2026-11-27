import Foundation
import Hypervisor
import SecantCore

/// Offsets of the fw_cfg registers the trace decodes (QEMU `docs/specs/fw_cfg.rst`).
package enum FwCfgRegister {
    static let data: UInt64 = 0x00
    static let selector: UInt64 = 0x08
    static let dmaAddress: UInt64 = 0x10
    static let dmaAddressLower: UInt64 = 0x14
}

extension SecantMachine {
/// Logs one fw_cfg register write, decoding the selector and the DMA structure
/// when the write is one of those. Only called with `--trace-fw-cfg`.
package func traceFwCfgWrite(offset: UInt64, size: Int, value: UInt64, memory: GuestMemory) {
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
package func traceFwCfgCompletion(address: UInt64, memory: GuestMemory) {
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
}
