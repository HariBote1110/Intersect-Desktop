import Foundation
import Testing

@testable import SecantCore

// MARK: - A very small AML reader
//
// Enough to walk the objects that buildDSDT emits: package lengths, name
// segments and the term lists inside Scope/Device.

private func readPackageLength(_ bytes: [UInt8], at offset: Int) -> (value: Int, size: Int) {
    let first = Int(bytes[offset])
    let extra = (first >> 6) & 0x03
    if extra == 0 {
        return (first & 0x3F, 1)
    }
    var value = first & 0x0F
    for index in 0..<extra {
        value |= Int(bytes[offset + 1 + index]) << (4 + 8 * index)
    }
    return (value, 1 + extra)
}

private func readNameSeg(_ bytes: [UInt8], at offset: Int) -> String {
    String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii)!
}

private func readNameString(_ bytes: [UInt8], at offset: Int) -> (name: String, size: Int) {
    if bytes[offset] == 0x5C {
        return ("\\" + readNameSeg(bytes, at: offset + 1), 5)
    }
    return (readNameSeg(bytes, at: offset), 4)
}

private func readDWord(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16
        | UInt32(bytes[offset + 3]) << 24
}

private func readQWord(_ bytes: [UInt8], at offset: Int) -> UInt64 {
    UInt64(readDWord(bytes, at: offset)) | UInt64(readDWord(bytes, at: offset + 4)) << 32
}

/// Length of the data object that starts at `offset`.
private func dataObjectLength(_ bytes: [UInt8], at offset: Int) -> Int {
    switch bytes[offset] {
    case 0x00, 0x01:                    // Zero, One
        return 1
    case 0x0A:
        return 2
    case 0x0B:
        return 3
    case 0x0C:
        return 5
    case 0x0E:
        return 9
    case 0x0D:                          // String
        var end = offset + 1
        while bytes[end] != 0x00 { end += 1 }
        return end + 1 - offset
    case 0x11, 0x12:                    // Buffer, Package
        return 1 + readPackageLength(bytes, at: offset + 1).value
    default:
        Issue.record("unknown AML object 0x\(String(bytes[offset], radix: 16))")
        return 1
    }
}

private struct ParsedDevice {
    let name: String
    let body: Range<Int>
}

/// Walks a term list that contains only Device objects, which is all the DSDT
/// puts directly inside `\_SB_`.
private func parseDevices(_ bytes: [UInt8], in range: Range<Int>) -> [ParsedDevice] {
    var devices: [ParsedDevice] = []
    var position = range.lowerBound
    while position < range.upperBound {
        #expect(bytes[position] == 0x5B)
        #expect(bytes[position + 1] == 0x82)
        let (value, size) = readPackageLength(bytes, at: position + 2)
        let nameOffset = position + 2 + size
        let end = position + 2 + value
        devices.append(
            ParsedDevice(name: readNameSeg(bytes, at: nameOffset),
                         body: (nameOffset + 4)..<end))
        position = end
    }
    return devices
}

private func scopeBody(of dsdt: [UInt8]) -> Range<Int> {
    let headerSize = 36
    #expect(dsdt[headerSize] == 0x10) // ScopeOp
    let (value, size) = readPackageLength(dsdt, at: headerSize + 1)
    let name = readNameString(dsdt, at: headerSize + 1 + size)
    #expect(name.name == "\\_SB_")
    return (headerSize + 1 + size + name.size)..<(headerSize + 1 + value)
}

/// Collects the top-level `Name(name, data)` declarations of a device body and
/// returns the offset of each data object, keyed by name. Methods are skipped;
/// their encoding is checked separately.
private func nameValues(_ bytes: [UInt8], in body: Range<Int>) -> [String: Int] {
    var values: [String: Int] = [:]
    var position = body.lowerBound
    while position < body.upperBound {
        if bytes[position] == 0x14 { // MethodOp
            position += 1 + readPackageLength(bytes, at: position + 1).value
            continue
        }
        #expect(bytes[position] == 0x08) // NameOp
        let name = readNameSeg(bytes, at: position + 1)
        let dataOffset = position + 5
        values[name] = dataOffset
        position = dataOffset + dataObjectLength(bytes, at: dataOffset)
    }
    return values
}

