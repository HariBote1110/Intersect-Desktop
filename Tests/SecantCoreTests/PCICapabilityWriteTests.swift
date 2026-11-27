import Foundation
import Testing

@testable import SecantCore

/// A function that keeps the writable state of its capability bodies itself, the
/// way the NVMe controller does for the MSI-X message control word.
private final class WritableCapabilityDevice: PCIDevice, @unchecked Sendable {
    var vendorID: UInt16 = 0x1AF4
    var deviceID: UInt16 = 0x1101
    var revisionID: UInt8 = 0
    var classCode: UInt32 = 0x01_08_02
    var subsystemVendorID: UInt16 = 0x1AF4
    var subsystemID: UInt16 = 0x1101
    var interruptPin: UInt8 = 1
    var bars: [PCIBar?] = [PCIBar(size: 0x1000), nil, nil, nil, nil, nil]

    /// Two capabilities: a small one first, so that the second one starts at a
    /// non-obvious offset, and a body whose live value the test controls.
    var capabilities: [PCICapability] {
        [
            PCICapability(id: 0x05, body: [0x00, 0x00]),
            PCICapability(id: 0x11, body: liveBody)
        ]
    }

    private let lock = NSLock()
    private var _liveBody: [UInt8] = [0x0F, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00]
    private var _writes: [(capabilityIndex: Int, offset: Int, size: Int, value: UInt32)] = []

    var liveBody: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return _liveBody
    }

    var writes: [(capabilityIndex: Int, offset: Int, size: Int, value: UInt32)] {
        lock.lock()
        defer { lock.unlock() }
        return _writes
    }

    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        _ = setLevel
    }

    func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        _writes.append((capabilityIndex, offset, size, value))
        guard capabilityIndex == 1, offset >= 0, offset + size <= _liveBody.count else { return }
        for index in 0..<size {
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
            _liveBody[offset + index] = byte
        }
    }

    func capabilityBody(capabilityIndex: Int) -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return capabilityIndex == 1 ? _liveBody : [0x00, 0x00]
    }

    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 { 0 }

    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {}
}

/// A function that only supplies static capabilities, exercising the default
/// implementations of `capabilityWrite` and `capabilityBody`.
private final class StaticCapabilityDevice: PCIDevice, @unchecked Sendable {
    var vendorID: UInt16 = 0x1234
    var deviceID: UInt16 = 0x5678
    var revisionID: UInt8 = 1
    var classCode: UInt32 = 0x01_08_00
    var subsystemVendorID: UInt16 = 0x1234
    var subsystemID: UInt16 = 0x0001
    var interruptPin: UInt8 = 1
    var bars: [PCIBar?] = [nil, nil, nil, nil, nil, nil]
    var capabilities: [PCICapability] = [
        PCICapability(id: 0x09, body: [0x01, 0x00, 0x10, 0x00])
    ]

    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        _ = setLevel
    }

    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 { 0 }

    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {}
}

private struct CapabilityHarness {
    static let ecamBase: UInt64 = 0x3F00_0000

    let bridge: PCIHostBridge

    init() {
        bridge = PCIHostBridge(
            ecamBase: Self.ecamBase,
            busCount: 16,
            mmioWindow: 0x1000_0000..<0x3F00_0000,
            spiForSlotPin: { _, _ in 35 },
            raiseSPI: { _, _ in }
        )
    }

    static func address(device: Int, register: Int) -> UInt64 {
        ecamBase | (UInt64(device) << 15) | UInt64(register)
    }

    func read(device: Int, register: Int, size: Int = 4) -> UInt64 {
        bridge.mmioRead(address: Self.address(device: device, register: register), size: size) ?? 0
    }

    func write(device: Int, register: Int, size: Int = 4, value: UInt64) {
        _ = bridge.mmioWrite(
            address: Self.address(device: device, register: register),
            size: size,
            value: value
        )
    }
}

@Suite("PCI capability access")
struct PCICapabilityWriteTests {
    /// `capabilities` occupies 0x40..0x44 (id 0x05, two body bytes) and the
    /// MSI-X-like capability starts at 0x44; its body begins at 0x46.
    private let firstBody = 0x42
    private let secondCapability = 0x44
    private let secondBody = 0x46

    @Test("A configuration write inside a capability body reaches the function")
    func bodyWriteIsForwarded() {
        let harness = CapabilityHarness()
        let device = WritableCapabilityDevice()
        harness.bridge.attach(device, slot: 1)

        // The message control word sits at the start of the body.
        harness.write(device: 1, register: secondBody, size: 2, value: 0x800F)
        #expect(device.writes.count == 1)
        #expect(device.writes.first?.capabilityIndex == 1)
        #expect(device.writes.first?.offset == 0)
        #expect(device.writes.first?.size == 2)
        #expect(device.writes.first?.value == 0x800F)

        // A read reports the value the function now holds.
        #expect(harness.read(device: 1, register: secondBody, size: 2) == 0x800F)
        #expect(device.liveBody[0] == 0x0F)
        #expect(device.liveBody[1] == 0x80)
    }

