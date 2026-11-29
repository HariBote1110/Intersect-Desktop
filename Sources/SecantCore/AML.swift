import Foundation

/// A minimal AML (ACPI Machine Language) encoder, sufficient for the DSDT that
/// this VMM hands to the firmware. The rules are those of ACPI 6.5 §20.
///
/// Only `buildDSDT` is public; the encoder itself stays internal.
enum AML {
    // MARK: - Package length

    /// Encodes a PkgLength that covers `bodyLength` bytes of payload plus the
    /// PkgLength encoding itself, and returns the PkgLength bytes.
    ///
    /// The size of the encoding depends on the total it encodes, so the number
    /// of continuation bytes is chosen first and the total is then checked
    /// against that choice.
    static func packageLength(bodyLength: Int) -> [UInt8] {
        precondition(bodyLength >= 0, "a package body cannot have negative length")

        var extraBytes = 0
        while true {
            let total = bodyLength + 1 + extraBytes
            if extraBytes == 0 {
                if total <= 0x3F { return [UInt8(total)] }
            } else {
                let limit = 1 << (4 + 8 * extraBytes)
                if total < limit {
                    var encoded = [UInt8(extraBytes << 6 | (total & 0x0F))]
                    var remaining = total >> 4
                    for _ in 0..<extraBytes {
                        encoded.append(UInt8(remaining & 0xFF))
                        remaining >>= 8
                    }
                    return encoded
                }
            }
            extraBytes += 1
            precondition(extraBytes <= 3, "package length does not fit in four bytes")
        }
    }

    // MARK: - Integers

    /// Encodes an integer with the narrowest form that holds the value.
    static func integer(_ value: UInt64) -> [UInt8] {
        switch value {
        case 0:
            return [0x00]                                   // ZeroOp
        case 1:
            return [0x01]                                   // OneOp
        case ...0xFF:
            return [0x0A, UInt8(value)]                     // BytePrefix
        case ...0xFFFF:
            return [0x0B, UInt8(value & 0xFF), UInt8(value >> 8)]
        case ...0xFFFF_FFFF:
            return [0x0C] + littleEndian(value, width: 4)   // DWordPrefix
        default:
            return [0x0E] + littleEndian(value, width: 8)   // QWordPrefix
        }
    }

    /// Encodes a DWord regardless of the magnitude of the value.
    static func dword(_ value: UInt32) -> [UInt8] {
        [0x0C] + littleEndian(UInt64(value), width: 4)
    }

    /// Encodes a QWord regardless of the magnitude of the value.
    static func qword(_ value: UInt64) -> [UInt8] {
        [0x0E] + littleEndian(value, width: 8)
    }

