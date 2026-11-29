import Foundation
import Testing

@testable import SecantCore

/// A function with fixed BARs that does nothing else, for the memory claim checks.
private final class ClaimFunction: PCIDevice, @unchecked Sendable {
    let vendorID: UInt16 = 0x1234
    let deviceID: UInt16 = 0x5678
    let revisionID: UInt8 = 0x03
    let classCode: UInt32 = 0x01_08_00
    let subsystemVendorID: UInt16 = 0x1AF4
    let subsystemID: UInt16 = 0x1100
    let interruptPin: UInt8 = 0
    let bars: [PCIBar?]
    let capabilities: [PCICapability] = []

    init(bars: [PCIBar]) {
        var slots: [PCIBar?] = bars.map { $0 }
        slots.append(contentsOf: [PCIBar?](repeating: nil, count: 6 - slots.count))
        self.bars = slots
    }

    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {}
    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 { 0 }
    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {}
}

@Suite("PCI memory claims")
struct PCIMemoryClaimTests {
    private static let ecamBase: UInt64 = 0x3F00_0000
    private static let bar0Register = 0x10
    private static let commandRegister = 0x04

    private static func ecam(device: Int, register: Int) -> UInt64 {
        ecamBase | (UInt64(device) << 15) | UInt64(register)
    }

    private func makeBridge() -> PCIHostBridge {
        PCIHostBridge(
            ecamBase: Self.ecamBase,
            busCount: 16,
            mmioWindow: 0x1000_0000..<0x3F00_0000,
            spiForSlotPin: { _, _ in 0 },
            raiseSPI: { _, _ in })
    }

    @Test("A claim is an enabled memory BAR of another function that overlaps the range")
    func overlappingClaim() {
        let bridge = makeBridge()
        let owner = ClaimFunction(bars: [PCIBar(size: 0x100_0000, prefetchable: true)])
        let other = ClaimFunction(bars: [PCIBar(size: 0x1000)])
        bridge.attach(owner, slot: 4)
        bridge.attach(other, slot: 1)
        let range: Range<UInt64> = 0x1000_0000..<0x1100_0000

        _ = bridge.mmioWrite(address: Self.ecam(device: 4, register: Self.bar0Register), size: 4, value: 0x1000_0000)
        _ = bridge.mmioWrite(address: Self.ecam(device: 4, register: Self.commandRegister), size: 2, value: 0x2)
        // The owner's own BAR never counts against it.
        #expect(!bridge.claimsMemory(range, excludingDevice: ObjectIdentifier(owner)))

        // Memory decode off: the BAR claims nothing, even where it lies.
        _ = bridge.mmioWrite(address: Self.ecam(device: 1, register: Self.bar0Register), size: 4, value: 0x1080_0000)
        #expect(!bridge.claimsMemory(range, excludingDevice: ObjectIdentifier(owner)))

        // Enabled and overlapping the range: a claim.
        _ = bridge.mmioWrite(address: Self.ecam(device: 1, register: Self.commandRegister), size: 2, value: 0x2)
        #expect(bridge.claimsMemory(range, excludingDevice: ObjectIdentifier(owner)))

        // Enabled but outside the range: no claim.
        _ = bridge.mmioWrite(address: Self.ecam(device: 1, register: Self.bar0Register), size: 4, value: 0x1800_0000)
        #expect(!bridge.claimsMemory(range, excludingDevice: ObjectIdentifier(owner)))
    }

    @Test("A claim change is reported to the bridge's handler after BAR and Command writes")
    func claimChangeNotifies() {
        let bridge = makeBridge()
        let other = ClaimFunction(bars: [PCIBar(size: 0x1000)])
        bridge.attach(other, slot: 1)
        var notifications = 0
        bridge.onBARClaimsChanged = { notifications += 1 }

        _ = bridge.mmioWrite(address: Self.ecam(device: 1, register: Self.bar0Register), size: 4, value: 0x1080_0000)
        _ = bridge.mmioWrite(address: Self.ecam(device: 1, register: Self.commandRegister), size: 2, value: 0x2)

        #expect(notifications == 2)
    }
}