/// Every offset at which `sequence` occurs in `bytes`.
private func occurrences(of sequence: [UInt8], in bytes: [UInt8]) -> [Int] {
    guard !sequence.isEmpty, bytes.count >= sequence.count else { return [] }
    return (0...(bytes.count - sequence.count)).filter {
        Array(bytes[$0..<($0 + sequence.count)]) == sequence
    }
}

/// The `_OSC` method this DSDT gives to PCI0: it acknowledges every capability
/// it is handed.
private let oscMethod: [UInt8] = [0x14, 0x08, 0x5F, 0x4F, 0x53, 0x43,
                                  0x04, 0xA4, 0x6B]

private func deviceBody(_ name: String, in dsdt: [UInt8]) -> Range<Int> {
    let devices = parseDevices(dsdt, in: scopeBody(of: dsdt))
    guard let device = devices.first(where: { $0.name == name }) else {
        Issue.record("device \(name) is missing")
        return 0..<0
    }
    return device.body
}

private let testPlatform = ACPIPlatform(cpuCount: 2)

// MARK: - PkgLength

@Test func packageLengthSingleByte() {
    // 62 body bytes give L = 63, the largest one-byte encoding.
    #expect(AML.packageLength(bodyLength: 62) == [0x3F])
    #expect(AML.packageLength(bodyLength: 0) == [0x01])
    #expect(AML.packageLength(bodyLength: 4) == [0x05])
}

@Test func packageLengthTwoBytes() {
    // 63 body bytes give L = 65, which no longer fits one byte: n = 1.
    #expect(AML.packageLength(bodyLength: 63) == [0x41, 0x04])
    // 4093 body bytes give L = 4095 = 0x0FFF, the largest n = 1 encoding.
    #expect(AML.packageLength(bodyLength: 4093) == [0x4F, 0xFF])
    // 4094 body bytes give L = 4097 = 2^12 + 1, so n = 2.
    #expect(AML.packageLength(bodyLength: 4094) == [0x81, 0x00, 0x01])
}

@Test func packageLengthThreeBytes() {
    // 1_048_572 body bytes give L = 0x0FFFFF, the largest n = 2 encoding.
    #expect(AML.packageLength(bodyLength: 1_048_572) == [0x8F, 0xFF, 0xFF])
    // One more body byte gives L = 2^20 + 1, so n = 3.
    #expect(AML.packageLength(bodyLength: 1_048_573) == [0xC1, 0x00, 0x00, 0x01])
}

@Test func packageLengthOfLargeBodyIsSelfConsistent() {
    for bodyLength in [0, 1, 62, 63, 4093, 4094, 1_048_572, 1_048_573, 70_000_000] {
        let encoded = AML.packageLength(bodyLength: bodyLength)
        let (value, size) = readPackageLength(encoded, at: 0)
        #expect(value == bodyLength + encoded.count)
        #expect(size == encoded.count)
    }
}

// MARK: - Integers

@Test func integerEncodingUsesTheNarrowestWidth() {
    #expect(AML.integer(0) == [0x00])
    #expect(AML.integer(1) == [0x01])
    #expect(AML.integer(2) == [0x0A, 0x02])
    #expect(AML.integer(0xFF) == [0x0A, 0xFF])
    #expect(AML.integer(0x100) == [0x0B, 0x00, 0x01])
    #expect(AML.integer(0xFFFF) == [0x0B, 0xFF, 0xFF])
    #expect(AML.integer(0x1_0000) == [0x0C, 0x00, 0x00, 0x01, 0x00])
    #expect(AML.integer(0xFFFF_FFFF) == [0x0C, 0xFF, 0xFF, 0xFF, 0xFF])
    #expect(AML.integer(0x1_0000_0000) == [0x0E, 0, 0, 0, 0, 1, 0, 0, 0])
    #expect(AML.integer(0x0123_4567_89AB_CDEF)
            == [0x0E, 0xEF, 0xCD, 0xAB, 0x89, 0x67, 0x45, 0x23, 0x01])
}

