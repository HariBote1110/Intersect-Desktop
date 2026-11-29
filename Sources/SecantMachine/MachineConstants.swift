// MARK: - Machine layout (guest physical addresses)

package let ramBase: UInt64 = 0x4000_0000
package let gicDistributorBase: UInt64 = 0x0800_0000
package let gicRedistributorBase: UInt64 = 0x0a00_0000
/// Largest redistributor region the design allows: 0x0A00_0000..0x0C00_0000.
package let gicRedistributorMaximumSize: UInt64 = 0x0200_0000
package let uartBase: UInt64 = 0x0900_0000
package let uartSize: UInt64 = 0x1000
package let uartSPI: UInt32 = 1

// V3 firmware boot. Bank 0 of the flash holds the code FD and is mapped at
// address zero; bank 1, the variable store, is emulated over the --vars file.
package let flashBase: UInt64 = 0
package let flashBankSize: UInt64 = 0x0400_0000
package let rtcBase: UInt64 = 0x0901_0000
package let rtcSize: UInt64 = 0x1000
package let rtcSPI: UInt32 = 2
/// The firmware looks for the device tree at the start of RAM and keeps its SEC
/// stack at RAM + 0x7C000, so the blob has to stay below that.
package let firmwareDTBLimit: UInt64 = 0x7_C000

// V4a. The fw_cfg MMIO window sits between the RTC and the UART; the GICv2m
// style MSI frame sits just above the distributor. The MSI INTIDs (80...143)
// must not collide with the wired SPIs (PL011 33, PL031 34, INTx 35...38).
package let fwCfgBase: UInt64 = 0x0902_0000
package let fwCfgSize: UInt64 = 0x18
package let msiFrameBase: UInt64 = 0x0802_0000
package let msiINTIDBase: UInt32 = 80
package let msiINTIDCount: UInt32 = 64

// Generic Event Device (ACPI mode only), which carries the power button. One 4 KiB
// page in the platform device area, clear of the UART (0x0900_0000), the PL031
// (0x0901_0000) and fw_cfg (0x0902_0000). SPI 7 (INTID 39) is the lowest SPI not
// in use: 1 UART, 2 PL031, 3...6 INTx, and the MSI INTIDs 80...143 above.
package let genericEventDeviceBase: UInt64 = 0x0908_0000
package let genericEventDeviceSize: UInt64 = 0x1000
package let genericEventDeviceSPI: UInt32 = 7

// PCIe. The ECAM window is one 1 MiB configuration space per bus.
package let pcieECAMBase: UInt64 = 0x3f00_0000
package let pcieECAMSize: UInt64 = 0x0100_0000
package let pcieBusCount = 16
package let pcieMMIOBase: UInt64 = 0x1000_0000
package let pcieMMIOSize: UInt64 = 0x2f00_0000
/// First SPI number used for INTx (INTID 35 for slot 0 pin A).
package let pcieINTxSPIBase: UInt32 = 3

package let kernelLoadOffset: UInt64 = 0x20_0000
package let initrdAlignment: UInt64 = 0x20_0000
package let dtbRegionSize: UInt64 = 0x20_0000

package let initialCPSR: UInt64 = 0x3c5  // EL1h, D/A/I/F masked
package let maximumIdleNanos: UInt64 = 10_000_000  // 10 ms cap for WFI/WFE

/// Policy cap on `--cpus`, from the design note: Windows 11 wants two or more,
/// and eight is the most that is worth running. The start-up check takes the
/// smaller of this, the hypervisor's own maximum and the number of
/// redistributors that fit the reserved window, so a smaller GIC lowers it.
package let maximumVCpuCount = SecantMachineConfiguration.maximumCPUCount

// V5. The CRB TPM (T3): five 4 KiB localities, in the hole between the
// redistributors (which end at 0x0C00_0000 at most) and the rest of the map.
package let tpmBase: UInt64 = 0x0C00_0000
package let tpmSize: UInt64 = 0x5000

/// The 64 bit prefetchable PCI memory window above 4 GiB, and the IPA size the VM
/// needs for it. Only the 3D configuration asks for the window.
package struct PCIHighWindowPlan: Equatable, Sendable {
    package let ipaBits: UInt32
    package let window: Range<UInt64>
}

package enum PCIHighWindowError: Error, Equatable, CustomStringConvertible {
    /// The hypervisor's largest IPA is too small to hold the 32 GiB window.
    case ipaTooSmall(maximumIPABits: UInt32)
    /// Guest RAM reaches into the window.
    case ramOverlapsWindow(ramEnd: UInt64, windowBase: UInt64)

    package var description: String {
        switch self {
        case .ipaTooSmall(let bits):
            return "the hypervisor allows a \(bits) bit IPA, too small for the 64 bit PCI window (needs 36)"
        case .ramOverlapsWindow(let ramEnd, let windowBase):
            return "guest RAM ends at \(hex(ramEnd)), inside the 64 bit PCI window at \(hex(windowBase))"
                + "; lower --memory-mib"
        }
    }
}

/// Chooses the 64 bit window and IPA size from the hypervisor's largest IPA.
/// A 40 bit or larger IPA gets 256 GiB at 512 GiB; a 36 bit IPA gets 32 GiB at 32 GiB.
package func pciHighWindowPlan(maximumIPABits: UInt32, ramEnd: UInt64) -> Result<PCIHighWindowPlan, PCIHighWindowError> {
    let plan: PCIHighWindowPlan
    if maximumIPABits >= 40 {
        plan = PCIHighWindowPlan(ipaBits: 40, window: 0x80_0000_0000..<0xC0_0000_0000)
    } else if maximumIPABits >= 36 {
        plan = PCIHighWindowPlan(ipaBits: maximumIPABits, window: 0x8_0000_0000..<0x10_0000_0000)
    } else {
        return .failure(.ipaTooSmall(maximumIPABits: maximumIPABits))
    }
    guard ramEnd <= plan.window.lowerBound else {
        return .failure(.ramOverlapsWindow(ramEnd: ramEnd, windowBase: plan.window.lowerBound))
    }
    return .success(plan)
}

/// Parses `--virtio-gpu-hostmem` sizes such as `8G` or `512M`: a power of two from
/// 64 MiB to 64 GiB. Returns nil for anything else.
package func parseVirtioGPUHostMemory(_ text: String) -> UInt64? {
    let upper = text.uppercased()
    guard let unit = upper.last, unit == "M" || unit == "G" else { return nil }
    guard let count = UInt64(upper.dropLast()), count > 0, count <= 1 << 20 else { return nil }
    let bytes = count * (unit == "G" ? 1 << 30 : 1 << 20)
    guard bytes >= 64 << 20, bytes <= 64 << 30, bytes & (bytes - 1) == 0 else { return nil }
    return bytes
}

/// Why the TPM window does not fit above the redistributor region, or nil when it does.
package func tpmPlacementProblem(redistributorEnd: UInt64) -> String? {
    guard redistributorEnd <= tpmBase else {
        return "redistributor region ends at \(hex(redistributorEnd)), inside the TPM window"
            + " \(hex(tpmBase))..\(hex(tpmBase + tpmSize))"
    }
    return nil
}
