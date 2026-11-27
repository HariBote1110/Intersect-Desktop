import Foundation
import Testing

@testable import SecantCore

// Byte-level expectations for the AML objects the Generic Event Device and the
// power button need (ACPI 6.5 section 20). Each literal is written out by hand from
// the encoding rule, so a wrong encoder cannot pass by agreeing with itself.

private func containsSequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    return (0...(haystack.count - needle.count)).contains { start in
        Array(haystack[start..<(start + needle.count)]) == needle
    }
}

// MARK: - Package length above 63

@Test func packageLengthUsesTwoBytesFromSixtyFour() {
    // Body 64 + 2 PkgLength bytes = 66. Two bytes: lead 0x40 | (66 & 0x0F) = 0x42, then 66 >> 4 = 4.
    #expect(AML.packageLength(bodyLength: 64) == [0x42, 0x04])
}

@Test func packageLengthUsesThreeBytesFromFourKiB() {
    // Body 4096 + 3 PkgLength bytes = 4099 would overflow two bytes; the total 4099 = 0x1003
    // splits into lead 0x80 | (0x1003 & 0x0F) = 0x83, then 0x1003 >> 4 = 0x100 -> 00 01.
    #expect(AML.packageLength(bodyLength: 4096) == [0x83, 0x00, 0x01])
}

// MARK: - OperationRegion

@Test func operationRegionOverSystemMemory() {
    let encoded = AML.operationRegion("GEDR", space: 0x00, offset: 0x0908_0000, length: 0x1000)
    #expect(encoded == [
        0x5B, 0x80,                 // ExtOpPrefix, OpRegionOp
        0x47, 0x45, 0x44, 0x52,     // NameSeg "GEDR"
        0x00,                       // RegionSpace: SystemMemory
        0x0C, 0x00, 0x00, 0x08, 0x09, // RegionOffset: DWordPrefix, 0x0908_0000 little endian
        0x0B, 0x00, 0x10            // RegionLen: WordPrefix, 0x1000 little endian
    ])
}

// MARK: - Field

@Test func fieldAccessTypesHaveTheSpecValues() {
    // ACPI 6.5 Table 20.x, FieldFlags AccessType (bits 0-3).
    #expect(AML.FieldAccess.anyAcc.rawValue == 0)
    #expect(AML.FieldAccess.byteAcc.rawValue == 1)
    #expect(AML.FieldAccess.wordAcc.rawValue == 2)
    #expect(AML.FieldAccess.dWordAcc.rawValue == 3)
    #expect(AML.FieldAccess.qWordAcc.rawValue == 4)
    #expect(AML.FieldAccess.bufferAcc.rawValue == 5)
}

@Test func fieldFlagsPackAccessLockAndUpdate() {
    // AccessType bits 0-3, LockRule bit 4, UpdateRule bits 5-6 (Preserve 0, WriteAsOnes 1, WriteAsZeros 2).
    #expect(AML.fieldFlags(access: .dWordAcc) == 0x03)
    #expect(AML.fieldFlags(access: .qWordAcc) == 0x04)
    #expect(AML.fieldFlags(access: .dWordAcc, lockRule: true) == 0x13)
    #expect(AML.fieldFlags(access: .dWordAcc, update: .writeAsOnes) == 0x23)
    #expect(AML.fieldFlags(access: .dWordAcc, update: .writeAsZeros) == 0x43)
}

@Test func dwordFieldESEL() {
    let encoded = AML.field(region: "GEDR", flags: AML.fieldFlags(access: .dWordAcc),
                            [(name: "ESEL", bits: 32)])
    #expect(encoded == [
        0x5B, 0x81,                 // ExtOpPrefix, FieldOp
        0x0B,                       // PkgLength: body 10 bytes + this byte = 11
        0x47, 0x45, 0x44, 0x52,     // RegionName "GEDR"
        0x03,                       // FieldFlags: AccessType DWordAcc (3), LockRule NoLock (0), UpdateRule Preserve (0)
        0x45, 0x53, 0x45, 0x4C,     // NamedField "ESEL"
        0x20                        // its length in bits: 32, one byte
    ])
}

// MARK: - Method flags

@Test func serialisedMethodSetsFlagBitThree() {
    // MethodFlags 0x09 = ArgCount 1 (bits 0-2) | Serialized (bit 3); SyncLevel 0.
    let encoded = AML.method("_EVT", argumentCount: 1, serialized: true, [0x00])
    #expect(encoded == [
        0x14, 0x07,                 // MethodOp, PkgLength: 6 payload bytes + 1
        0x5F, 0x45, 0x56, 0x54,     // NameSeg "_EVT"
        0x09,                       // MethodFlags
        0x00                        // body: Zero
    ])
}

// MARK: - Local objects, Store, And, If, Notify

@Test func localObjectsEncodeAsLocalOpcodes() {
    #expect(AML.localObject(0) == [0x60])      // Local0Op
    #expect(AML.localObject(1) == [0x61])      // Local1Op
}

@Test func storeNamedFieldIntoLocal0() {
    let encoded = AML.store(AML.nameString("ESEL"), to: AML.localObject(0))
    #expect(encoded == [0x70, 0x45, 0x53, 0x45, 0x4C, 0x60]) // StoreOp, "ESEL", Local0
}

@Test func andWithNullTarget() {
    // AndOp, operand Local0, operand BytePrefix 2, target NullName (no store).
    let encoded = AML.and(AML.localObject(0), AML.integer(2), target: [0x00])
    #expect(encoded == [0x7B, 0x60, 0x0A, 0x02, 0x00])
}