@Test func fixedWidthIntegersIgnoreTheValue() {
    #expect(AML.dword(0) == [0x0C, 0, 0, 0, 0])
    #expect(AML.dword(0x080A_D041) == [0x0C, 0x41, 0xD0, 0x0A, 0x08])
    #expect(AML.qword(0) == [0x0E, 0, 0, 0, 0, 0, 0, 0, 0])
    #expect(AML.qword(0x3F00_0000) == [0x0E, 0x00, 0x00, 0x00, 0x3F, 0, 0, 0, 0])
}

// MARK: - Names, strings, buffers and packages

@Test func nameSegmentsArePaddedWithUnderscores() {
    #expect(AML.nameSeg("_SB_") == [0x5F, 0x53, 0x42, 0x5F])
    #expect(AML.nameSeg("C") == [0x43, 0x5F, 0x5F, 0x5F])
    #expect(AML.nameSeg("COM0") == [0x43, 0x4F, 0x4D, 0x30])
}

@Test func stringsAreNulTerminated() {
    #expect(AML.string("ACPI0007") == [0x0D] + Array("ACPI0007".utf8) + [0x00])
}

@Test func bufferAndPackageWrapTheirPayload() {
    #expect(AML.buffer([0x01, 0x02]) == [0x11, 0x05, 0x0A, 0x02, 0x01, 0x02])
    #expect(AML.packageObject([AML.integer(0)]) == [0x12, 0x03, 0x01, 0x00])
    #expect(AML.packageObject([AML.integer(0), AML.integer(1)])
            == [0x12, 0x04, 0x02, 0x00, 0x01])
}

@Test func scopeAndDeviceCarryTheirTermList() {
    #expect(AML.scope("\\_SB_", []) == [0x10, 0x06, 0x5C, 0x5F, 0x53, 0x42, 0x5F])
    #expect(AML.device("COM0", []) == [0x5B, 0x82, 0x05, 0x43, 0x4F, 0x4D, 0x30])
    #expect(AML.device("COM0", [AML.integer(0)])
            == [0x5B, 0x82, 0x06, 0x43, 0x4F, 0x4D, 0x30, 0x00])
    #expect(AML.scope("\\_SB_", [AML.device("COM0", []), AML.device("PCI0", [])])
            == [0x10, 0x14, 0x5C, 0x5F, 0x53, 0x42, 0x5F,
                0x5B, 0x82, 0x05, 0x43, 0x4F, 0x4D, 0x30,
                0x5B, 0x82, 0x05, 0x50, 0x43, 0x49, 0x30])
    #expect(AML.name("_UID", [0x00]) == [0x08, 0x5F, 0x55, 0x49, 0x44, 0x00])
}

// MARK: - Methods

@Test func methodEncodesTheOSCStub() {
    // 14 08 = MethodOp and a PkgLength of 8 (itself and the 7 bytes after it),
    // then the NameSeg, MethodFlags 04 and the body `Return (Arg3)`.
    #expect(AML.method("_OSC", argumentCount: 4, [0xA4, 0x6B]) == oscMethod)
    #expect(oscMethod.count == 9)
}

@Test func methodFlagsCarryTheArgumentCount() {
    // Bit 3 is Serialized (clear here), bits 4-6 are the SyncLevel (zero here),
    // so the flags byte is the argument count alone.
    #expect(AML.method("_OSC", argumentCount: 0, []) == [0x14, 0x06, 0x5F, 0x4F, 0x53, 0x43, 0x00])
    #expect(AML.method("_OSC", argumentCount: 7, [0xA4, 0x6B])
            == [0x14, 0x08, 0x5F, 0x4F, 0x53, 0x43, 0x07, 0xA4, 0x6B])
}

