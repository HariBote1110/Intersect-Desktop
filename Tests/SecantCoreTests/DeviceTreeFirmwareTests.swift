import CryptoKit
import Foundation
import Testing

@testable import SecantCore

// MARK: - Minimal reader used only by these tests
//
// The kernel-mode output must not change at all, so the blob is compared as a
// byte string (SHA-256) as well as parsed.  The parser below is deliberately
// independent of FDTBuilder so that a mistake in the builder cannot hide
// itself: every token is read straight from the header offsets.

private struct FirmwareNode {
    var name: String
    var properties: [String: [UInt8]] = [:]
    var children: [FirmwareNode] = []

    func child(_ name: String) -> FirmwareNode? { children.first { $0.name == name } }
}

private struct FirmwareReader {
    let bytes: [UInt8]

    func u32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 { value = (value << 8) | UInt32(bytes[offset + index]) }
        return value
    }

    var structOffset: Int { Int(u32(at: 8)) }
    var stringsOffset: Int { Int(u32(at: 12)) }
    var totalSize: Int { Int(u32(at: 4)) }

    /// Parses the structure block and returns the root node together with the
    /// offset just past the FDT_END token.
    func parse() -> (FirmwareNode, Int) {
        var cursor = structOffset
        var stack: [FirmwareNode] = []
        var root: FirmwareNode?

        func takeU32() -> UInt32 {
            let value = u32(at: cursor)
            cursor += 4
            return value
        }

        loop: while cursor < bytes.count {
            switch takeU32() {
            case 1:  // FDT_BEGIN_NODE
                let name = string(at: cursor)
                let length = name.utf8.count + 1
                cursor += length + (4 - length % 4) % 4
                stack.append(FirmwareNode(name: name))
            case 2:  // FDT_END_NODE
                let node = stack.removeLast()
                if stack.isEmpty {
                    root = node
                } else {
                    stack[stack.count - 1].children.append(node)
                }
            case 3:  // FDT_PROP
                let length = Int(takeU32())
                let nameOffset = Int(takeU32())
                let name = string(at: stringsOffset + nameOffset)
                stack[stack.count - 1].properties[name] = Array(bytes[cursor..<(cursor + length)])
                cursor += length + (4 - length % 4) % 4
            case 9:  // FDT_END
                break loop
            default:
                Issue.record("unknown token at \(cursor)")
                break loop
            }
        }

        return (root ?? FirmwareNode(name: ""), cursor)
    }

    func string(at offset: Int) -> String {
        var end = offset
        while bytes[end] != 0 { end += 1 }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }
}

/// Big-endian 32-bit cells of a property value.
private func cells32(_ bytes: [UInt8]) -> [UInt32] {
    stride(from: 0, to: bytes.count - bytes.count % 4, by: 4).map { start in
        var value: UInt32 = 0
        for index in start..<(start + 4) { value = (value << 8) | UInt32(bytes[index]) }
        return value
    }
}

/// Big-endian 64-bit cells of a property value (two cells per value).
private func cells64(_ bytes: [UInt8]) -> [UInt64] {
    stride(from: 0, to: bytes.count - bytes.count % 8, by: 8).map { start in
        var value: UInt64 = 0
        for index in start..<(start + 8) { value = (value << 8) | UInt64(bytes[index]) }
        return value
    }
}

private func text(_ bytes: [UInt8]) -> String {
    let trimmed = bytes.last == 0 ? bytes.dropLast() : bytes[...]
    return String(decoding: trimmed, as: UTF8.self)
}

private func texts(_ bytes: [UInt8]) -> [String] {
    var result: [String] = []
    var current = [UInt8]()
    for byte in bytes {
        if byte == 0 {
            result.append(String(decoding: current, as: UTF8.self))
            current.removeAll()
        } else {
            current.append(byte)
        }
    }
    return result
}