    private static func littleEndian(_ value: UInt64, width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // MARK: - Names and strings

    /// Encodes a NameSeg, padding a short name with underscores.
    static func nameSeg(_ name: String) -> [UInt8] {
        var bytes = Array(name.utf8.prefix(4))
        while bytes.count < 4 { bytes.append(0x5F) }        // '_'
        return bytes
    }

    /// Encodes a NameString. A leading backslash becomes the root prefix.
    static func nameString(_ name: String) -> [UInt8] {
        if name.hasPrefix("\\") {
            return [0x5C] + nameSeg(String(name.dropFirst()))
        }
        return nameSeg(name)
    }

    /// Encodes a string object.
    static func string(_ value: String) -> [UInt8] {
        [0x0D] + Array(value.utf8) + [0x00]
    }

    /// Encodes the EISAID form of a PNP identifier, always as a DWord.
    ///
    /// The identifier is three letters and four hexadecimal digits. The
    /// compressed form is a 16 bit vendor word followed by the 16 bit product
    /// number, both written most significant byte first, so PNP0A08 becomes
    /// the bytes 41 D0 0A 08.
    static func eisaID(_ identifier: String) -> [UInt8] {
        let scalars = Array(identifier.utf8)
        precondition(scalars.count == 7, "an EISA identifier is seven characters")

        func letter(_ index: Int) -> UInt16 {
            UInt16(scalars[index] - 0x40) & 0x1F
        }
        let vendor = letter(0) << 10 | letter(1) << 5 | letter(2)
        let product = UInt16(String(decoding: scalars[3...], as: UTF8.self), radix: 16) ?? 0

        return [0x0C,
                UInt8(truncatingIfNeeded: vendor >> 8), UInt8(truncatingIfNeeded: vendor),
                UInt8(truncatingIfNeeded: product >> 8), UInt8(truncatingIfNeeded: product)]
    }

    // MARK: - Composite objects

    /// Encodes a Buffer whose contents are the given bytes.
    static func buffer(_ contents: [UInt8]) -> [UInt8] {
        let body = integer(UInt64(contents.count)) + contents
        return [0x11] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes a Package whose elements are already-encoded data objects.
    static func packageObject(_ elements: [[UInt8]]) -> [UInt8] {
        let body = [UInt8(elements.count)] + elements.flatMap { $0 }
        return [0x12] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes a Scope over the given NameString.
    static func scope(_ name: String, _ terms: [[UInt8]]) -> [UInt8] {
        let body = nameString(name) + terms.flatMap { $0 }
        return [0x10] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes a Device named by a NameSeg.
    static func device(_ name: String, _ terms: [[UInt8]]) -> [UInt8] {
        let body = nameSeg(name) + terms.flatMap { $0 }
        return [0x5B, 0x82] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes `Name(name, data)`.
    static func name(_ name: String, _ data: [UInt8]) -> [UInt8] {
        [0x08] + nameSeg(name) + data
    }

    /// Encodes `Method(name, argumentCount, serialized, SyncLevel 0) { body }`.
    ///
    /// ACPI 6.5 §20.2.5.2: MethodOp, PkgLength, NameString, MethodFlags, then
    /// the term list. MethodFlags bits 0-2 hold the argument count, bit 3 marks
    /// the method serialised and bits 4-6 the SyncLevel (zero).
    static func method(_ name: String, argumentCount: UInt8, serialized: Bool = false,
                       _ body: [UInt8]) -> [UInt8] {
        precondition(argumentCount <= 7, "a method takes at most seven arguments")
        let flags = argumentCount | (serialized ? 0x08 : 0x00)
        let payload = nameSeg(name) + [flags] + body
        return [0x14] + packageLength(bodyLength: payload.count) + payload
    }

    // MARK: - Operation regions, fields and control flow
    //
    // ACPI 6.5 §20.2.5.2 (regions and fields), §20.2.3 (data and control terms).

    /// Encodes `OperationRegion(name, space, offset, length)`. Offset and length
    /// are integers, encoded in their narrowest form.
    static func operationRegion(_ name: String, space: UInt8, offset: UInt64, length: UInt64) -> [UInt8] {
        [0x5B, 0x80] + nameSeg(name) + [space] + integer(offset) + integer(length)
    }

    /// AccessType of FieldFlags, bits 0-3 (ACPI 6.5, Field declaration).
    enum FieldAccess: UInt8 {
        case anyAcc = 0, byteAcc = 1, wordAcc = 2, dWordAcc = 3, qWordAcc = 4, bufferAcc = 5
    }

    /// UpdateRule of FieldFlags, bits 5-6.
    enum FieldUpdate: UInt8 {
        case preserve = 0, writeAsOnes = 1, writeAsZeros = 2
    }

    /// Packs FieldFlags: AccessType in bits 0-3, LockRule in bit 4 (1 is Lock), and
    /// UpdateRule in bits 5-6.
    static func fieldFlags(access: FieldAccess, lockRule: Bool = false,
                           update: FieldUpdate = .preserve) -> UInt8 {
        access.rawValue | (lockRule ? 0x10 : 0x00) | (update.rawValue << 5)
    }

    /// Encodes `Field(region, flags) { name, bits, ... }` with named elements only.
    /// A NamedField holds its bit count in PkgLength form, which is a single byte below 64.
    static func field(region: String, flags: UInt8, _ fields: [(name: String, bits: Int)]) -> [UInt8] {
        let elements = fields.flatMap { field -> [UInt8] in
            precondition((0...0x3F).contains(field.bits), "only short field lengths are encoded")
            return nameSeg(field.name) + [UInt8(field.bits)]
        }
        let body = nameSeg(region) + [flags] + elements
        return [0x5B, 0x81] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes Local0 to Local7.
    static func localObject(_ index: Int) -> [UInt8] {
        precondition((0...7).contains(index), "there are eight local objects")
        return [UInt8(0x60 + index)]
    }

    /// Encodes `Store(source, target)`.
    static func store(_ source: [UInt8], to target: [UInt8]) -> [UInt8] {
        [0x70] + source + target
    }

    /// Encodes `And(lhs, rhs, target)`. A NullName target (0x00) stores nothing.
    static func and(_ lhs: [UInt8], _ rhs: [UInt8], target: [UInt8]) -> [UInt8] {
        [0x7B] + lhs + rhs + target
    }

    /// Encodes `If (predicate) { terms }`. PkgLength covers the predicate and the terms.
    static func ifThen(_ predicate: [UInt8], _ terms: [[UInt8]]) -> [UInt8] {
        let body = predicate + terms.flatMap { $0 }
        return [0xA0] + packageLength(bodyLength: body.count) + body
    }

    /// Encodes `Notify(object, value)`.
    static func notify(_ object: String, _ value: UInt64) -> [UInt8] {
        [0x86] + nameString(object) + integer(value)
    }

    // MARK: - Resource descriptors
    //
    // ACPI 6.5 §6.4.3: every large resource descriptor starts with a one byte
    // tag and a two byte little endian length that counts only the bytes after
    // those three, so the fixed header is `tag, lengthLow, lengthHigh`.

    /// Wraps resource descriptors in a Buffer ending with the end tag.
    static func resourceTemplate(_ descriptors: [[UInt8]]) -> [UInt8] {
        buffer(descriptors.flatMap { $0 } + [0x79, 0x00])
    }

    /// The two length bytes of a large descriptor whose remaining body is
    /// `bodyLength` bytes long.
    private static func largeDescriptorLength(_ bodyLength: Int) -> [UInt8] {
        precondition(bodyLength >= 0 && bodyLength <= 0xFFFF,
                     "a large resource descriptor is at most 65535 bytes")
        return [UInt8(truncatingIfNeeded: bodyLength),
                UInt8(truncatingIfNeeded: bodyLength >> 8)]
    }

    /// Memory32Fixed, read/write.
    static func memory32Fixed(base: UInt64, length: UInt64) -> [UInt8] {
        let body = [0x01]                                   // information: RW
            + littleEndian(base, width: 4)
            + littleEndian(length, width: 4)
        return [0x86] + largeDescriptorLength(body.count) + body
    }

    /// Extended interrupt, consumer, active high, exclusive; level triggered unless
    /// `edge` is set.
    ///
    /// Flags byte: bit 0 ResourceConsumer (1), bit 1 Edge (1 when `edge`, else 0
    /// meaning Level), bit 2 ActiveLow (0), bit 3 Shared (0). So level is 0x01 and
    /// edge is 0x03.
    static func interrupt(_ gsi: UInt32, edge: Bool = false) -> [UInt8] {
        let flags: UInt8 = edge ? 0x03 : 0x01
        let body = [flags, 0x01]                            // flags, count
            + littleEndian(UInt64(gsi), width: 4)
        return [0x89] + largeDescriptorLength(body.count) + body
    }

    /// WordBusNumber with fixed minimum and maximum.
    static func wordBusNumber(min minimum: UInt16, max maximum: UInt16) -> [UInt8] {
        let length = maximum - minimum &+ 1
        let body = [0x02, 0x0C, 0x00]                       // bus type, general flags, type specific
            + littleEndian(0, width: 2)                     // granularity
            + littleEndian(UInt64(minimum), width: 2)
            + littleEndian(UInt64(maximum), width: 2)
            + littleEndian(0, width: 2)                     // translation
            + littleEndian(UInt64(length), width: 2)
        return [0x88] + largeDescriptorLength(body.count) + body
    }

    /// DWordMemory with fixed minimum and maximum, non-cacheable, read/write.
    static func dWordMemory(min minimum: UInt64, max maximum: UInt64) -> [UInt8] {
        let length = maximum - minimum &+ 1
        let body = [0x00, 0x0C, 0x01]                       // memory type, general flags, type specific
            + littleEndian(0, width: 4)                     // granularity
            + littleEndian(minimum, width: 4)
            + littleEndian(maximum, width: 4)
            + littleEndian(0, width: 4)                     // translation
            + littleEndian(length, width: 4)
        return [0x87] + largeDescriptorLength(body.count) + body
    }

    /// QWordMemory with fixed minimum and maximum: memory, non-cacheable and
    /// read/write, as QEMU's gpex _CRS writes the 64 bit window above 4 GiB.
    static func qWordMemory(min minimum: UInt64, max maximum: UInt64) -> [UInt8] {
        let length = maximum - minimum &+ 1
        let body = [0x00, 0x0C, 0x01]                       // memory, min/max fixed, non-cacheable RW
            + littleEndian(0, width: 8)                     // granularity
            + littleEndian(minimum, width: 8)
            + littleEndian(maximum, width: 8)
            + littleEndian(0, width: 8)                     // translation
            + littleEndian(length, width: 8)
        return [0x8A] + largeDescriptorLength(body.count) + body
    }
}

/// Builds the DSDT, header included. The checksum byte stays zero; the loader
/// fills it in.
public func buildDSDT(_ platform: ACPIPlatform) -> [UInt8] {
    var terms: [[UInt8]] = []

    for index in 0..<max(platform.cpuCount, 0) {
        terms.append(AML.device(String(format: "C%03X", index), [
            AML.name("_HID", AML.string("ACPI0007")),
            AML.name("_UID", AML.integer(UInt64(index)))
        ]))
    }

    terms.append(AML.device("COM0", [
        AML.name("_HID", AML.string("ARMH0011")),
        AML.name("_UID", [0x00]),
        AML.name("_CRS", AML.resourceTemplate([
            AML.memory32Fixed(base: platform.uartBase, length: 0x1000),
            AML.interrupt(platform.uartINTID)
        ]))
    ]))

    terms.append(AML.device("PCI0", [
        AML.name("_HID", AML.eisaID("PNP0A08")),
        AML.name("_CID", AML.eisaID("PNP0A03")),
        AML.name("_SEG", [0x00]),
        AML.name("_BBN", [0x00]),
        AML.name("_UID", [0x00]),
        // Coherent: HVF maps guest RAM as normal cacheable memory and the VMM
        // reads it on the same coherent CPUs. _CCA=0 would make Windows put
        // common buffers in uncached Device memory.
        AML.name("_CCA", [0x01]),
        AML.name("_CBA", AML.qword(platform.ecamBase)),
        AML.name("_CRS", AML.resourceTemplate([
            AML.wordBusNumber(min: 0, max: UInt16(truncatingIfNeeded: platform.busCount - 1)),
            AML.dWordMemory(min: platform.mmio32Base,
                            max: platform.mmio32Base &+ platform.mmio32Size &- 1)
        ] + (platform.mmio64Window.map { [AML.qWordMemory(min: $0.lowerBound, max: $0.upperBound - 1)] } ?? []))),
        AML.name("_PRT", AML.packageObject(interruptRoutingTable(platform))),
        // Handed to firmware on _OSC; acknowledging Arg3 verbatim accepts every
        // capability the OS asks for.
        AML.method("_OSC", argumentCount: 4, [0xA4, 0x6B])
    ]))

    let ecamLength = UInt64(truncatingIfNeeded: platform.busCount) * 0x0010_0000
    terms.append(AML.device("RES0", [
        AML.name("_HID", AML.eisaID("PNP0C02")),
        AML.name("_UID", [0x00]),
        AML.name("_CRS", AML.resourceTemplate([
            AML.memory32Fixed(base: platform.ecamBase, length: ecamLength)
        ]))
    ]))

    if let eventDevice = platform.eventDevice {
        // Generic Event Device (ACPI0013) with the power button (PNP0C0C) below it.
        // The event selector is a DWord at the device's MMIO base; a power-down
        // request sets bit 1 (value 2), which `_EVT` turns into a Notify on PWRB.
        terms.append(AML.device("GED_", [
            AML.name("_HID", AML.string("ACPI0013")),
            AML.name("_UID", AML.string("GED")),
            AML.name("_CRS", AML.resourceTemplate([
                AML.interrupt(eventDevice.interruptINTID, edge: true)
            ])),
            AML.operationRegion("GEDR", space: 0x00, offset: eventDevice.base, length: 0x1000),
            AML.field(region: "GEDR", flags: AML.fieldFlags(access: .dWordAcc),
                      [(name: "ESEL", bits: 32)]),
            AML.method("_EVT", argumentCount: 1, serialized: true,
                       AML.store(AML.nameString("ESEL"), to: AML.localObject(0))
                + AML.ifThen(AML.and(AML.localObject(0), AML.integer(2), target: [0x00]), [
                    AML.notify("PWRB", 0x80)
                ]))
        ]))
        terms.append(AML.device("PWRB", [
            AML.name("_HID", AML.eisaID("PNP0C0C")),
            AML.name("_UID", AML.integer(0))
        ]))
    }

    if let tpm = platform.tpm {
        // The CRB TPM that Windows binds to (Microsoft's MSFT0101 identifier).
        terms.append(AML.device("TPM0", [
            AML.name("_HID", AML.string("MSFT0101")),
            AML.name("_CID", AML.string("MSFT0101")),
            AML.name("_UID", AML.integer(0)),
            AML.name("_STA", AML.integer(0x0F)),
            AML.name("_CRS", AML.resourceTemplate([
                AML.memory32Fixed(base: tpm.base, length: tpm.size)
            ]))
        ]))
    }

    let body = AML.scope("\\_SB_", terms)
    let length = 36 + body.count

    var table = acpiHeader(signature: "DSDT", length: length, revision: 2)
    table += body
    return table
}

/// The 128 `_PRT` entries: slots 0-31, pins A-D, each mapped to one of four GSIs.
private func interruptRoutingTable(_ platform: ACPIPlatform) -> [[UInt8]] {
    var entries: [[UInt8]] = []
    for slot in 0..<32 {
        for pin in 0..<4 {
            let address = UInt32(slot << 16) | 0xFFFF
            let gsi = platform.intxINTIDBase &+ UInt32((slot + pin) % 4)
            entries.append(AML.packageObject([
                AML.dword(address),
                AML.integer(UInt64(pin)),
                [0x00],
                AML.dword(gsi)
            ]))
        }
    }
    return entries
}

/// The 36 byte common ACPI table header, with a zero checksum.
private func acpiHeader(signature: String, length: Int, revision: UInt8) -> [UInt8] {
    var header = AML.nameSeg(signature)
    header += (0..<4).map { UInt8(truncatingIfNeeded: UInt32(length) >> (8 * $0)) }
    header.append(revision)
    header.append(0x00)                                     // checksum, filled by the loader
    header += padded("INTRSC", width: 6)                    // OEM ID
    header += padded("INTRSCVM", width: 8)                  // OEM Table ID
    header += (0..<4).map { UInt8(truncatingIfNeeded: UInt32(1) >> (8 * $0)) }
    header += padded("INTR", width: 4)                      // Creator ID
    header += (0..<4).map { UInt8(truncatingIfNeeded: UInt32(1) >> (8 * $0)) }
    return header
}

/// Pads a fixed-width field with spaces to `width` bytes.
private func padded(_ value: String, width: Int) -> [UInt8] {
    var bytes = Array(value.utf8.prefix(width))
    while bytes.count < width { bytes.append(0x20) }
    return bytes
}