@Test func ifWithPredicateAndBody() {
    let predicate: [UInt8] = [0x7B, 0x60, 0x0A, 0x02, 0x00]
    let body: [UInt8] = [0x00]                  // Zero, a one byte term list
    let encoded = AML.ifThen(predicate, [body])
    // IfOp, PkgLength = predicate 5 + terms 1 + the PkgLength byte itself = 7.
    #expect(encoded == [0xA0, 0x07, 0x7B, 0x60, 0x0A, 0x02, 0x00, 0x00])
}

@Test func notifyPWRBWithValue0x80() {
    let encoded = AML.notify("PWRB", 0x80)
    #expect(encoded == [
        0x86,                       // NotifyOp
        0x50, 0x57, 0x52, 0x42,     // NameString "PWRB"
        0x0A, 0x80                  // NotifyValue: BytePrefix 0x80
    ])
}

// MARK: - Interrupt flags

@Test func levelInterruptEncodingIsUnchanged() {
    // Flags 0x01: ResourceConsumer, Level, ActiveHigh, Exclusive.
    #expect(AML.interrupt(39) == [0x89, 0x06, 0x00, 0x01, 0x01, 0x27, 0x00, 0x00, 0x00])
}

@Test func edgeInterruptEncodingSetsEdgeBit() {
    // Flags 0x03: ResourceConsumer (bit 0) and Edge (bit 1); ActiveHigh, Exclusive.
    #expect(AML.interrupt(39, edge: true) == [0x89, 0x06, 0x00, 0x03, 0x01, 0x27, 0x00, 0x00, 0x00])
}

// MARK: - The event device in the DSDT

private let eventDevicePlatform = ACPIPlatform(
    cpuCount: 2, eventDevice: ACPIEventDevice(base: 0x0908_0000, interruptINTID: 39))

private let eventDeviceMethod: [UInt8] = AML.method("_EVT", argumentCount: 1, serialized: true, [
    0x70, 0x45, 0x53, 0x45, 0x4C, 0x60,                                 // Store(ESEL, Local0)
    0xA0, 0x0D, 0x7B, 0x60, 0x0A, 0x02, 0x00,                           // If(And(Local0, 2, Null))
    0x86, 0x50, 0x57, 0x52, 0x42, 0x0A, 0x80                            //   Notify(PWRB, 0x80)
])

@Test func dsdtOmitsEventDeviceByDefault() {
    let dsdt = buildDSDT(ACPIPlatform(cpuCount: 1))
    #expect(!containsSequence(dsdt, Array("GED_".utf8)))
    #expect(!containsSequence(dsdt, Array("PWRB".utf8)))
}

@Test func dsdtDeclaresEventDeviceWithHIDAndUID() {
    let dsdt = buildDSDT(eventDevicePlatform)
    #expect(containsSequence(dsdt, Array("GED_".utf8)))
    // Name(_HID, "ACPI0013"): NameOp, NameSeg, StringPrefix, the characters, NUL.
    #expect(containsSequence(dsdt, [0x08, 0x5F, 0x48, 0x49, 0x44, 0x0D,
                                    0x41, 0x43, 0x50, 0x49, 0x30, 0x30, 0x31, 0x33, 0x00]))
    // Name(_UID, "GED").
    #expect(containsSequence(dsdt, [0x08, 0x5F, 0x55, 0x49, 0x44, 0x0D, 0x47, 0x45, 0x44, 0x00]))
}

@Test func dsdtGEDRegionFieldAndEventMethod() {
    let dsdt = buildDSDT(eventDevicePlatform)
    #expect(containsSequence(dsdt, AML.operationRegion("GEDR", space: 0x00,
                                                       offset: 0x0908_0000, length: 0x1000)))
    #expect(containsSequence(dsdt, [0x5B, 0x81, 0x0B, 0x47, 0x45, 0x44, 0x52, 0x03,
                                    0x45, 0x53, 0x45, 0x4C, 0x20]))
    #expect(containsSequence(dsdt, eventDeviceMethod))
}

@Test func dsdtGEDInterruptIsEdgeTriggered() {
    let dsdt = buildDSDT(eventDevicePlatform)
    let crs = AML.name("_CRS", AML.resourceTemplate([AML.interrupt(39, edge: true)]))
    #expect(containsSequence(dsdt, crs))
}

@Test func dsdtPowerButtonDeviceIdentifiers() {
    let dsdt = buildDSDT(eventDevicePlatform)
    // Name(_HID, EisaId("PNP0C0C")): 41 D0 0C 0C in compressed form.
    #expect(containsSequence(dsdt, [0x08, 0x5F, 0x48, 0x49, 0x44, 0x0C, 0x41, 0xD0, 0x0C, 0x0C]))
    // Name(_UID, 0).
    #expect(containsSequence(dsdt, [0x08, 0x5F, 0x55, 0x49, 0x44, 0x00]))
    #expect(containsSequence(dsdt, Array("PWRB".utf8)))
}

@Test func dsdtLevelInterruptsStayLevel() {
    let dsdt = buildDSDT(eventDevicePlatform)
    // COM0's interrupt (INTID 33) keeps the level-triggered flags.
    #expect(containsSequence(dsdt, AML.interrupt(33)))
    #expect(AML.interrupt(33) == [0x89, 0x06, 0x00, 0x01, 0x01, 0x21, 0x00, 0x00, 0x00])
}