@Test func methodPackageLengthCoversItsOwnEncoding() {
    let body: [UInt8] = Array(repeating: 0xA4, count: 70)
    let encoded = AML.method("_OSC", argumentCount: 4, body)
    #expect(encoded[0] == 0x14)
    let (value, size) = readPackageLength(encoded, at: 1)
    #expect(value == encoded.count - 1)
    #expect(size == 2) // 73 bytes of payload no longer fit one byte
    #expect(Array(encoded[(1 + size + 4 + 1)...]) == body)
}

// MARK: - EISAID

@Test func eisaIdentifiersAreDWords() {
    #expect(AML.eisaID("PNP0A08") == [0x0C, 0x41, 0xD0, 0x0A, 0x08])
    #expect(AML.eisaID("PNP0A03") == [0x0C, 0x41, 0xD0, 0x0A, 0x03])
    #expect(AML.eisaID("PNP0C02") == [0x0C, 0x41, 0xD0, 0x0C, 0x02])
}

// MARK: - Resource descriptors

@Test func memory32FixedDescriptor() {
    // A large descriptor: tag 1 byte + length 2 bytes (little endian, excluding
    // tag and length) + information (RW) + base + length = 12 bytes, so 9 bytes
    // follow the length field.
    #expect(AML.memory32Fixed(base: 0x0900_0000, length: 0x1000)
            == [0x86, 0x09, 0x00, 0x01, 0x00, 0x00, 0x00, 0x09, 0x00, 0x10, 0x00, 0x00])
}

@Test func extendedInterruptDescriptor() {
    // 89 06 00 + flags + count + GSI = 9 bytes, so 6 bytes follow the length.
    #expect(AML.interrupt(33)
            == [0x89, 0x06, 0x00, 0x01, 0x01, 0x21, 0x00, 0x00, 0x00])
}

@Test func wordBusNumberDescriptor() {
    // 88 0D 00 + bus type, general flags, type specific + five words = 16
    // bytes, so 13 bytes follow the length.
    #expect(AML.wordBusNumber(min: 0, max: 15)
            == [0x88, 0x0D, 0x00, 0x02, 0x0C, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x0F, 0x00, 0x00, 0x00, 0x10, 0x00])
}

@Test func dWordMemoryDescriptor() {
    // 87 17 00 + memory type, general flags, type specific + five dwords = 26
    // bytes, so 23 bytes follow the length.
    #expect(AML.dWordMemory(min: 0x1000_0000, max: 0x3EFF_FFFF)
            == [0x87, 0x17, 0x00, 0x00, 0x0C, 0x01,
                0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x10,
                0xFF, 0xFF, 0xFF, 0x3E,
                0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x2F])
}

@Test func largeDescriptorLengthsMatchTheArray() {
    // ACPI 6.5 §6.4.3: a large resource descriptor starts with the tag, then a
    // two byte little endian length that counts everything after those three
    // bytes.
    let descriptors: [(name: String, bytes: [UInt8])] = [
        ("Memory32Fixed", AML.memory32Fixed(base: 0x0900_0000, length: 0x1000)),
        ("ExtendedInterrupt", AML.interrupt(33)),
        ("WordBusNumber", AML.wordBusNumber(min: 0, max: 15)),
        ("DWordMemory", AML.dWordMemory(min: 0x1000_0000, max: 0x3EFF_FFFF))
    ]
    for descriptor in descriptors {
        let bytes = descriptor.bytes
        #expect(bytes.count > 3, "\(descriptor.name) is a large descriptor")
        #expect(bytes[0] & 0x80 == 0x80, "\(descriptor.name) has the large tag bit")
        let declared = Int(bytes[1]) | Int(bytes[2]) << 8
        #expect(1 + 2 + declared == bytes.count,
                "\(descriptor.name) declares \(declared) bytes")
    }
}

@Test func resourceTemplateEndsWithTheEndTag() {
    let template = AML.resourceTemplate([AML.memory32Fixed(base: 0x0900_0000, length: 0x1000)])
    #expect(Array(template.suffix(2)) == [0x79, 0x00])
    #expect(template[0] == 0x11)
    // PkgLength covers the BufferSize object (2 bytes), 12 descriptor bytes and
    // the 2 byte end tag, plus itself.
    #expect(template[1] == 0x11)
}

