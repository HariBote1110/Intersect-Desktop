import CryptoKit
import Foundation
import Testing

@testable import SecantCore

// MARK: - Minimal reader used only by these tests
//
// The kernel-mode output must not change at all, so it is compared as a byte
// string (SHA-256).  The parser below reads every token straight from the
// header offsets and does not use FDTBuilder, so a mistake in the builder cannot
// hide itself.

private struct FwCfgNode {
    var name: String
    var properties: [String: [UInt8]] = [:]
    var children: [FwCfgNode] = []

    func child(_ name: String) -> FwCfgNode? { children.first { $0.name == name } }
}

private struct FwCfgReader {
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
    func parse() -> (FwCfgNode, Int) {
        var cursor = structOffset
        var stack: [FwCfgNode] = []
        var root: FwCfgNode?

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
                stack.append(FwCfgNode(name: name))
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

        return (root ?? FwCfgNode(name: ""), cursor)
    }

    func string(at offset: Int) -> String {
        var end = offset
        while bytes[end] != 0 { end += 1 }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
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

private func hexDigest(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Layouts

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
    layout.fwCfgBase = 0x0902_0000
    return layout
}

// MARK: - Tests

@Suite("DeviceTree fw_cfg node")
struct DeviceTreeFwCfgTests {
    // Hash of the V2 kernel-mode output, as in DeviceTreeFirmwareTests.  The
    // fw_cfg fields are firmware-only, so a kernel tree must keep these bytes.
    private static let plainKernelDigest =
        "583ca6e22e92d46fe3a2ff2f4155b0d17e2cd371479ed9b17b34873530e6de09"

    @Test("kernel mode ignores the fw_cfg fields and stays byte-for-byte unchanged")
    func kernelModeIsUnchanged() {
        var layout = referenceLayout()
        layout.fwCfgBase = 0x0902_0000
        layout.fwCfgSize = 0x18

        let blob = buildDeviceTree(layout)
        #expect(blob.count == 2276)
        #expect(hexDigest(blob) == Self.plainKernelDigest)
        let (root, _) = FwCfgReader(bytes: blob).parse()
        #expect(root.child("fw-cfg@9020000") == nil)
    }

    @Test("firmware mode without a window carries no fw_cfg node")
    func firmwareWithoutWindow() throws {
        var layout = firmwareLayout()
        layout.fwCfgBase = nil

        let (root, _) = FwCfgReader(bytes: buildDeviceTree(layout)).parse()
        #expect(root.children.map(\.name) == [
            "chosen", "memory@40000000", "cpus", "psci", "timer", "intc@8000000",
            "apb-pclk", "pl011@9000000", "pcie@3f000000", "flash@0", "pl031@9010000",
        ])
        #expect(root.children.filter { $0.name.hasPrefix("fw-cfg@") }.isEmpty)
    }

    @Test("firmware mode describes the fw_cfg MMIO window")
    func firmwareFwCfgNode() throws {
        let blob = buildDeviceTree(firmwareLayout())
        let reader = FwCfgReader(bytes: blob)
        let (root, endOffset) = reader.parse()

        #expect(reader.u32(at: 0) == 0xd00d_feed)
        #expect(reader.totalSize == blob.count)
        #expect(endOffset == reader.stringsOffset)

        let node = try #require(root.child("fw-cfg@9020000"))
        #expect(node.children.isEmpty)
        #expect(text(try #require(node.properties["compatible"])) == "qemu,fw-cfg-mmio")
        #expect(try #require(node.properties["reg"]).count == 16)
        #expect(cells64(try #require(node.properties["reg"])) == [0x0902_0000, 0x18])
        // dma-coherent is a flag: present with an empty value.
        #expect(node.properties["dma-coherent"] == [])
    }

    @Test("the fw_cfg node follows fwCfgBase and fwCfgSize")
    func firmwareFwCfgCustomWindow() throws {
        var layout = firmwareLayout()
        layout.fwCfgBase = 0x0800_0000
        layout.fwCfgSize = 0x20

        let (root, _) = FwCfgReader(bytes: buildDeviceTree(layout)).parse()
        let node = try #require(root.child("fw-cfg@8000000"))
        #expect(cells64(try #require(node.properties["reg"])) == [0x0800_0000, 0x20])
        // The default node name must be gone.
        #expect(root.child("fw-cfg@9020000") == nil)
    }

    @Test("the fw_cfg node comes after the other firmware nodes")
    func firmwareFwCfgNodeOrder() throws {
        let (root, _) = FwCfgReader(bytes: buildDeviceTree(firmwareLayout())).parse()
        #expect(root.children.map(\.name) == [
            "chosen", "memory@40000000", "cpus", "psci", "timer", "intc@8000000",
            "apb-pclk", "pl011@9000000", "pcie@3f000000", "flash@0", "pl031@9010000",
            "fw-cfg@9020000",
        ])
    }
}
