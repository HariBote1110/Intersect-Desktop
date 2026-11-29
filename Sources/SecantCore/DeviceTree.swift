// Device tree for the V2 machine (PCIe + virtio-blk on top of V1).
//
// Written from the Devicetree Specification v0.4, the PCI Local Bus / PCIe
// specifications and the Linux bindings listed in notes/v1-design.md and
// notes/v2-design.md. No code is taken from QEMU or any other VMM; the node
// layout follows the "Device Tree" section of the V2 design note.

/// How the guest is started, which decides the shape of `/chosen` and whether
/// the firmware-only nodes are present.
public enum BootMode: Sendable, Equatable {
    /// V1/V2 direct boot: `/chosen` carries bootargs and, when given, the initrd.
    case kernel
    /// V3 firmware boot (edk2): `/chosen` carries only stdout-path, and the
    /// flash and RTC nodes are added.
    case firmware
}

/// Guest physical memory map of the V2 machine.
public struct MachineLayout: Sendable {
    public var ramBase: UInt64
    public var ramSize: UInt64
    public var gicDistributorBase: UInt64
    public var gicDistributorSize: UInt64
    public var gicRedistributorBase: UInt64
    public var gicRedistributorSize: UInt64
    public var uartBase: UInt64          // 0x0900_0000
    public var uartSize: UInt64          // 0x1000
    public var uartSPI: UInt32           // SPI number (INTID - 32). 1
    public var initrdStart: UInt64?
    public var initrdEnd: UInt64?
    public var bootArgs: String

    // PCIe (V2). The ECAM window is 16 MiB (16 buses of 1 MiB) and sits just
    // below guest RAM; the 32-bit MMIO window that holds the BARs sits below it.
    public var pcieECAMBase: UInt64      // 0x3F00_0000
    public var pcieECAMSize: UInt64      // 16 MiB
    public var pcieBusCount: Int         // 16 (buses 0...15)
    public var pcieMMIOBase: UInt64      // 0x1000_0000
    public var pcieMMIOSize: UInt64      // 0x2F00_0000
    public var pcieINTxSPIBase: UInt32   // 3, i.e. INTID 35 for slot 0 pin A
    /// The 64 bit prefetchable window above 4 GiB, present only in 3D mode.
    public var pcieHighWindow: Range<UInt64>? = nil

    // V3 firmware boot. Bank 0 holds the code FD; bank 1 (the variable store)
    // sits at flashBase + flashBankSize. The RTC is a PL031.
    public var bootMode: BootMode = .kernel
    public var flashBase: UInt64 = 0                  // bank 0
    public var flashBankSize: UInt64 = 0x0400_0000
    public var rtcBase: UInt64 = 0x0901_0000
    public var rtcSize: UInt64 = 0x1000
    public var rtcSPI: UInt32 = 2

    // V4 SMP. One `cpu@<i>` node is emitted per vCPU, all of them brought up
    // through PSCI. `cpuCount == 1` reproduces the V2 tree byte for byte.
    public var cpuCount: Int = 1

    // V4a. The fw_cfg MMIO window, present only in firmware mode and only when
    // the machine really has one (`--no-acpi` leaves it out, as does V3).
    public var fwCfgBase: UInt64? = nil
    public var fwCfgSize: UInt64 = 0x18

    // V5 TPM. The CRB device's register block, present only when the machine has
    // a TPM. The node's compatible is the TIS string edk2 looks for; the interface
    // itself is found from the register at offset 0x30.
    public var tpmBase: UInt64? = nil
    public var tpmSize: UInt64 = 0x5000

