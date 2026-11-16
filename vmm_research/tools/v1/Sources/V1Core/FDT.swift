// Flattened devicetree (DTB) builder.
//
// The output follows Devicetree Specification v0.4, chapter 5 ("Flattened
// Devicetree Format") with version 17 and last_comp_version 16.  Written from
// the specification; no code taken from other implementations.
//
// The blob is laid out as:
//
//   header (40 bytes) | memory reservation block | structure block | strings block
//
// Every header field and every structure-block token/value is big-endian, and
// all token payloads are padded to a four-byte boundary.

public struct FDTBuilder {
    private static let magic: UInt32 = 0xd00d_feed
    private static let headerSize = 40
    private static let reservationEntrySize = 16
    private static let version: UInt32 = 17
    private static let lastCompatibleVersion: UInt32 = 16

    private static let tokenBeginNode: UInt32 = 0x1
    private static let tokenEndNode: UInt32 = 0x2
    private static let tokenProperty: UInt32 = 0x3
    private static let tokenEnd: UInt32 = 0x9

    private var structure = [UInt8]()
    private var strings = [UInt8]()
    private var stringOffsets = [String: UInt32]()

    public init() {}

    // MARK: - Nodes

    /// Starts a node.  The root node uses the empty name.
    public mutating func beginNode(_ name: String) {
        Self.appendU32(Self.tokenBeginNode, to: &structure)
        Self.appendNulTerminated(name, to: &structure)
    }

    public mutating func endNode() {
        Self.appendU32(Self.tokenEndNode, to: &structure)
    }

    // MARK: - Properties

    public mutating func property(_ name: String, u32: UInt32) {
        var value = [UInt8]()
        Self.appendU32(u32, to: &value)
        appendProperty(name, value: value)
    }

    public mutating func property(_ name: String, u32s: [UInt32]) {
        var value = [UInt8]()
        value.reserveCapacity(u32s.count * 4)
        for element in u32s { Self.appendU32(element, to: &value) }
        appendProperty(name, value: value)
    }

    /// Each value is written as two big-endian cells, i.e. as a 64-bit
    /// big-endian word.
    public mutating func property(_ name: String, u64s: [UInt64]) {
        var value = [UInt8]()
        value.reserveCapacity(u64s.count * 8)
        for element in u64s { Self.appendU64(element, to: &value) }
        appendProperty(name, value: value)
    }

    public mutating func property(_ name: String, string: String) {
        appendProperty(name, value: Self.nulTerminatedBytes(string))
    }

    public mutating func property(_ name: String, strings: [String]) {
        var value = [UInt8]()
        for element in strings { value.append(contentsOf: Self.nulTerminatedBytes(element)) }
        appendProperty(name, value: value)
    }

    public mutating func property(_ name: String, bytes: [UInt8]) {
        appendProperty(name, value: bytes)
    }

    /// A property without a value (zero length).
    public mutating func flag(_ name: String) {
        appendProperty(name, value: [])
    }

    // MARK: - Output

    /// Serialises the accumulated tree into a complete DTB blob.
    public func finish() -> [UInt8] {
        let offMemRsvmap = UInt32(Self.headerSize)
        let reservationBlockSize = UInt32(Self.reservationEntrySize)
        let offStruct = offMemRsvmap + reservationBlockSize
        // The structure block ends with FDT_END, and the strings block is NUL
        // padded to a four-byte boundary; both sizes include that padding.
        let sizeStruct = UInt32(structure.count) + 4
        let offStrings = offStruct + sizeStruct
        let sizeStrings = UInt32(Self.paddedCount(strings.count))
        let totalSize = offStrings + sizeStrings

        var blob = [UInt8]()
        blob.reserveCapacity(Int(totalSize))

        Self.appendU32(Self.magic, to: &blob)
        Self.appendU32(totalSize, to: &blob)
        Self.appendU32(offStruct, to: &blob)
        Self.appendU32(offStrings, to: &blob)
        Self.appendU32(offMemRsvmap, to: &blob)
        Self.appendU32(Self.version, to: &blob)
        Self.appendU32(Self.lastCompatibleVersion, to: &blob)
        Self.appendU32(0, to: &blob)  // boot_cpuid_phys
        Self.appendU32(sizeStrings, to: &blob)
        Self.appendU32(sizeStruct, to: &blob)

        // The memory reservation block holds only the terminating entry.
        for _ in 0..<Self.reservationEntrySize { blob.append(0) }

        blob.append(contentsOf: structure)
        Self.appendU32(Self.tokenEnd, to: &blob)
        blob.append(contentsOf: strings)
        let stringsPadding = Int(sizeStrings) - strings.count
        if stringsPadding > 0 {
            for _ in 0..<stringsPadding { blob.append(0) }
        }
        return blob
    }

    // MARK: - Helpers

    /// Rounds a byte count up to a four-byte boundary.
    private static func paddedCount(_ count: Int) -> Int {
        count + (4 - count % 4) % 4
    }

    private mutating func appendProperty(_ name: String, value: [UInt8]) {
        let nameOffset = offsetOfString(name)
        Self.appendU32(Self.tokenProperty, to: &structure)
        Self.appendU32(UInt32(value.count), to: &structure)
        Self.appendU32(nameOffset, to: &structure)
        structure.append(contentsOf: value)
        Self.appendPadding(to: &structure, after: value.count)
    }

    /// Returns the offset of `name` in the strings block, appending it on first
    /// use so that repeated property names share one entry.
    private mutating func offsetOfString(_ name: String) -> UInt32 {
        if let existing = stringOffsets[name] { return existing }
        let offset = UInt32(strings.count)
        strings.append(contentsOf: Self.nulTerminatedBytes(name))
        stringOffsets[name] = offset
        return offset
    }

    private static func nulTerminatedBytes(_ string: String) -> [UInt8] {
        var bytes = Array(string.utf8)
        bytes.append(0)
        return bytes
    }

    /// Appends a NUL-terminated string and pads it to a four-byte boundary.
    private static func appendNulTerminated(_ string: String, to buffer: inout [UInt8]) {
        let bytes = nulTerminatedBytes(string)
        buffer.append(contentsOf: bytes)
        appendPadding(to: &buffer, after: bytes.count)
    }

    private static func appendPadding(to buffer: inout [UInt8], after count: Int) {
        let remainder = count % 4
        if remainder != 0 {
            for _ in 0..<(4 - remainder) { buffer.append(0) }
        }
    }

    private static func appendU32(_ value: UInt32, to buffer: inout [UInt8]) {
        buffer.append(UInt8(truncatingIfNeeded: value >> 24))
        buffer.append(UInt8(truncatingIfNeeded: value >> 16))
        buffer.append(UInt8(truncatingIfNeeded: value >> 8))
        buffer.append(UInt8(truncatingIfNeeded: value))
    }

    private static func appendU64(_ value: UInt64, to buffer: inout [UInt8]) {
        for shift in stride(from: 56, through: 0, by: -8) {
            buffer.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }
}
