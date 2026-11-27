import Darwin
import Foundation
import Hypervisor
import SecantCore

extension SecantMachine {
// MARK: - MMIO statistics helpers

package func classifyMMIO(_ address: UInt64) -> String {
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
    if tpmDevice != nil, address >= tpmBase, address < tpmBase + tpmSize {
        return "tpm CRB+\(hex(address - tpmBase))"
    }
    return "unknown"
}

package func printMMIOStatistics() {
    guard mmioStatistics.isEnabled else { return }
    let entries = mmioStatistics.top(10)
    log("")
    log("[v2] MMIO statistics: \(mmioStatistics.totalAccesses()) accesses to"
          + " \(mmioStatistics.distinctAddresses()) distinct addresses")
    for (rank, item) in entries.enumerated() {
        log(String(format: "[v2]  %2d. %@  reads=%d writes=%d total=%d  (%@)",
                     rank + 1, hex(item.address), item.entry.reads, item.entry.writes,
                     item.entry.total, classifyMMIO(item.address)))
    }
}
}