    public init(ramBase: UInt64, ramSize: UInt64, gicDistributorBase: UInt64, gicDistributorSize: UInt64,
                gicRedistributorBase: UInt64, gicRedistributorSize: UInt64, uartBase: UInt64, uartSize: UInt64,
                uartSPI: UInt32, initrdStart: UInt64?, initrdEnd: UInt64?, bootArgs: String,
                pcieECAMBase: UInt64 = 0x3f00_0000, pcieECAMSize: UInt64 = 0x0100_0000,
                pcieBusCount: Int = 16, pcieMMIOBase: UInt64 = 0x1000_0000,
                pcieMMIOSize: UInt64 = 0x2f00_0000, pcieINTxSPIBase: UInt32 = 3,
                bootMode: BootMode = .kernel, flashBase: UInt64 = 0,
                flashBankSize: UInt64 = 0x0400_0000, rtcBase: UInt64 = 0x0901_0000,
                rtcSize: UInt64 = 0x1000, rtcSPI: UInt32 = 2, cpuCount: Int = 1,
                fwCfgBase: UInt64? = nil, fwCfgSize: UInt64 = 0x18) {
        self.ramBase = ramBase
        self.ramSize = ramSize
        self.gicDistributorBase = gicDistributorBase
        self.gicDistributorSize = gicDistributorSize
        self.gicRedistributorBase = gicRedistributorBase
        self.gicRedistributorSize = gicRedistributorSize
        self.uartBase = uartBase
        self.uartSize = uartSize
        self.uartSPI = uartSPI
        self.initrdStart = initrdStart
        self.initrdEnd = initrdEnd
        self.bootArgs = bootArgs
        self.pcieECAMBase = pcieECAMBase
        self.pcieECAMSize = pcieECAMSize
        self.pcieBusCount = pcieBusCount
        self.pcieMMIOBase = pcieMMIOBase
        self.pcieMMIOSize = pcieMMIOSize
        self.pcieINTxSPIBase = pcieINTxSPIBase
        self.bootMode = bootMode
        self.flashBase = flashBase
        self.flashBankSize = flashBankSize
        self.rtcBase = rtcBase
        self.rtcSize = rtcSize
        self.rtcSPI = rtcSPI
        self.cpuCount = cpuCount
        self.fwCfgBase = fwCfgBase
        self.fwCfgSize = fwCfgSize
    }
}

/// SPI number (INTID - 32) wired to pin `pin` (1 = INTA ... 4 = INTD) of PCI
/// slot `slot`, using the usual four-slot swizzle of the PCI specification.
public func pcieSPIForSlotPin(base: UInt32, slot: Int, pin: UInt8) -> UInt32 {
    guard pin >= 1, pin <= 4 else { return base }
    return base + UInt32(((slot % 4) + Int(pin) - 1) % 4)
}

/// phandle values. Fixed so that the design note and the tree stay in step.
private let gicPhandle: UInt32 = 1
private let apbPClockPhandle: UInt32 = 2

/// Lowercase hexadecimal with no leading zeroes, as required for node unit
/// addresses and for `stdout-path`.
private func unitAddress(_ value: UInt64) -> String {
    String(value, radix: 16, uppercase: false)
}

/// Interrupt specifier shared by the four EL1 timer PPIs: level triggered,
/// active high (0xF04 = 0b1111_0000_0100).
private let timerInterruptFlags: UInt32 = 0xF04