    @Test("Reads return the live body of the function, not the static copy")
    func readsUseLiveBody() {
        let harness = CapabilityHarness()
        let device = WritableCapabilityDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: secondBody, size: 2) == 0x000F)

        harness.write(device: 1, register: secondBody + 2, size: 4, value: 0x0000_3000)
        #expect(device.liveBody[2] == 0x00)
        #expect(device.liveBody[3] == 0x30)
        #expect(harness.read(device: 1, register: secondBody + 2, size: 4) == 0x0000_3000)

        // The whole body is visible through one word spanning its first bytes.
        #expect(harness.read(device: 1, register: secondBody, size: 4) == 0x3000_000F)
    }

    @Test("The id and next bytes stay with the host bridge")
    func headerBytesAreNotForwarded() {
        let harness = CapabilityHarness()
        let device = WritableCapabilityDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: secondCapability, size: 1) == 0x11)
        #expect(harness.read(device: 1, register: secondCapability + 1, size: 1) == 0x00)

        harness.write(device: 1, register: secondCapability, size: 1, value: 0xFF)
        harness.write(device: 1, register: secondCapability + 1, size: 1, value: 0xFF)
        #expect(device.writes.isEmpty)

        // Neither byte changed.
        #expect(harness.read(device: 1, register: secondCapability, size: 1) == 0x11)
        #expect(harness.read(device: 1, register: secondCapability + 1, size: 1) == 0x00)
    }

    @Test("A write that crosses a body boundary falls back to byte accesses")
    func crossingWriteStaysByteWise() {
        let harness = CapabilityHarness()
        let device = WritableCapabilityDevice()
        harness.bridge.attach(device, slot: 1)

        // The two byte body of the first capability at 0x42 is followed by the
        // padding byte at 0x44... but 0x44 opens the next capability, so a word
        // at 0x42 crosses from body into header. Only the body bytes reach the
        // function, one byte at a time.
        harness.write(device: 1, register: firstBody, size: 4, value: 0x1122_3344)
        #expect(device.writes.count == 2)
        #expect(device.writes.allSatisfy { $0.capabilityIndex == 0 && $0.size == 1 })
        #expect(device.writes.map { $0.offset } == [0, 1])
        #expect(device.writes.map { $0.value } == [0x44, 0x33])

        // The header bytes of the second capability absorbed the upper half.
        #expect(harness.read(device: 1, register: secondCapability, size: 1) == 0x11)
    }

    @Test("The default capabilityWrite leaves the read-only body untouched")
    func defaultImplementationIgnoresWrites() {
        let harness = CapabilityHarness()
        let device = StaticCapabilityDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: 0x42, size: 2) == 0x0001)
        harness.write(device: 1, register: 0x42, size: 2, value: 0xFFFF)
        #expect(harness.read(device: 1, register: 0x42, size: 2) == 0x0001)
        #expect(harness.read(device: 1, register: 0x44, size: 2) == 0x0010)
        #expect(harness.read(device: 1, register: 0x40, size: 1) == 0x09)
        #expect(harness.read(device: 1, register: 0x41, size: 1) == 0x00)
    }

    @Test("virtio-pci still reports its static vendor capabilities")
    func virtioCapabilitiesUnchanged() throws {
        let harness = CapabilityHarness()
        let owner = UnsafeMutableRawPointer.allocate(byteCount: 0x1000, alignment: 4096)
        owner.initializeMemory(as: UInt8.self, repeating: 0, count: 0x1000)
        defer { owner.deallocate() }
        let backend = ReadOnlyBackend()
        let device = VirtioPCIDevice(
            backend: backend,
            memory: GuestMemory(base: 0x4000_0000, pointer: owner, size: 0x1000)
        )
        harness.bridge.attach(device, slot: 1)

        // cap_len, cfg_type = common, bar 0 of a 16 byte body.
        #expect(harness.read(device: 1, register: 0x42, size: 1) == 16)
        #expect(harness.read(device: 1, register: 0x43, size: 1) == 1)
        harness.write(device: 1, register: 0x42, size: 1, value: 0xFF)
        #expect(harness.read(device: 1, register: 0x42, size: 1) == 16)
    }
}

/// The smallest virtio backend that can be attached to a transport.
private final class ReadOnlyBackend: VirtioDeviceBackend, @unchecked Sendable {
    let deviceType: UInt16 = 2
    let deviceFeatures: UInt64 = 0
    let queueCount = 1
    let maxQueueSize: UInt16 = 8

    func readConfig(offset: Int, size: Int) -> UInt64 { 0 }

    func writeConfig(offset: Int, size: Int, value: UInt64) {}

    func processQueue(index: Int, queue: VirtQueue) -> Bool { false }

    func reset() {}
}