// MARK: - DSDT header

@Test func dsdtHeader() {
    let dsdt = buildDSDT(testPlatform)
    #expect(Array(dsdt[0..<4]) == Array("DSDT".utf8))
    #expect(readDWord(dsdt, at: 4) == UInt32(dsdt.count))
    #expect(dsdt[8] == 2)                      // Revision
    #expect(dsdt[9] == 0)                      // Checksum stays zero
    #expect(String(bytes: dsdt[10..<16], encoding: .ascii) == "INTRSC")
    #expect(String(bytes: dsdt[16..<24], encoding: .ascii) == "INTRSCVM")
    #expect(readDWord(dsdt, at: 24) == 1)      // OEM Revision
    #expect(String(bytes: dsdt[28..<32], encoding: .ascii) == "INTR")
    #expect(readDWord(dsdt, at: 32) == 1)      // Creator Revision
}

@Test func dsdtLengthMatchesTheEncodedBytes() {
    for platform in [testPlatform, ACPIPlatform(cpuCount: 1),
                     ACPIPlatform(cpuCount: 16, busCount: 256)] {
        let dsdt = buildDSDT(platform)
        #expect(readDWord(dsdt, at: 4) == UInt32(truncatingIfNeeded: dsdt.count))
    }
}

@Test func pciRootHasExactlyOneOSCMethod() {
    let dsdt = buildDSDT(testPlatform)
    #expect(occurrences(of: oscMethod, in: dsdt).count == 1)
}

@Test func pciRootOSCMethodClosesTheDevice() {
    let dsdt = buildDSDT(testPlatform)
    let body = deviceBody("PCI0", in: dsdt)
    let offset = occurrences(of: oscMethod, in: dsdt)[0]
    #expect(body.contains(offset), "_OSC belongs to PCI0")
    // It comes after every Name the device declares, so it closes the body.
    let values = nameValues(dsdt, in: body)
    #expect(values.count == 9)
    let lastObject = values.values.max()!
    let lastEnd = lastObject + dataObjectLength(dsdt, at: lastObject)
    #expect(offset == lastEnd)
    #expect(offset + oscMethod.count == body.upperBound)
}

// MARK: - DSDT structure

@Test func scopeHoldsTheDevicesInOrder() {
    let dsdt = buildDSDT(testPlatform)
    let body = scopeBody(of: dsdt)
    #expect(body.upperBound == dsdt.count)
    #expect(parseDevices(dsdt, in: body).map(\.name) == ["C000", "C001", "COM0", "PCI0", "RES0"])
}

@Test func oneDevicePerCPU() {
    for cpuCount in [1, 4, 16] {
        let dsdt = buildDSDT(ACPIPlatform(cpuCount: cpuCount))
        let names = parseDevices(dsdt, in: scopeBody(of: dsdt)).map(\.name)
        let cpus = (0..<cpuCount).map { String(format: "C%03X", $0) }
        #expect(names == cpus + ["COM0", "PCI0", "RES0"])
        #expect(readDWord(dsdt, at: 4) == UInt32(dsdt.count))
    }
}

@Test func cpuDevicesDeclareHIDAndUID() {
    let dsdt = buildDSDT(testPlatform)
    for index in 0..<testPlatform.cpuCount {
        let body = deviceBody(String(format: "C%03X", index), in: dsdt)
        let values = nameValues(dsdt, in: body)

        let hid = values["_HID"]!
        #expect(dsdt[hid] == 0x0D)
        #expect(String(bytes: dsdt[(hid + 1)..<(hid + 9)], encoding: .ascii) == "ACPI0007")
        #expect(dsdt[hid + 9] == 0x00)

        let uid = values["_UID"]!
        let expected = AML.integer(UInt64(index))
        #expect(Array(dsdt[uid..<(uid + expected.count)]) == expected)
    }
}

