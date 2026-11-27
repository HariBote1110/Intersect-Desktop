import Testing

@testable import SecantCore

// MARK: - Minimal reader used only by the tests

/// A node of a parsed devicetree, kept as an ordered list of children and
/// properties so that nesting and names can be compared.
private struct ParsedNode {
    var name: String
    var properties: [String: [UInt8]] = [:]
    /// Offsets of the property names in the strings block, keyed by name, used
    /// to check that repeated names share one entry.
    var nameOffsets: [String: Int] = [:]
    var children: [ParsedNode] = []

    func child(_ name: String) -> ParsedNode? { children.first { $0.name == name } }
}

private struct ParsedHeader {
    var magic: UInt32
    var totalsize: UInt32
    var offDtStruct: UInt32
    var offDtStrings: UInt32
    var offMemRsvmap: UInt32
    var version: UInt32
    var lastCompVersion: UInt32
    var bootCpuidPhys: UInt32
    var sizeDtStrings: UInt32
    var sizeDtStruct: UInt32
}

private struct Reader {
    let bytes: [UInt8]

    func u32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 {
            value = (value << 8) | UInt32(bytes[offset + index])
        }
        return value
    }

    func header() -> ParsedHeader {
        ParsedHeader(
            magic: u32(at: 0),
            totalsize: u32(at: 4),
            offDtStruct: u32(at: 8),
            offDtStrings: u32(at: 12),
            offMemRsvmap: u32(at: 16),
            version: u32(at: 20),
            lastCompVersion: u32(at: 24),
            bootCpuidPhys: u32(at: 28),
            sizeDtStrings: u32(at: 32),
            sizeDtStruct: u32(at: 36)
        )
    }

    /// Parses the structure block starting at `offset`, returning the root node
    /// and the offset one past the FDT_END token.
    func parseTree(at offset: Int) -> (ParsedNode, Int) {
        var cursor = offset
        var stack: [ParsedNode] = []
        var root: ParsedNode?
        let stringsOffset = Int(header().offDtStrings)

        func token() -> UInt32 {
            let value = u32(at: cursor)
            cursor += 4
            return value
        }

        loop: while cursor < bytes.count {
            switch token() {
            case 1:  // FDT_BEGIN_NODE
                let name = string(at: cursor)
                let length = name.utf8.count + 1
                cursor += length + (4 - length % 4) % 4
                stack.append(ParsedNode(name: name))
            case 2:  // FDT_END_NODE
                let node = stack.removeLast()
                if stack.isEmpty {
                    root = node
                } else {
                    stack[stack.count - 1].children.append(node)
                }
            case 3:  // FDT_PROP
                let length = Int(u32(at: cursor))
                let nameOffset = Int(u32(at: cursor + 4))
                cursor += 8
                let name = string(at: stringsOffset + nameOffset)
                stack[stack.count - 1].properties[name] = Array(bytes[cursor..<(cursor + length)])
                stack[stack.count - 1].nameOffsets[name] = nameOffset
                cursor += length + (4 - length % 4) % 4
            case 9:  // FDT_END
                break loop
            default:
                Issue.record("unknown token at \(cursor)")
                break loop
            }
        }

        return (root ?? ParsedNode(name: ""), cursor)
    }

    func string(at offset: Int) -> String {
        var end = offset
        while bytes[end] != 0 { end += 1 }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }
}