/// Builds the flattened device tree blob handed to the kernel in `x0`.
public func buildDeviceTree(_ layout: MachineLayout) -> [UInt8] {
    var builder = FDTBuilder()
    let pl011Path = "/pl011@\(unitAddress(layout.uartBase))"

    // Root node.
    builder.beginNode("")
    builder.property("#address-cells", u32: 2)
    builder.property("#size-cells", u32: 2)
    builder.property("compatible", string: "linux,dummy-virt")
    builder.property("interrupt-parent", u32: gicPhandle)

    // /chosen. In firmware mode the firmware builds the command line itself and
    // loads nothing, so only stdout-path is passed on.
    builder.beginNode("chosen")
    if layout.bootMode == .kernel {
        builder.property("bootargs", string: layout.bootArgs)
    }
    builder.property("stdout-path", string: pl011Path)
    if layout.bootMode == .kernel,
       let initrdStart = layout.initrdStart, let initrdEnd = layout.initrdEnd {
        builder.property("linux,initrd-start", u64s: [initrdStart])
        builder.property("linux,initrd-end", u64s: [initrdEnd])
    }
    builder.endNode()

    // /memory. The firmware pass keeps one range only (the 16-byte reg the
    // design note asks for).
    builder.beginNode("memory@\(unitAddress(layout.ramBase))")
    builder.property("device_type", string: "memory")
    builder.property("reg", u64s: [layout.ramBase, layout.ramSize])
    builder.endNode()

    // /cpus. One node per vCPU; PSCI brings up everything but cpu@0.
    builder.beginNode("cpus")
    builder.property("#address-cells", u32: 1)
    builder.property("#size-cells", u32: 0)
    for index in 0 ..< max(layout.cpuCount, 1) {
        builder.beginNode("cpu@\(unitAddress(UInt64(index)))")
        builder.property("device_type", string: "cpu")
        builder.property("compatible", string: "arm,arm-v8")
        builder.property("reg", u32: UInt32(index))
        builder.property("enable-method", string: "psci")
        builder.endNode()
    }
    builder.endNode()

    // /psci
    builder.beginNode("psci")
    builder.property("compatible", strings: ["arm,psci-1.0", "arm,psci-0.2"])
    builder.property("method", string: "hvc")
    builder.endNode()

    // /timer (four PPIs: secure physical, non-secure physical, virtual, hypervisor)
    builder.beginNode("timer")
    builder.property("compatible", string: "arm,armv8-timer")
    builder.property("interrupts", u32s: [
        1, 13, timerInterruptFlags,
        1, 14, timerInterruptFlags,
        1, 11, timerInterruptFlags,
        1, 10, timerInterruptFlags,
    ])
    builder.flag("always-on")
    builder.endNode()

    // /intc (GICv3 distributor followed by the redistributor region)
    builder.beginNode("intc@\(unitAddress(layout.gicDistributorBase))")
    builder.property("compatible", string: "arm,gic-v3")
    builder.property("#interrupt-cells", u32: 3)
    // The interrupt-map of /pcie encodes the parent unit address with two
    // cells, so the interrupt controller must advertise two.
    builder.property("#address-cells", u32: 2)
    builder.property("#size-cells", u32: 2)
    builder.flag("interrupt-controller")
    builder.property("reg", u64s: [
        layout.gicDistributorBase, layout.gicDistributorSize,
        layout.gicRedistributorBase, layout.gicRedistributorSize,
    ])
    builder.property("phandle", u32: gicPhandle)
    builder.endNode()

    // /apb-pclk (fixed 24 MHz reference clock for the UART)
    builder.beginNode("apb-pclk")
    builder.property("compatible", string: "fixed-clock")
    builder.property("#clock-cells", u32: 0)
    builder.property("clock-frequency", u32: 24_000_000)
    builder.property("clock-output-names", string: "clk24mhz")
    builder.property("phandle", u32: apbPClockPhandle)
    builder.endNode()

    // /pl011 (interrupt specifier is SPI 1, level triggered, active high)
    builder.beginNode("pl011@\(unitAddress(layout.uartBase))")
    builder.property("compatible", strings: ["arm,pl011", "arm,primecell"])
    builder.property("reg", u64s: [layout.uartBase, layout.uartSize])
    builder.property("interrupts", u32s: [0, layout.uartSPI, 4])
    builder.property("clocks", u32s: [apbPClockPhandle, apbPClockPhandle])
    builder.property("clock-names", strings: ["uartclk", "apb_pclk"])
    builder.endNode()

    // /pcie (ECAM host bridge, "pci-host-ecam-generic")
    builder.beginNode("pcie@\(unitAddress(layout.pcieECAMBase))")
    builder.property("compatible", string: "pci-host-ecam-generic")
    builder.property("device_type", string: "pci")
    builder.property("#address-cells", u32: 3)
    builder.property("#size-cells", u32: 2)
    builder.property("#interrupt-cells", u32: 1)
    builder.property("reg", u64s: [layout.pcieECAMBase, layout.pcieECAMSize])
    builder.property("bus-range", u32s: [0, UInt32(max(layout.pcieBusCount - 1, 0))])
    // One 32-bit non-prefetchable MMIO window. Child address: the PCI address
    // space type (0x0200_0000 = 32-bit memory), then the high 32 bits of the
    // child address; parent address and size use the root node's cell sizes.
    var ranges: [UInt32] = [
        0x0200_0000, 0, UInt32(truncatingIfNeeded: layout.pcieMMIOBase),
        0, UInt32(truncatingIfNeeded: layout.pcieMMIOBase),
        0, UInt32(truncatingIfNeeded: layout.pcieMMIOSize),
    ]
    // The 64 bit window: space code 0x0300_0000 (64 bit memory, not prefetchable),
    // as QEMU's FDT_PCI_RANGE_MMIO_64BIT writes it. edk2 ignores any other code.
    // Child, parent and size are each written as two cells, high cell first.
    if let window = layout.pcieHighWindow {
        let size = window.upperBound - window.lowerBound
        ranges += [
            0x0300_0000,
            UInt32(truncatingIfNeeded: window.lowerBound >> 32), UInt32(truncatingIfNeeded: window.lowerBound),
            UInt32(truncatingIfNeeded: window.lowerBound >> 32), UInt32(truncatingIfNeeded: window.lowerBound),
            UInt32(truncatingIfNeeded: size >> 32), UInt32(truncatingIfNeeded: size),
        ]
    }
    builder.property("ranges", u32s: ranges)
    // Only the slot number (low two bits, since the swizzle repeats every four
    // slots) and the interrupt pin are significant for the map lookup.
    builder.property("interrupt-map-mask", u32s: [0x1800, 0, 0, 7])
    var interruptMap = [UInt32]()
    interruptMap.reserveCapacity(16 * 10)
    for slot in 0 ..< 4 {
        for pin in UInt32(1) ... 4 {
            let spi = pcieSPIForSlotPin(base: layout.pcieINTxSPIBase, slot: slot, pin: UInt8(pin))
            interruptMap.append(UInt32(slot) << 11)  // device number in the bus address
            interruptMap.append(0)
            interruptMap.append(0)
            interruptMap.append(pin)
            interruptMap.append(gicPhandle)
            interruptMap.append(0)  // parent unit address (high)
            interruptMap.append(0)  // parent unit address (low)
            interruptMap.append(0)  // SPI type
            interruptMap.append(spi)  // SPI number
            interruptMap.append(4)  // level triggered, active high
        }
    }
    builder.property("interrupt-map", u32s: interruptMap)
    builder.flag("dma-coherent")
    builder.endNode()

    // /tpm: the CRB device. edk2 finds the TPM only by this compatible string.
    if let tpmBase = layout.tpmBase {
        builder.beginNode("tpm@\(unitAddress(tpmBase))")
        builder.property("compatible", string: "tcg,tpm-tis-mmio")
        builder.property("reg", u64s: [tpmBase, layout.tpmSize])
        builder.endNode()
    }

    if layout.bootMode == .firmware {
        // /flash: two 64 MiB CFI banks. Bank 0 is the code FD and bank 1 the
        // variable store; edk2 takes the first bank that does not overlap the
        // code as the variable area.
        builder.beginNode("flash@\(unitAddress(layout.flashBase))")
        builder.property("compatible", string: "cfi-flash")
        builder.property("reg", u64s: [
            layout.flashBase, layout.flashBankSize,
            layout.flashBase + layout.flashBankSize, layout.flashBankSize,
        ])
        builder.property("bank-width", u32: 4)
        builder.endNode()

        // /pl031: PrimeCell RTC, interrupt SPI 2, on the APB clock.
        builder.beginNode("pl031@\(unitAddress(layout.rtcBase))")
        builder.property("compatible", strings: ["arm,pl031", "arm,primecell"])
        builder.property("reg", u64s: [layout.rtcBase, layout.rtcSize])
        builder.property("interrupts", u32s: [0, layout.rtcSPI, 4])
        builder.property("clocks", u32s: [apbPClockPhandle])
        builder.property("clock-names", string: "apb_pclk")
        builder.endNode()

        // /fw-cfg: the QEMU firmware configuration MMIO window. It is inside the
        // 16-byte general purpose register block the specification defines, and
        // the firmware writes to it through its own MMU, so dma-coherent tells
        // the OS the device's DMA view matches the CPU's.
        if let fwCfgBase = layout.fwCfgBase {
            builder.beginNode("fw-cfg@\(unitAddress(fwCfgBase))")
            builder.property("compatible", string: "qemu,fw-cfg-mmio")
            builder.property("reg", u64s: [fwCfgBase, layout.fwCfgSize])
            builder.flag("dma-coherent")
            builder.endNode()
        }
    }

    builder.endNode()  // root

    return builder.finish()
}