@Test func uartDeviceResources() {
    let dsdt = buildDSDT(testPlatform)
    let values = nameValues(dsdt, in: deviceBody("COM0", in: dsdt))

    let hid = values["_HID"]!
    #expect(String(bytes: dsdt[(hid + 1)..<(hid + 9)], encoding: .ascii) == "ARMH0011")
    #expect(dsdt[values["_UID"]!] == 0x00) // Zero

    let crs = values["_CRS"]!
    let expected = AML.resourceTemplate([
        AML.memory32Fixed(base: 0x0900_0000, length: 0x1000),
        AML.interrupt(33)
    ])
    #expect(Array(dsdt[crs..<(crs + expected.count)]) == expected)
}

@Test func pciRootIdentifiers() {
    let dsdt = buildDSDT(testPlatform)
    let values = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))

    let hid = values["_HID"]!
    #expect(Array(dsdt[hid..<(hid + 5)]) == AML.eisaID("PNP0A08"))
    let cid = values["_CID"]!
    #expect(Array(dsdt[cid..<(cid + 5)]) == AML.eisaID("PNP0A03"))

    for name in ["_SEG", "_BBN", "_UID"] {
        #expect(dsdt[values[name]!] == 0x00) // Zero
    }
    #expect(dsdt[values["_CCA"]!] == 0x01) // One: DMA is coherent (HVF guest RAM is cacheable)
}

@Test func pciRootCBACarriesECAMBaseAsQWord() {
    let dsdt = buildDSDT(testPlatform)
    let offset = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))["_CBA"]!
    #expect(Array(dsdt[offset..<(offset + 9)]) == [0x0E, 0x00, 0x00, 0x00, 0x3F, 0, 0, 0, 0])
    #expect(readQWord(dsdt, at: offset + 1) == testPlatform.ecamBase)
}

@Test func pciRootCRSDescribesBusRangeAndMMIO() {
    for platform in [testPlatform, ACPIPlatform(cpuCount: 1, busCount: 256)] {
        let dsdt = buildDSDT(platform)
        let offset = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))["_CRS"]!
        #expect(dsdt[offset] == 0x11) // Buffer
        let (value, size) = readPackageLength(dsdt, at: offset + 1)
        let payloadStart = offset + 1 + size
        let payloadEnd = offset + 1 + value

        let descriptors = AML.wordBusNumber(min: 0, max: UInt16(platform.busCount - 1))
            + AML.dWordMemory(min: platform.mmio32Base,
                              max: platform.mmio32Base + platform.mmio32Size - 1)
            + [0x79, 0x00]
        // Skip the BufferSize data object.
        #expect(Array(dsdt[payloadStart..<(payloadStart + dataObjectLength(dsdt, at: payloadStart))])
                    == AML.integer(UInt64(descriptors.count)))
        let bodyStart = payloadStart + dataObjectLength(dsdt, at: payloadStart)
        #expect(Array(dsdt[bodyStart..<payloadEnd]) == descriptors)
    }
}

@Test func pciRootPRTTableOrderAndEncoding() {
    let dsdt = buildDSDT(testPlatform)
    let offset = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))["_PRT"]!
    #expect(dsdt[offset] == 0x12) // Package
    let (value, size) = readPackageLength(dsdt, at: offset + 1)
    var position = offset + 1 + size
    #expect(Int(dsdt[position]) == 128) // NumElements
    position += 1
    let end = offset + 1 + value

    var index = 0
    while position < end {
        let slot = index / 4
        let pin = index % 4
        let (entryValue, entrySize) = readPackageLength(dsdt, at: position + 1)
        let entryEnd = position + 1 + entryValue
        var cursor = position + 1 + entrySize

        #expect(dsdt[cursor] == 0x04) // four elements
        cursor += 1
        #expect(dsdt[cursor] == 0x0C) // address must be a DWord
        #expect(readDWord(dsdt, at: cursor + 1) == UInt32(slot << 16 | 0xFFFF))
        cursor += 5
        // The pin uses the narrowest integer form: Zero, One, then a byte.
        let pinObject = Array(dsdt[cursor..<(cursor + dataObjectLength(dsdt, at: cursor))])
        #expect(pinObject == AML.integer(UInt64(pin)))
        cursor += dataObjectLength(dsdt, at: cursor)
        #expect(dsdt[cursor] == 0x00) // Zero source
        cursor += 1
        #expect(dsdt[cursor] == 0x0C) // GSI must be a DWord
        #expect(readDWord(dsdt, at: cursor + 1)
                == testPlatform.intxINTIDBase + UInt32((slot + pin) % 4))
        cursor += 5
        #expect(cursor == entryEnd)

        position = entryEnd
        index += 1
    }
    #expect(index == 128)
}