private func u32s(_ bytes: [UInt8]) -> [UInt32] {
    stride(from: 0, to: bytes.count, by: 4).map { start in
        var value: UInt32 = 0
        for index in start..<(start + 4) { value = (value << 8) | UInt32(bytes[index]) }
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

// MARK: - A tree used by several tests

private func buildSampleTree() -> [UInt8] {
    var builder = FDTBuilder()
    builder.beginNode("")
    builder.property("compatible", string: "linux,dummy-virt")
    builder.property("#address-cells", u32: 2)
    builder.property("#size-cells", u32: 2)
    builder.beginNode("chosen")
    builder.property("bootargs", string: "console=ttyAMA0")
    builder.property("linux,initrd-start", u64s: [0x4000_0000, 0x1_0000_0000])
    builder.endNode()
    builder.beginNode("memory@40000000")
    builder.property("device_type", string: "memory")
    builder.property("reg", u32s: [0x0, 0x4000_0000, 0x0, 0x4000_0000])
    builder.endNode()
    builder.beginNode("cpus")
    builder.property("#address-cells", u32: 1)
    builder.property("#size-cells", u32: 0)
    builder.beginNode("cpu@0")
    builder.property("device_type", string: "cpu")
    builder.property("compatible", strings: ["arm,arm-v8", "arm,cortex-a57"])
    builder.property("reg", u32s: [0])
    builder.endNode()
    builder.endNode()
    builder.beginNode("intc@8000000")
    builder.property("compatible", string: "arm,gic-v3")
    builder.flag("interrupt-controller")
    builder.property("#interrupt-cells", u32: 3)
    builder.property("phandle", u32: 1)
    builder.property("raw", bytes: [0xde, 0xad, 0x01])
    builder.endNode()
    builder.endNode()
    return builder.finish()
}

// MARK: - Tests

@Suite("FDT")
struct FDTTests {
    @Test("header fields are consistent with the blob")
    func headerConsistency() {
        let blob = buildSampleTree()
        let reader = Reader(bytes: blob)
        let header = reader.header()

        #expect(header.magic == 0xd00d_feed)
        #expect(header.version == 17)
        #expect(header.lastCompVersion == 16)
        #expect(header.bootCpuidPhys == 0)
        #expect(Int(header.totalsize) == blob.count)

        // Reservation block, structure block and strings block must lie inside
        // the blob and in the documented order.
        #expect(Int(header.offMemRsvmap) == 40)
        #expect(header.offMemRsvmap >= 40)
        #expect(header.offDtStruct > header.offMemRsvmap)
        #expect(header.offDtStrings >= header.offDtStruct)
        #expect(Int(header.offDtStrings + header.sizeDtStrings) <= blob.count)
        #expect(Int(header.offDtStruct + header.sizeDtStruct) <= blob.count)
        #expect(header.offDtStrings == header.offDtStruct + header.sizeDtStruct)

        // Alignment requirements: 8 bytes for the reservation block, 4 bytes
        // for the structure and strings blocks; the whole blob is 4-byte aligned.
        #expect(header.offMemRsvmap % 8 == 0)
        #expect(header.offDtStruct % 4 == 0)
        #expect(header.offDtStrings % 4 == 0)
        #expect(header.sizeDtStruct % 4 == 0)
        #expect(header.sizeDtStrings % 4 == 0)
        #expect(blob.count % 4 == 0)
    }

    @Test("memory reservation block contains only the terminator")
    func emptyReservationBlock() {
        let blob = buildSampleTree()
        let reader = Reader(bytes: blob)
        let header = reader.header()
        let start = Int(header.offMemRsvmap)

        #expect(blob[start..<(start + 16)].allSatisfy { $0 == 0 })
        // The structure block starts immediately after the single terminator.
        #expect(start + 16 == Int(header.offDtStruct))
    }

    @Test("node nesting and names round-trip")
    func nestingRoundTrip() throws {
        let blob = buildSampleTree()
        let reader = Reader(bytes: blob)
        let header = reader.header()
        let (root, endOffset) = reader.parseTree(at: Int(header.offDtStruct))

        #expect(root.name == "")
        #expect(root.children.map(\.name) == ["chosen", "memory@40000000", "cpus", "intc@8000000"])

        let cpus = try #require(root.child("cpus"))
        #expect(cpus.children.map(\.name) == ["cpu@0"])
        #expect(cpus.child("cpu@0")?.children.isEmpty == true)
        #expect(root.child("chosen")?.children.isEmpty == true)

        // The structure block ends exactly at the strings block and the
        // FDT_END token is accounted for by size_dt_struct.
        #expect(endOffset == Int(header.offDtStrings))
        #expect(endOffset - Int(header.offDtStruct) == Int(header.sizeDtStruct))
    }

    @Test("property values round-trip")
    func propertyValues() throws {
        let blob = buildSampleTree()
        let reader = Reader(bytes: blob)
        let (root, _) = reader.parseTree(at: Int(reader.header().offDtStruct))

        #expect(text(try #require(root.properties["compatible"])) == "linux,dummy-virt")
        #expect(u32s(try #require(root.properties["#address-cells"])) == [2])
        #expect(u32s(try #require(root.properties["#size-cells"])) == [2])

        let chosen = try #require(root.child("chosen"))
        #expect(text(try #require(chosen.properties["bootargs"])) == "console=ttyAMA0")
        let initrd = try #require(chosen.properties["linux,initrd-start"])
        #expect(initrd.count == 16)
        var values: [UInt64] = []
        for index in stride(from: 0, to: initrd.count, by: 8) {
            var value: UInt64 = 0
            for offset in 0..<8 { value = (value << 8) | UInt64(initrd[index + offset]) }
            values.append(value)
        }
        #expect(values == [0x4000_0000, 0x1_0000_0000])

        let memory = try #require(root.child("memory@40000000"))
        #expect(text(try #require(memory.properties["device_type"])) == "memory")
        #expect(u32s(try #require(memory.properties["reg"])) == [0x0, 0x4000_0000, 0x0, 0x4000_0000])

        let cpu = try #require(root.child("cpus")?.child("cpu@0"))
        #expect(texts(try #require(cpu.properties["compatible"])) == ["arm,arm-v8", "arm,cortex-a57"])
        #expect(u32s(try #require(cpu.properties["reg"])) == [0])

        let intc = try #require(root.child("intc@8000000"))
        #expect(try #require(intc.properties["interrupt-controller"]).isEmpty)
        #expect(u32s(try #require(intc.properties["#interrupt-cells"])) == [3])
        #expect(u32s(try #require(intc.properties["phandle"])) == [1])
        #expect(try #require(intc.properties["raw"]) == [0xde, 0xad, 0x01])
    }

    @Test("property names are shared in the strings block")
    func sharedStrings() {
        var builder = FDTBuilder()
        builder.beginNode("")
        builder.property("compatible", string: "a")
        builder.beginNode("child")
        builder.property("compatible", string: "b")
        builder.property("status", string: "okay")
        builder.endNode()
        builder.endNode()
        let blob = builder.finish()
        let reader = Reader(bytes: blob)
        let header = reader.header()

        let strings = blob[Int(header.offDtStrings)..<(Int(header.offDtStrings) + Int(header.sizeDtStrings))]
        let entries = strings.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #expect(entries == ["compatible", "status"])

        // Both property records must reference the same name offset.
        let (root, _) = reader.parseTree(at: Int(header.offDtStruct))
        #expect(root.nameOffsets["compatible"] == root.child("child")?.nameOffsets["compatible"])
        #expect(root.nameOffsets["compatible"] != root.child("child")?.nameOffsets["status"])
        #expect(root.child("child")?.properties["compatible"] == Array("b".utf8) + [0])
    }

    @Test("an empty tree still produces a well-formed blob")
    func emptyTree() {
        var builder = FDTBuilder()
        builder.beginNode("")
        builder.endNode()
        let blob = builder.finish()
        let reader = Reader(bytes: blob)
        let header = reader.header()

        #expect(header.magic == 0xd00d_feed)
        #expect(Int(header.totalsize) == blob.count)
        #expect(blob.count % 4 == 0)
        #expect(header.sizeDtStrings == 0)

        let (root, endOffset) = reader.parseTree(at: Int(header.offDtStruct))
        #expect(root.name == "")
        #expect(root.children.isEmpty)
        #expect(endOffset == Int(header.offDtStrings))
    }

    @Test("structure block values are four-byte aligned")
    func structureAlignment() {
        var builder = FDTBuilder()
        builder.beginNode("")
        builder.property("odd", string: "abc")   // 4 bytes including NUL
        builder.property("even", string: "ab")   // 3 bytes including NUL
        builder.beginNode("node-with-a-rather-long-name-123")  // 34 bytes with NUL
        builder.property("one-byte", bytes: [0x7f])
        builder.endNode()
        builder.endNode()
        let blob = builder.finish()
        let reader = Reader(bytes: blob)
        let header = reader.header()

        #expect(Int(header.offDtStruct) % 4 == 0)
        #expect(Int(header.sizeDtStruct) % 4 == 0)

        let (root, endOffset) = reader.parseTree(at: Int(header.offDtStruct))
        #expect(root.properties["odd"] == Array("abc".utf8) + [0])
        #expect(root.properties["even"] == Array("ab".utf8) + [0])
        #expect(root.children.first?.properties["one-byte"] == [0x7f])
        #expect(endOffset == Int(header.offDtStruct) + Int(header.sizeDtStruct))
    }
}
