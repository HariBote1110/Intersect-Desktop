// Device tree for the V1 machine.
//
// Written from the Devicetree Specification v0.4 and the Linux bindings listed
// in notes/v1-design.md. No code is taken from QEMU or any other VMM; the node
// layout follows the "Device Tree" section of that design note.

/// Guest physical memory map of the V1 machine.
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

    public init(ramBase: UInt64, ramSize: UInt64, gicDistributorBase: UInt64, gicDistributorSize: UInt64,
                gicRedistributorBase: UInt64, gicRedistributorSize: UInt64, uartBase: UInt64, uartSize: UInt64,
                uartSPI: UInt32, initrdStart: UInt64?, initrdEnd: UInt64?, bootArgs: String) {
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
    }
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

    // /chosen
    builder.beginNode("chosen")
    builder.property("bootargs", string: layout.bootArgs)
    builder.property("stdout-path", string: pl011Path)
    if let initrdStart = layout.initrdStart, let initrdEnd = layout.initrdEnd {
        builder.property("linux,initrd-start", u64s: [initrdStart])
        builder.property("linux,initrd-end", u64s: [initrdEnd])
    }
    builder.endNode()

    // /memory
    builder.beginNode("memory@\(unitAddress(layout.ramBase))")
    builder.property("device_type", string: "memory")
    builder.property("reg", u64s: [layout.ramBase, layout.ramSize])
    builder.endNode()

    // /cpus
    builder.beginNode("cpus")
    builder.property("#address-cells", u32: 1)
    builder.property("#size-cells", u32: 0)
    builder.beginNode("cpu@0")
    builder.property("device_type", string: "cpu")
    builder.property("compatible", string: "arm,arm-v8")
    builder.property("reg", u32: 0)
    builder.property("enable-method", string: "psci")
    builder.endNode()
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

    builder.endNode()  // root

    return builder.finish()
}