@Test func pciRootPRTFirstAndLastEntries() {
    let dsdt = buildDSDT(testPlatform)
    let offset = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))["_PRT"]!
    let (_, size) = readPackageLength(dsdt, at: offset + 1)
    let start = offset + 1 + size + 1 // skip NumElements

    let (firstLength, _) = readPackageLength(dsdt, at: start + 1)
    #expect(Array(dsdt[start..<(start + 1 + firstLength)])
            == [0x12, 0x0E, 0x04,
                0x0C, 0xFF, 0xFF, 0x00, 0x00,
                0x00,
                0x00,
                0x0C, 0x23, 0x00, 0x00, 0x00])

    // Walk to the last entry.
    var position = start
    for _ in 0..<127 {
        position += 1 + readPackageLength(dsdt, at: position + 1).value
    }
    let (lastLength, _) = readPackageLength(dsdt, at: position + 1)
    #expect(Array(dsdt[position..<(position + 1 + lastLength)])
            == [0x12, 0x0F, 0x04,
                0x0C, 0xFF, 0xFF, 0x1F, 0x00,
                0x0A, 0x03,
                0x00,
                0x0C, 0x25, 0x00, 0x00, 0x00])
}

@Test func reservedDeviceCoversECAM() {
    let dsdt = buildDSDT(testPlatform)
    let values = nameValues(dsdt, in: deviceBody("RES0", in: dsdt))

    let hid = values["_HID"]!
    #expect(Array(dsdt[hid..<(hid + 5)]) == AML.eisaID("PNP0C02"))
    #expect(dsdt[values["_UID"]!] == 0x00)

    let crs = values["_CRS"]!
    let ecamSize = UInt64(testPlatform.busCount) * 0x0010_0000
    let expected = AML.resourceTemplate([
        AML.memory32Fixed(base: testPlatform.ecamBase, length: ecamSize)
    ])
    #expect(Array(dsdt[crs..<(crs + expected.count)]) == expected)
}

@Test func platformValuesAreCarriedThrough() {
    let platform = ACPIPlatform(cpuCount: 1, uartBase: 0x0A00_0000, uartINTID: 40,
                                ecamBase: 0x5000_0000, busCount: 8,
                                mmio32Base: 0x2000_0000, mmio32Size: 0x1000_0000,
                                intxINTIDBase: 60)
    let dsdt = buildDSDT(platform)

    let uart = nameValues(dsdt, in: deviceBody("COM0", in: dsdt))["_CRS"]!
    let uartExpected = AML.resourceTemplate([
        AML.memory32Fixed(base: 0x0A00_0000, length: 0x1000),
        AML.interrupt(40)
    ])
    #expect(Array(dsdt[uart..<(uart + uartExpected.count)]) == uartExpected)

    let cba = nameValues(dsdt, in: deviceBody("PCI0", in: dsdt))["_CBA"]!
    #expect(readQWord(dsdt, at: cba + 1) == 0x5000_0000)

    let res = nameValues(dsdt, in: deviceBody("RES0", in: dsdt))["_CRS"]!
    let resExpected = AML.resourceTemplate([
        AML.memory32Fixed(base: 0x5000_0000, length: 8 * 0x0010_0000)
    ])
    #expect(Array(dsdt[res..<(res + resExpected.count)]) == resExpected)
}
