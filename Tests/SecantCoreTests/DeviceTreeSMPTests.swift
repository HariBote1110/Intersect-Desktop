import CryptoKit
import Foundation
import Testing

@testable import SecantCore

// MARK: - Minimal reader used only by these tests
//
// As in DeviceTreeFirmwareTests, the blob is parsed straight from the header
// offsets so that a mistake in FDTBuilder cannot hide behind itself.

private struct SMPNode {
    var name: String
    var properties: [String: [UInt8]] = [:]
    var children: [SMPNode] = []

    func child(_ name: String) -> SMPNode? { children.first { $0.name == name } }
}

private struct SMPReader {
    let bytes: [UInt8]

    func u32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 { value = (value << 8) | UInt32(bytes[offset + index]) }
        return value
    }

    var structOffset: Int { Int(u32(at: 8)) }
    var stringsOffset: Int { Int(u32(at: 12)) }

    func parse() -> SMPNode {
        var cursor = structOffset
        var stack: [SMPNode] = []
        var root: SMPNode?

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
                stack.append(SMPNode(name: name))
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

        return root ?? SMPNode(name: "")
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

private func text(_ bytes: [UInt8]) -> String {
    let trimmed = bytes.last == 0 ? bytes.dropLast() : bytes[...]
    return String(decoding: trimmed, as: UTF8.self)
}

private func hexDigest(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Layouts

/// The V2 reference machine, as used by the firmware tests.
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

// MARK: - Tests

@Suite("DeviceTree SMP")
struct DeviceTreeSMPTests {
    // SHA-256 of the tree as V2 produced it, taken before `cpuCount` existed.
    // One vCPU must keep producing exactly these bytes.
    private static let singleCPUDigest =
        "583ca6e22e92d46fe3a2ff2f4155b0d17e2cd371479ed9b17b34873530e6de09"

    @Test("the default layout asks for one vCPU")
    func defaultCPUCount() {
        #expect(referenceLayout().cpuCount == 1)
    }

    @Test("cpuCount 1 is byte-for-byte unchanged")
    func singleCPUIsUnchanged() {
        var layout = referenceLayout()
        layout.cpuCount = 1
        let blob = buildDeviceTree(layout)
        #expect(blob.count == 2276)
        #expect(hexDigest(blob) == Self.singleCPUDigest)
    }

    @Test("cpuCount 4 adds cpu@0 to cpu@3, each with reg and enable-method")
    func fourCPUs() {
        var layout = referenceLayout()
        layout.cpuCount = 4
        let root = SMPReader(bytes: buildDeviceTree(layout)).parse()

        let cpus = root.child("cpus")!
        #expect(cpus.children.map(\.name) == ["cpu@0", "cpu@1", "cpu@2", "cpu@3"])
        #expect(cells32(cpus.properties["#address-cells"]!) == [1])
        #expect(cells32(cpus.properties["#size-cells"]!) == [0])

        for index in 0..<4 {
            let cpu = cpus.child("cpu@\(index)")!
            #expect(text(cpu.properties["device_type"]!) == "cpu")
            #expect(text(cpu.properties["compatible"]!) == "arm,arm-v8")
            #expect(cells32(cpu.properties["reg"]!) == [UInt32(index)])
            #expect(text(cpu.properties["enable-method"]!) == "psci")
            #expect(cpu.children.isEmpty)
        }
    }

    @Test("the number of cpu nodes follows cpuCount")
    func cpuCountFollowsTheLayout() {
        for count in [2, 3, 8] {
            var layout = referenceLayout()
            layout.cpuCount = count
            let root = SMPReader(bytes: buildDeviceTree(layout)).parse()
            let cpus = root.child("cpus")!
            #expect(cpus.children.count == count)
            #expect(cpus.children.map(\.name) == (0..<count).map { "cpu@\($0)" })
            for index in 0..<count {
                #expect(cells32(cpus.child("cpu@\(index)")!.properties["reg"]!) == [UInt32(index)])
            }
        }
    }

    @Test("firmware mode gets the same vCPUs as direct boot")
    func firmwareModeHasTheSameCPUs() {
        var layout = referenceLayout()
        layout.bootMode = .firmware
        layout.cpuCount = 2
        let root = SMPReader(bytes: buildDeviceTree(layout)).parse()
        #expect(root.child("cpus")!.children.map(\.name) == ["cpu@0", "cpu@1"])
    }

    @Test("growing the tree only appends cpu nodes")
    func extraCPUsAreAppended() {
        // Everything before /cpus and everything after it is unchanged: the
        // /chosen, /memory, /psci and device nodes keep their bytes.
        var single = referenceLayout()
        single.cpuCount = 1
        var quad = referenceLayout()
        quad.cpuCount = 4

        let one = SMPReader(bytes: buildDeviceTree(single)).parse()
        let four = SMPReader(bytes: buildDeviceTree(quad)).parse()
        #expect(one.children.count == four.children.count)
        #expect(one.children.map(\.name) == four.children.map(\.name))

        for name in ["chosen", "memory@40000000", "psci", "timer", "intc@8000000", "pl011@9000000"] {
            #expect(one.child(name)!.properties == four.child(name)!.properties)
        }
    }
}