private func hexDigest(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Layouts

/// The machine the V1/V2 direct-boot path describes.  The firmware tests start
/// from the same values and only change the mode (and, where a test says so, a
/// single field).
private func referenceLayout() -> MachineLayout {
    MachineLayout(
        ramBase: 0x4000_0000,
        ramSize: 0x800_0000,
        gicDistributorBase: 0x0800_0000,
        gicDistributorSize: 0x1_0000,
        gicRedistributorBase: 0x0A00_0000,
        gicRedistributorSize: 0xf6_0000,
        uartBase: 0x0900_0000,
        uartSize: 0x1000,
        uartSPI: 1,
        initrdStart: nil,
        initrdEnd: nil,
        bootArgs: ""
    )
}

private func firmwareLayout() -> MachineLayout {
    var layout = referenceLayout()
    layout.bootMode = .firmware
    return layout
}

// MARK: - Tests

@Suite("DeviceTree firmware mode")
struct DeviceTreeFirmwareTests {
    // Hashes of the V2 output, computed before BootMode existed.  The kernel
    // mode must keep producing exactly these bytes.
    private static let plainKernelDigest =
        "583ca6e22e92d46fe3a2ff2f4155b0d17e2cd371479ed9b17b34873530e6de09"
    private static let initrdKernelDigest =
        "8581a235aa3350bcaed6e3e1d8e0f1d2cdff96eed9732adb3ac77e85282f3bcd"

    @Test("kernel mode without initrd is byte-for-byte unchanged")
    func kernelModeWithoutInitrd() {
        let blob = buildDeviceTree(referenceLayout())
        #expect(blob.count == 2276)
        #expect(hexDigest(blob) == Self.plainKernelDigest)
    }

    @Test("kernel mode with initrd and bootargs is byte-for-byte unchanged")
    func kernelModeWithInitrd() {
        var layout = referenceLayout()
        layout.initrdStart = 0x4800_0000
        layout.initrdEnd = 0x4900_0000
        layout.bootArgs = "console=ttyAMA0"
        let blob = buildDeviceTree(layout)
        #expect(blob.count == 2364)
        #expect(hexDigest(blob) == Self.initrdKernelDigest)
    }

    @Test("the default boot mode is kernel")
    func defaultBootModeIsKernel() {
        #expect(referenceLayout().bootMode == .kernel)
        // Defaults from the interface note.
        let layout = referenceLayout()
        #expect(layout.flashBase == 0)
        #expect(layout.flashBankSize == 0x0400_0000)
        #expect(layout.rtcBase == 0x0901_0000)
        #expect(layout.rtcSize == 0x1000)
        #expect(layout.rtcSPI == 2)
    }

    @Test("a kernel-mode tree carries no flash or RTC node")
    func kernelModeHasNoFirmwareNodes() throws {
        let (root, _) = FirmwareReader(bytes: buildDeviceTree(referenceLayout())).parse()
        #expect(root.child("flash@0") == nil)
        #expect(root.child("pl031@9010000") == nil)
    }

    @Test("firmware mode keeps every V2 node")
    func firmwareModeKeepsV2Nodes() throws {
        let blob = buildDeviceTree(firmwareLayout())
        let reader = FirmwareReader(bytes: blob)
        let (root, endOffset) = reader.parse()

        #expect(reader.u32(at: 0) == 0xd00d_feed)
        #expect(reader.totalSize == blob.count)
        #expect(endOffset == reader.stringsOffset)
        #expect(root.name == "")

        #expect(root.children.map(\.name) == [
            "chosen", "memory@40000000", "cpus", "psci", "timer", "intc@8000000",
            "apb-pclk", "pl011@9000000", "pcie@3f000000", "flash@0", "pl031@9010000",
        ])

        #expect(cells32(try #require(root.properties["#address-cells"])) == [2])
        #expect(cells32(try #require(root.properties["#size-cells"])) == [2])
        #expect(text(try #require(root.properties["compatible"])) == "linux,dummy-virt")
        #expect(cells32(try #require(root.properties["interrupt-parent"])) == [1])

        let cpus = try #require(root.child("cpus"))
        #expect(cpus.children.map(\.name) == ["cpu@0"])
        let cpu = try #require(cpus.child("cpu@0"))
        #expect(text(try #require(cpu.properties["compatible"])) == "arm,arm-v8")
        #expect(cells32(try #require(cpu.properties["reg"])) == [0])

        let psci = try #require(root.child("psci"))
        #expect(texts(try #require(psci.properties["compatible"]))
            == ["arm,psci-1.0", "arm,psci-0.2"])
        #expect(text(try #require(psci.properties["method"])) == "hvc")

        let timer = try #require(root.child("timer"))
        #expect(try #require(timer.properties["interrupts"]).count == 48)
        #expect(cells32(try #require(timer.properties["interrupts"])).prefix(3) == [1, 13, 0xF04])

        let intc = try #require(root.child("intc@8000000"))
        #expect(text(try #require(intc.properties["compatible"])) == "arm,gic-v3")
        #expect(cells64(try #require(intc.properties["reg"]))
            == [0x0800_0000, 0x1_0000, 0x0A00_0000, 0xf6_0000])

        let clock = try #require(root.child("apb-pclk"))
        #expect(cells32(try #require(clock.properties["phandle"])) == [2])

        let pl011 = try #require(root.child("pl011@9000000"))
        #expect(cells32(try #require(pl011.properties["interrupts"])) == [0, 1, 4])
    }

    @Test("firmware /chosen has stdout-path and nothing else")
    func firmwareChosenHasOnlyStdoutPath() throws {
        var layout = firmwareLayout()
        // The direct-boot fields must be ignored in firmware mode.
        layout.bootArgs = "console=ttyAMA0"
        layout.initrdStart = 0x4800_0000
        layout.initrdEnd = 0x4900_0000

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        let chosen = try #require(root.child("chosen"))

        #expect(Set(chosen.properties.keys) == ["stdout-path"])
        #expect(text(try #require(chosen.properties["stdout-path"])) == "/pl011@9000000")
        #expect(chosen.properties["linux,initrd-start"] == nil)
        #expect(chosen.properties["linux,initrd-end"] == nil)
        #expect(chosen.properties["bootargs"] == nil)
        #expect(chosen.children.isEmpty)
    }

    @Test("firmware /memory reg stays one 16-byte range")
    func firmwareMemoryRegIsSingleRange() throws {
        var layout = firmwareLayout()
        layout.ramBase = 0x8000_0000
        layout.ramSize = 0x1_0000_0000

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        let memory = try #require(root.child("memory@80000000"))

        let reg = try #require(memory.properties["reg"])
        #expect(reg.count == 16)
        #expect(cells64(reg) == [0x8000_0000, 0x1_0000_0000])
        // Both cells of each u64 are written big-endian: base 0x8000_0000 has
        // an empty high word, size 0x1_0000_0000 has 1 in its high word.
        #expect(Array(reg[0..<8]) == [0, 0, 0, 0, 0x80, 0, 0, 0])
        #expect(Array(reg[8..<16]) == [0, 0, 0, 1, 0, 0, 0, 0])
        #expect(text(try #require(memory.properties["device_type"])) == "memory")
    }

    @Test("firmware /flash@0 describes both 64 MiB banks at the default base")
    func firmwareFlashNode() throws {
        let (root, _) = FirmwareReader(bytes: buildDeviceTree(firmwareLayout())).parse()
        let flash = try #require(root.child("flash@0"))

        #expect(flash.children.isEmpty)
        #expect(text(try #require(flash.properties["compatible"])) == "cfi-flash")

        let reg = try #require(flash.properties["reg"])
        #expect(reg.count == 32)
        #expect(cells64(reg) == [0, 0x0400_0000, 0x0400_0000, 0x0400_0000])
        // Byte-level: <0 0 0 0x4000000>, <0 0x4000000 0 0x4000000>.
        #expect(Array(reg[0..<8]) == [0, 0, 0, 0, 0, 0, 0, 0])
        #expect(Array(reg[8..<16]) == [0, 0, 0, 0, 0x04, 0, 0, 0])
        #expect(Array(reg[16..<24]) == [0, 0, 0, 0, 0x04, 0, 0, 0])
        #expect(Array(reg[24..<32]) == [0, 0, 0, 0, 0x04, 0, 0, 0])

        let bankWidth = try #require(flash.properties["bank-width"])
        #expect(bankWidth == [0, 0, 0, 4])
        #expect(cells32(bankWidth) == [4])
    }

    @Test("firmware /flash follows flashBase and flashBankSize")
    func firmwareFlashCustomBase() throws {
        var layout = firmwareLayout()
        layout.flashBase = 0x1000_0000
        layout.flashBankSize = 0x0200_0000

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        let flash = try #require(root.child("flash@10000000"))
        #expect(cells64(try #require(flash.properties["reg"]))
            == [0x1000_0000, 0x0200_0000, 0x1200_0000, 0x0200_0000])
        #expect(cells32(try #require(flash.properties["bank-width"])) == [4])
    }

    @Test("firmware /flash keeps a bank above 4 GiB in its high cells")
    func firmwareFlashAboveFourGigabytes() throws {
        var layout = firmwareLayout()
        layout.flashBase = 0x1_0000_0000
        layout.flashBankSize = 0x0400_0000

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        let flash = try #require(root.child("flash@100000000"))
        let reg = try #require(flash.properties["reg"])
        #expect(reg.count == 32)
        #expect(cells64(reg) == [0x1_0000_0000, 0x0400_0000, 0x1_0400_0000, 0x0400_0000])
        #expect(Array(reg[0..<8]) == [0, 0, 0, 1, 0, 0, 0, 0])
        #expect(Array(reg[24..<32]) == [0, 0, 0, 0, 0x04, 0, 0, 0])
    }

    @Test("firmware /pl031@9010000 has the PrimeCell RTC properties")
    func firmwareRTCNode() throws {
        let (root, _) = FirmwareReader(bytes: buildDeviceTree(firmwareLayout())).parse()
        let rtc = try #require(root.child("pl031@9010000"))

        #expect(rtc.children.isEmpty)
        #expect(texts(try #require(rtc.properties["compatible"]))
            == ["arm,pl031", "arm,primecell"])

        let reg = try #require(rtc.properties["reg"])
        #expect(reg.count == 16)
        #expect(cells64(reg) == [0x0901_0000, 0x1000])

        let interrupts = try #require(rtc.properties["interrupts"])
        #expect(interrupts.count == 12)
        #expect(cells32(interrupts) == [0, 2, 4])

        let clocks = try #require(rtc.properties["clocks"])
        #expect(clocks.count == 4)
        #expect(cells32(clocks) == [2])  // apb-pclk phandle
        #expect(text(try #require(rtc.properties["clock-names"])) == "apb_pclk")
    }

    @Test("firmware /pl031 follows rtcBase, rtcSize and rtcSPI")
    func firmwareRTCCustomValues() throws {
        var layout = firmwareLayout()
        layout.rtcBase = 0x0902_0000
        layout.rtcSize = 0x0800
        layout.rtcSPI = 0

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        let rtc = try #require(root.child("pl031@9020000"))
        #expect(cells64(try #require(rtc.properties["reg"])) == [0x0902_0000, 0x0800])
        #expect(cells32(try #require(rtc.properties["interrupts"])) == [0, 0, 4])
        // The old default node name must be gone.
        #expect(root.child("pl031@9010000") == nil)
    }

    @Test("zero-sized ranges and an out-of-range SPI are written verbatim")
    func firmwareBoundaryValues() throws {
        var layout = firmwareLayout()
        layout.ramSize = 0
        layout.flashBankSize = 0
        layout.rtcSize = 0
        layout.rtcSPI = 0xFFFF

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()

        // A zero size still produces a well-formed range rather than being
        // dropped, and the second bank collapses onto the first base.
        let memory = try #require(root.child("memory@40000000"))
        #expect(try #require(memory.properties["reg"]).count == 16)
        #expect(cells64(try #require(memory.properties["reg"])) == [0x4000_0000, 0])

        let flash = try #require(root.child("flash@0"))
        #expect(cells64(try #require(flash.properties["reg"])) == [0, 0, 0, 0])

        let rtc = try #require(root.child("pl031@9010000"))
        #expect(cells64(try #require(rtc.properties["reg"])) == [0x0901_0000, 0])
        // No masking or clamping: the SPI number is passed through as given.
        #expect(cells32(try #require(rtc.properties["interrupts"])) == [0, 0xFFFF, 4])
    }

    @Test("firmware node names use lowercase hex without leading zeroes")
    func firmwareNodeNamesUseUnitAddressStyle() throws {
        var layout = firmwareLayout()
        layout.flashBase = 0x0000_0100
        layout.rtcBase = 0x0000_00A0

        let (root, _) = FirmwareReader(bytes: buildDeviceTree(layout)).parse()
        #expect(root.child("flash@100") != nil)
        #expect(root.child("pl031@a0") != nil)
    }
}
