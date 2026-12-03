import Foundation
import Testing

@testable import SecantCore

/// A PCI function with programmable identity, BARs and capabilities that
/// records the bus accesses the host bridge forwards to it.
private final class FakePCIDevice: PCIDevice, @unchecked Sendable {
    var vendorID: UInt16 = 0x1234
    var deviceID: UInt16 = 0x5678
    var revisionID: UInt8 = 0x03
    var classCode: UInt32 = 0x01_08_00
    var subsystemVendorID: UInt16 = 0x1AF4
    var subsystemID: UInt16 = 0x1100
    var interruptPin: UInt8 = 1
    var bars: [PCIBar?] = [nil, nil, nil, nil, nil, nil]
    var capabilities: [PCICapability] = []

    private let lock = NSLock()
    private var storage: [UInt8] = []
    private var reads: [(bar: Int, offset: UInt64, size: Int)] = []
    private var writes: [(bar: Int, offset: UInt64, size: Int, value: UInt64)] = []
    private var interruptHandler: ((Bool) -> Void)?

    init(barSize: Int = 0x4000) {
        storage = [UInt8](repeating: 0, count: barSize)
    }

    var barReads: [(bar: Int, offset: UInt64, size: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    var barWrites: [(bar: Int, offset: UInt64, size: Int, value: UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }

    private var decodes: [(bar: Int, address: UInt64, enabled: Bool)] = []

    var decodeReports: [(bar: Int, address: UInt64, enabled: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return decodes
    }

    func barDecodeChanged(bar: Int, address: UInt64, memoryEnabled: Bool) {
        lock.lock()
        decodes.append((bar, address, memoryEnabled))
        lock.unlock()
    }

    var hasInterruptHandler: Bool {
        lock.lock()
        defer { lock.unlock() }
        return interruptHandler != nil
    }

    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        interruptHandler = setLevel
        lock.unlock()
    }

    func assertInterrupt(_ level: Bool) {
        lock.lock()
        let handler = interruptHandler
        lock.unlock()
        handler?(level)
    }

    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        reads.append((bar, offset, size))
        var value: UInt64 = 0
        for index in 0..<size {
            let position = Int(offset) + index
            guard position < storage.count else { break }
            value |= UInt64(storage[position]) << (8 * index)
        }
        return value
    }

    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        writes.append((bar, offset, size, value))
        for index in 0..<size {
            let position = Int(offset) + index
            guard position < storage.count else { break }
            storage[position] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }
}

private final class SPIRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(spi: UInt32, level: Bool)] = []

    var recorded: [(spi: UInt32, level: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func record(_ spi: UInt32, _ level: Bool) {
        lock.lock()
        events.append((spi, level))
        lock.unlock()
    }
}

private struct Harness {
    static let ecamBase: UInt64 = 0x3F00_0000
    static let mmioWindow: Range<UInt64> = 0x1000_0000..<0x3F00_0000

    let bridge: PCIHostBridge
    let recorder: SPIRecorder

    init(
        spiForSlotPin: @escaping (Int, UInt8) -> UInt32 = Harness.swizzledSPI,
        mmioWindow64: Range<UInt64>? = nil
    ) {
        let recorder = SPIRecorder()
        self.recorder = recorder
        self.bridge = PCIHostBridge(
            ecamBase: Self.ecamBase,
            busCount: 16,
            mmioWindow: Self.mmioWindow,
            mmioWindow64: mmioWindow64,
            spiForSlotPin: spiForSlotPin,
            raiseSPI: { recorder.record($0, $1) }
        )
    }

    /// The swizzle from the V2 design: SPI 3 + ((slot + pin - 1) % 4).
    static func swizzledSPI(slot: Int, pin: UInt8) -> UInt32 {
        UInt32(3 + ((slot + Int(pin) - 1) % 4))
    }

    static func ecamAddress(
        bus: Int = 0, device: Int, function: Int = 0, register: Int
    ) -> UInt64 {
        ecamBase
            | (UInt64(bus) << 20)
            | (UInt64(device) << 15)
            | (UInt64(function) << 12)
            | UInt64(register)
    }

    func read(device: Int, function: Int = 0, register: Int, size: Int = 4) -> UInt64? {
        bridge.mmioRead(
            address: Self.ecamAddress(device: device, function: function, register: register),
            size: size
        )
    }

    /// Same as `read`, for use in bitwise expressions where an optional would
    /// not type check. Every configuration access inside the ECAM window is
    /// expected to be claimed.
    func bits(device: Int, function: Int = 0, register: Int, size: Int = 4) -> UInt64 {
        read(device: device, function: function, register: register, size: size) ?? 0
    }

    func write(
        device: Int, function: Int = 0, register: Int, size: Int = 4, value: UInt64
    ) -> Bool {
        bridge.mmioWrite(
            address: Self.ecamAddress(device: device, function: function, register: register),
            size: size,
            value: value
        )
    }
}

@Suite("PCI host bridge")
struct PCITests {
    private enum Register {
        static let vendorID: Int = 0x00
        static let command: Int = 0x04
        static let status: Int = 0x06
        static let revision: Int = 0x08
        static let headerType: Int = 0x0E
        static let bar0: Int = 0x10
        static let subsystemVendorID: Int = 0x2C
        static let capabilities: Int = 0x34
        static let interruptLine: Int = 0x3C
        static let interruptPin: Int = 0x3D
    }

    private static let memorySpaceEnable: UInt64 = 1 << 1
    private static let capabilityListBit: UInt64 = 1 << 4

    // MARK: Configuration header

    @Test("Bus 0 device 0 is the host bridge")
    func hostBridgeIdentity() {
        let harness = Harness()
        #expect(harness.read(device: 0, register: Register.vendorID) == 0x1100_1AF4)
        // Revision 0, programming interface 0, subclass 0, base class 0x06.
        #expect(harness.read(device: 0, register: 0x08, size: 4) == 0x06_00_00_00)
        #expect(harness.read(device: 0, register: Register.headerType, size: 1) == 0)
    }

    @Test("The type 0 header reports the identity of the attached function")
    func identityFields() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.vendorID = 0x1AF4
        device.deviceID = 0x1042
        device.revisionID = 0x01
        device.classCode = 0x01_08_00
        device.subsystemVendorID = 0x1AF4
        device.subsystemID = 0x0009
        device.interruptPin = 1
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: 0x00, size: 2) == 0x1AF4)
        #expect(harness.read(device: 1, register: 0x02, size: 2) == 0x1042)
        #expect(harness.read(device: 1, register: Register.vendorID) == 0x1042_1AF4)

        // Revision, programming interface, subclass and class code.
        #expect(harness.read(device: 1, register: 0x08, size: 4) == 0x01_08_00_01)
        #expect(harness.read(device: 1, register: Register.revision, size: 1) == 0x01)
        #expect(harness.read(device: 1, register: 0x09, size: 1) == 0x00)
        #expect(harness.read(device: 1, register: 0x0A, size: 1) == 0x08)
        #expect(harness.read(device: 1, register: 0x0B, size: 1) == 0x01)

        // Header type 0 with a single function.
        #expect(harness.read(device: 1, register: Register.headerType, size: 1) == 0x00)

        #expect(harness.read(device: 1, register: 0x2C, size: 2) == 0x1AF4)
        #expect(harness.read(device: 1, register: 0x2E, size: 2) == 0x0009)

        #expect(harness.read(device: 1, register: Register.interruptPin, size: 1) == 1)
    }

    @Test("The Command register keeps the Memory Space Enable bit")
    func commandRegister() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: Register.command, size: 2) == 0)

        #expect(harness.write(device: 1, register: Register.command, size: 2,
                             value: Self.memorySpaceEnable | (1 << 2)))
        #expect(harness.read(device: 1, register: Register.command, size: 2)
                == Self.memorySpaceEnable | (1 << 2))

        // A byte sized write only replaces its own half of the register.
        #expect(harness.write(device: 1, register: Register.command + 1, size: 1, value: 0x01))
        #expect(harness.read(device: 1, register: Register.command, size: 2) == 0x0106)
    }

    @Test("Status reports a capability list only when the function has capabilities")
    func statusCapabilityBit() {
        let harness = Harness()
        let plain = FakePCIDevice()
        let capable = FakePCIDevice()
        capable.capabilities = [PCICapability(id: 0x09, body: [0x01, 0x00, 0x00, 0x00])]
        harness.bridge.attach(plain, slot: 1)
        harness.bridge.attach(capable, slot: 2)

        #expect(harness.bits(device: 1, register: Register.status, size: 2)
                & Self.capabilityListBit == 0)
        #expect(harness.bits(device: 2, register: Register.status, size: 2)
                & Self.capabilityListBit != 0)
    }

    @Test("Interrupt Line keeps the value written by the guest")
    func interruptLineReadBack() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: Register.interruptLine, size: 1) == 0)
        #expect(harness.write(device: 1, register: Register.interruptLine, size: 1, value: 35))
        #expect(harness.read(device: 1, register: Register.interruptLine, size: 1) == 35)
    }

    // MARK: Absent functions

    @Test("Absent devices, functions and buses read as all ones and ignore writes")
    func absentFunctions() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        // No function in slot 2.
        #expect(harness.read(device: 2, register: 0x00, size: 2) == 0xFFFF)
        #expect(harness.read(device: 2, register: 0x00, size: 4) == 0xFFFF_FFFF)

        // Functions 1 to 7 of an attached device.
        for function in 1...7 {
            #expect(harness.read(device: 1, function: function, register: 0x00, size: 2) == 0xFFFF)
            #expect(harness.write(device: 1, function: function, register: 0x04, size: 2,
                                  value: Self.memorySpaceEnable))
        }
        #expect(harness.read(device: 1, register: 0x04, size: 2) == 0)

        // Bus 1 and above.
        let busOne = Harness.ecamAddress(bus: 1, device: 0, register: 0x00)
        #expect(harness.bridge.mmioRead(address: busOne, size: 2) == 0xFFFF)

        // Writes to the absent function did not reach the real one.
        #expect(harness.bits(device: 1, register: Register.status, size: 2)
                & Self.capabilityListBit == 0)

        // Accesses outside the ECAM window are not claimed.
        #expect(harness.bridge.mmioRead(address: Harness.ecamBase - 4, size: 4) == nil)
        #expect(!harness.bridge.mmioWrite(address: Harness.ecamBase - 4, size: 4, value: 0))
    }

    // MARK: BARs

    @Test("A BAR reports its size when written with all ones")
    func barSizeProbe() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFFFF_C000)

        // The low four bits mark a 32 bit, non-prefetchable memory BAR.
        #expect(harness.bits(device: 1, register: Register.bar0) & 0xF == 0)

        // A smaller BAR reports a correspondingly larger mask.
        let small = FakePCIDevice()
        small.bars[1] = PCIBar(size: 0x1000)
        harness.bridge.attach(small, slot: 2)
        #expect(harness.write(device: 2, register: Register.bar0 + 4, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 2, register: Register.bar0 + 4) == 0xFFFF_F000)
    }

    @Test("A prefetchable BAR sets bit 3 in its sizing readback and in its assigned address")
    func prefetchableBarSizeProbe() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x100_0000, prefetchable: true)
        harness.bridge.attach(device, slot: 1)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFF00_0008)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0x1000_0000))
        #expect(harness.read(device: 1, register: Register.bar0) == 0x1000_0008)
    }

    @Test("The function hears the BAR address and Memory Space Enable after each change, and after reset")
    func decodeReports() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0x1000_0000))
        #expect(device.decodeReports.last?.address == 0x1000_0000)
        #expect(device.decodeReports.last?.enabled == false)

        #expect(harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable))
        #expect(device.decodeReports.last?.address == 0x1000_0000)
        #expect(device.decodeReports.last?.enabled == true)

        harness.bridge.reset()
        #expect(device.decodeReports.last?.address == 0)
        #expect(device.decodeReports.last?.enabled == false)
    }

    @Test("A BAR keeps the address assigned by the guest")
    func barAssignment() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF))
        #expect(harness.write(device: 1, register: Register.bar0, value: 0x1000_0000))
        #expect(harness.read(device: 1, register: Register.bar0) == 0x1000_0000)

        // Assigning a misaligned address rounds down to the BAR size.
        #expect(harness.write(device: 1, register: Register.bar0, value: 0x1000_2400))
        #expect(harness.read(device: 1, register: Register.bar0) == 0x1000_0000)
    }

    @Test("An unimplemented BAR reads as zero and ignores writes")
    func unimplementedBAR() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        for index in 0..<6 {
            let offset = Register.bar0 + 4 * index
            #expect(harness.read(device: 1, register: offset) == 0)
            _ = harness.write(device: 1, register: offset, value: 0xFFFF_FFFF)
            #expect(harness.read(device: 1, register: offset) == 0)
        }
    }

    // MARK: BAR memory transfers

    @Test("A BAR answers memory accesses only with Memory Space Enable set")
    func barAccessRequiresEnable() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)

        // Memory space disabled: the transfer is not claimed.
        #expect(harness.bridge.mmioRead(address: 0x1000_0000, size: 4) == nil)
        #expect(!harness.bridge.mmioWrite(address: 0x1000_0000, size: 4, value: 1))
        #expect(device.barWrites.isEmpty)
        #expect(device.barReads.isEmpty)

        _ = harness.write(device: 1, register: Register.command, size: 2,
                          value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioWrite(address: 0x1000_0040, size: 4, value: 0xDEAD_BEEF))
        #expect(device.barWrites.count == 1)
        #expect(device.barWrites.first?.bar == 0)
        #expect(device.barWrites.first?.offset == 0x40)
        #expect(device.barWrites.first?.size == 4)
        #expect(device.barWrites.first?.value == 0xDEAD_BEEF)

        #expect(harness.bridge.mmioRead(address: 0x1000_0040, size: 4) == 0xDEAD_BEEF)
        #expect(device.barReads.first?.offset == 0x40)

        // Byte accesses below the transfer width are truncated.
        #expect(harness.bridge.mmioRead(address: 0x1000_0041, size: 1) == 0xBE)

        // Disabling memory space stops the decoding again.
        _ = harness.write(device: 1, register: Register.command, size: 2, value: 0)
        #expect(harness.bridge.mmioRead(address: 0x1000_0040, size: 4) == nil)
    }

    @Test("A BAR outside the MMIO window is not decoded")
    func barOutsideWindow() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x5000_0000)
        _ = harness.write(device: 1, register: Register.command, size: 2,
                          value: Self.memorySpaceEnable)

        #expect(harness.read(device: 1, register: Register.bar0) == 0x5000_0000)
        #expect(harness.bridge.mmioRead(address: 0x5000_0000, size: 4) == nil)
        #expect(!harness.bridge.mmioWrite(address: 0x5000_0000, size: 4, value: 0))
    }

    @Test("An access beyond the end of a BAR is not claimed")
    func barAccessRange() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x1000)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)
        _ = harness.write(device: 1, register: Register.command, size: 2,
                          value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioRead(address: 0x1000_0FFC, size: 4) != nil)
        #expect(harness.bridge.mmioRead(address: 0x1000_0FFE, size: 4) == nil)
        #expect(harness.bridge.mmioRead(address: 0x1000_1000, size: 4) == nil)
    }

    // MARK: Capabilities

    @Test("Capabilities start at 0x40 and form a chain of four byte entries")
    func capabilityChain() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.capabilities = [
            PCICapability(id: 0x09, body: [0x01, 0x00, 0x10, 0x00]),
            PCICapability(id: 0x05, body: [0x00, 0x20, 0x00]),
            PCICapability(id: 0x11, body: [0x08, 0x00])
        ]
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: Register.capabilities, size: 1) == 0x40)
        #expect(harness.bits(device: 1, register: Register.status, size: 2)
                & Self.capabilityListBit != 0)

        // First capability: id 0x09, next 0x48 (0x40 + two header bytes + four
        // body bytes, already a multiple of four), body intact.
        #expect(harness.read(device: 1, register: 0x40, size: 1) == 0x09)
        #expect(harness.read(device: 1, register: 0x41, size: 1) == 0x48)
        #expect(harness.read(device: 1, register: 0x42) == 0x0010_0001)

        // Second capability: id 0x05 with a three byte body, which still spans
        // two words; the fourth body byte is padding and next is 0x50.
        #expect(harness.read(device: 1, register: 0x48, size: 1) == 0x05)
        #expect(harness.read(device: 1, register: 0x49, size: 1) == 0x50)
        #expect(harness.read(device: 1, register: 0x4A, size: 2) == 0x2000)
        #expect(harness.read(device: 1, register: 0x4C, size: 1) == 0x00)
        #expect(harness.read(device: 1, register: 0x4D, size: 1) == 0x00)

        // Third capability terminates the list.
        #expect(harness.read(device: 1, register: 0x50, size: 1) == 0x11)
        #expect(harness.read(device: 1, register: 0x51, size: 1) == 0x00)
        #expect(harness.read(device: 1, register: 0x52, size: 2) == 0x0008)
    }

    @Test("A function without capabilities reports a null capability pointer")
    func noCapabilityPointer() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        #expect(harness.read(device: 1, register: Register.capabilities, size: 1) == 0)
        #expect(harness.read(device: 1, register: 0x40, size: 4) == 0)
    }

    // MARK: INTx

    @Test("The interrupt pin selects the SPI through the swizzle")
    func interruptSPIMapping() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.interruptPin = 1
        harness.bridge.attach(device, slot: 1)

        #expect(device.hasInterruptHandler)
        device.assertInterrupt(true)
        #expect(harness.recorder.recorded.map(\.spi) == [4])
        #expect(harness.recorder.recorded.map(\.level) == [true])
    }

    @Test("A function without an interrupt pin never raises an SPI")
    func noInterruptPin() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.interruptPin = 0
        harness.bridge.attach(device, slot: 1)

        device.assertInterrupt(true)
        device.assertInterrupt(false)
        #expect(harness.recorder.recorded.isEmpty)
    }

    @Test("Functions sharing an SPI assert and release the line only on the 0 to 1 edges")
    func sharedInterruptLine() {
        // Force both functions onto the same SPI, as a shared PCI interrupt wire
        // would do.
        let sharedSPI: UInt32 = 35
        let harness = Harness(spiForSlotPin: { _, _ in sharedSPI })
        let first = FakePCIDevice()
        let second = FakePCIDevice()
        first.interruptPin = 1
        second.interruptPin = 1
        harness.bridge.attach(first, slot: 1)
        harness.bridge.attach(second, slot: 2)

        first.assertInterrupt(true)
        #expect(harness.recorder.recorded.count == 1)
        #expect(harness.recorder.recorded.last?.spi == sharedSPI)
        #expect(harness.recorder.recorded.last?.level == true)

        // The second function joining the already asserted line keeps it high.
        second.assertInterrupt(true)
        #expect(harness.recorder.recorded.count == 1)

        // Releasing one of the two keeps the line asserted.
        first.assertInterrupt(false)
        #expect(harness.recorder.recorded.count == 1)

        // The last function releasing the line lowers it.
        second.assertInterrupt(false)
        #expect(harness.recorder.recorded.count == 2)
        #expect(harness.recorder.recorded.last?.level == false)

        // A repeated deassert is ignored.
        second.assertInterrupt(false)
        #expect(harness.recorder.recorded.count == 2)

        // The line can be raised again after it fell.
        first.assertInterrupt(true)
        #expect(harness.recorder.recorded.count == 3)
        #expect(harness.recorder.recorded.last?.level == true)
    }

    @Test("Distinct slots and pins map to distinct SPIs")
    func distinctInterruptSPIs() {
        let harness = Harness()
        let first = FakePCIDevice()
        let second = FakePCIDevice()
        first.interruptPin = 1
        second.interruptPin = 2
        harness.bridge.attach(first, slot: 1)
        harness.bridge.attach(second, slot: 2)

        first.assertInterrupt(true)
        second.assertInterrupt(true)
        // Slot 1 pin 1 and slot 2 pin 2 swizzle onto SPI 4 and SPI 6.
        #expect(harness.recorder.recorded.map(\.spi) == [4, 6])
        #expect(harness.recorder.recorded.map(\.level) == [true, true])
    }

    // MARK: - Warm reset (V4e)

    /// Assigns BAR 0 of slot 1 and enables memory space, leaving the slot in the
    /// state a driver would have produced.
    private func programSlotOne(_ harness: Harness) {
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)

        _ = harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)
        _ = harness.write(device: 1, register: Register.command, size: 2,
                          value: Self.memorySpaceEnable)
        _ = harness.write(device: 1, register: Register.interruptLine, size: 1, value: 35)
    }

    @Test("Reset clears the BAR address, the probe state and the Command register")
    func resetClearsBARsAndCommand() {
        let harness = Harness()
        programSlotOne(harness)
        #expect(harness.read(device: 1, register: Register.bar0) == 0x1000_0000)

        harness.bridge.reset()

        #expect(harness.read(device: 1, register: Register.bar0) == 0)
        #expect(harness.read(device: 1, register: Register.command, size: 2) == 0)
        // A BAR without an assigned address no longer decodes.
        #expect(harness.bridge.mmioRead(address: 0x1000_0040, size: 4) == nil)
    }

    @Test("Reset clears an unfinished BAR probe")
    func resetClearsBARProbe() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF)
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFFFF_C000)

        harness.bridge.reset()

        // Probing is over: the BAR reads as zero rather than reporting its mask.
        #expect(harness.read(device: 1, register: Register.bar0) == 0)
    }

    @Test("Reset clears the interrupt line register")
    func resetClearsInterruptLine() {
        let harness = Harness()
        programSlotOne(harness)
        #expect(harness.read(device: 1, register: Register.interruptLine, size: 1) == 35)

        harness.bridge.reset()

        #expect(harness.read(device: 1, register: Register.interruptLine, size: 1) == 0)
        // The interrupt pin is static configuration and stays as it was.
        #expect(harness.read(device: 1, register: Register.interruptPin, size: 1) == 1)
    }

    @Test("Reset deasserts an asserted interrupt line")
    func resetDeassertsInterrupt() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)
        device.assertInterrupt(true)
        #expect(harness.recorder.recorded.map(\.level) == [true])

        harness.bridge.reset()

        #expect(harness.recorder.recorded.map(\.level) == [true, false])
        #expect(harness.recorder.recorded.last?.spi == 4)
    }

    @Test("Reset leaves a line that was already low alone")
    func resetWithLowLineReportsNothing() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)

        harness.bridge.reset()

        #expect(harness.recorder.recorded.isEmpty)
    }

    @Test("After a reset lowered the line, a device can lower it again without a second event")
    func deassertAfterResetIsSilent() {
        let harness = Harness()
        let device = FakePCIDevice()
        harness.bridge.attach(device, slot: 1)
        device.assertInterrupt(true)
        #expect(harness.recorder.recorded.map(\.level) == [true])

        // The reset lowers the line on the device's behalf.
        harness.bridge.reset()
        #expect(harness.recorder.recorded.map(\.level) == [true, false])

        // The device still believes its line is high and lowers it again. The
        // bridge already cleared its view of the line at reset, so the release
        // must not report a second falling edge and must not corrupt the count
        // that tracks shared lines.
        device.assertInterrupt(false)
        #expect(harness.recorder.recorded.map(\.level) == [true, false])
        #expect(harness.recorder.recorded.filter { $0.level == false }.count == 1)

        // The line can be raised and lowered normally afterwards.
        device.assertInterrupt(true)
        #expect(harness.recorder.recorded.map(\.level) == [true, false, true])
        device.assertInterrupt(false)
        #expect(harness.recorder.recorded.map(\.level) == [true, false, true, false])
    }

    @Test("Reset keeps the static configuration of every function")
    func resetKeepsStaticConfiguration() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.vendorID = 0x1AF4
        device.deviceID = 0x1042
        device.bars[0] = PCIBar(size: 0x4000)
        device.capabilities = [PCICapability(id: 0x09, body: [0x01, 0x00, 0x10, 0x00])]
        harness.bridge.attach(device, slot: 1)

        harness.bridge.reset()

        #expect(harness.read(device: 0, register: Register.vendorID) == 0x1100_1AF4)
        #expect(harness.read(device: 1, register: 0x00, size: 4) == 0x1042_1AF4)
        #expect(harness.read(device: 1, register: 0x2C, size: 2) == 0x1AF4)
        #expect(harness.bits(device: 1, register: Register.status, size: 2)
                & Self.capabilityListBit != 0)
        #expect(harness.read(device: 1, register: Register.interruptPin, size: 1) == 1)
        // The BAR's size is still known, so a fresh probe reports its mask.
        _ = harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF)
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFFFF_C000)
    }

    @Test("After reset the guest can probe and assign a BAR again")
    func reprobeAfterReset() {
        let harness = Harness()
        programSlotOne(harness)
        harness.bridge.reset()

        _ = harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF)
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFFFF_C000)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)
        _ = harness.write(device: 1, register: Register.command, size: 2,
                          value: Self.memorySpaceEnable)

        #expect(harness.read(device: 1, register: Register.bar0) == 0x1000_0000)
        #expect(harness.bridge.mmioWrite(address: 0x1000_0040, size: 4, value: 0x1234))
        #expect(harness.bridge.mmioRead(address: 0x1000_0040, size: 4) == 0x1234)
    }
}

@Suite("PCI 64 bit memory BARs")
struct PCI64BitBARTests {
    private enum Register {
        static let bar0: Int = 0x10
        static let bar0High: Int = 0x14
        static let command: Int = 0x04
    }

    private static let memorySpaceEnable: UInt64 = 1 << 1
    private static let window64: Range<UInt64> = 0x8_0000_0000..<0xC_0000_0000
    private static let size8G: UInt64 = 0x2_0000_0000

    /// A 64 bit prefetchable BAR at BAR0 and BAR1, with the 64 bit window on.
    private func harnessWithBAR() -> (Harness, FakePCIDevice) {
        let harness = Harness(mmioWindow64: Self.window64)
        let device = FakePCIDevice(barSize: 0x4000)
        device.bars[0] = PCIBar(size: Self.size8G, prefetchable: true, is64Bit: true)
        harness.bridge.attach(device, slot: 1)
        return (harness, device)
    }

    @Test("A 64 bit BAR reports the type bits in the low dword and the mask in the high dword")
    func sizeProbeBothHalves() {
        let (harness, _) = harnessWithBAR()

        #expect(harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0) == 0x0000_000C)
        #expect(harness.write(device: 1, register: Register.bar0High, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0High) == 0xFFFF_FFFE)
    }

    @Test("A 64 bit BAR with a size below 4 GiB reports all ones in the high dword")
    func smallBARHighMask() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x10_0000, is64Bit: true)
        harness.bridge.attach(device, slot: 1)

        #expect(harness.write(device: 1, register: Register.bar0, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0) == 0xFFF0_0004)
        #expect(harness.write(device: 1, register: Register.bar0High, value: 0xFFFF_FFFF))
        #expect(harness.read(device: 1, register: Register.bar0High) == 0xFFFF_FFFF)
    }

    @Test("The guest assigns the two halves of a 64 bit BAR separately")
    func assignedAddressIsCombined() {
        let (harness, _) = harnessWithBAR()

        #expect(harness.write(device: 1, register: Register.bar0, value: 0x0000_0000))
        #expect(harness.write(device: 1, register: Register.bar0High, value: 0x0000_0008))
        #expect(harness.read(device: 1, register: Register.bar0) == 0x0000_000C)
        #expect(harness.read(device: 1, register: Register.bar0High) == 0x8)
    }

    @Test("A 64 bit BAR answers accesses at its combined address inside the 64 bit window")
    func decodesCombinedAddress() {
        let (harness, device) = harnessWithBAR()
        _ = harness.write(device: 1, register: Register.bar0, value: 0x0000_0000)
        _ = harness.write(device: 1, register: Register.bar0High, value: 0x8)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioWrite(address: 0x8_0000_0040, size: 4, value: 0xDEAD_BEEF))
        #expect(device.barWrites.first?.bar == 0)
        #expect(device.barWrites.first?.offset == 0x40)
        #expect(harness.bridge.mmioRead(address: 0x8_0000_0040, size: 4) == 0xDEAD_BEEF)
        // The low 4 GiB alias of the same offset is not this BAR.
        #expect(harness.bridge.mmioRead(address: 0x0000_0040, size: 4) == nil)
    }

    @Test("A 64 bit BAR outside both windows is not decoded")
    func outsideBothWindows() {
        let (harness, device) = harnessWithBAR()
        _ = harness.write(device: 1, register: Register.bar0, value: 0x0000_0000)
        _ = harness.write(device: 1, register: Register.bar0High, value: 0x20)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioRead(address: 0x20_0000_0040, size: 4) == nil)
        #expect(!harness.bridge.mmioWrite(address: 0x20_0000_0040, size: 4, value: 0))
        #expect(device.barWrites.isEmpty)
    }

    @Test("A 64 bit BAR inside the 32 bit window is decoded")
    func insideLowWindow() {
        let harness = Harness(mmioWindow64: Self.window64)
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000, is64Bit: true)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)
        _ = harness.write(device: 1, register: Register.bar0High, value: 0)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioRead(address: 0x1000_0000, size: 4) == 0)
    }

    @Test("Without a 64 bit window, a 64 bit BAR above 4 GiB is not decoded")
    func noHighWindow() {
        let harness = Harness()
        let device = FakePCIDevice()
        device.bars[0] = PCIBar(size: 0x4000, is64Bit: true)
        harness.bridge.attach(device, slot: 1)
        _ = harness.write(device: 1, register: Register.bar0, value: 0)
        _ = harness.write(device: 1, register: Register.bar0High, value: 0x8)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioRead(address: 0x8_0000_0000, size: 4) == nil)
    }

    @Test("The function hears the combined address of a 64 bit BAR")
    func decodeReportCombinesHalves() {
        let (harness, device) = harnessWithBAR()
        _ = harness.write(device: 1, register: Register.bar0, value: 0x0000_0000)
        _ = harness.write(device: 1, register: Register.bar0High, value: 0x8)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(device.decodeReports.last?.bar == 0)
        #expect(device.decodeReports.last?.address == 0x8_0000_0000)
        #expect(device.decodeReports.last?.enabled == true)
    }

    @Test("Byte writes to the high dword of a 64 bit BAR update bits 32 to 39")
    func byteWriteToHighDword() {
        let (harness, _) = harnessWithBAR()
        _ = harness.write(device: 1, register: Register.bar0, value: 0)
        _ = harness.write(device: 1, register: Register.bar0High, size: 1, value: 0x9)

        #expect(harness.read(device: 1, register: Register.bar0High) == 0x9)
    }

    @Test("Active BAR lookup stays accurate across remap, disable, reset, and concurrent MMIO")
    func activeBARCacheCoherency() {
        let harness = Harness()
        let devA = FakePCIDevice()
        devA.bars[0] = PCIBar(size: 0x4000)
        let devB = FakePCIDevice()
        devB.bars[0] = PCIBar(size: 0x4000)
        harness.bridge.attach(devA, slot: 1)
        harness.bridge.attach(devB, slot: 4)

        _ = harness.write(device: 1, register: Register.bar0, value: 0x1000_0000)
        _ = harness.write(device: 1, register: Register.command, size: 2, value: Self.memorySpaceEnable)
        _ = harness.write(device: 4, register: Register.bar0, value: 0x1001_0000)
        _ = harness.write(device: 4, register: Register.command, size: 2, value: Self.memorySpaceEnable)

        #expect(harness.bridge.mmioWrite(address: 0x1000_0010, size: 4, value: 0xAA))
        #expect(harness.bridge.mmioWrite(address: 0x1001_0020, size: 4, value: 0xBB))
        #expect(devA.barWrites.count == 1 && devA.barWrites[0].offset == 0x10)
        #expect(devB.barWrites.count == 1 && devB.barWrites[0].offset == 0x20)

        // Remapping BAR0 of slot 4 moves its MMIO window immediately.
        _ = harness.write(device: 4, register: Register.bar0, value: 0x1002_0000)
        #expect(!harness.bridge.mmioWrite(address: 0x1001_0020, size: 4, value: 0xCC))
        #expect(harness.bridge.mmioWrite(address: 0x1002_0024, size: 4, value: 0xDD))
        #expect(devB.barWrites.count == 2 && devB.barWrites[1].offset == 0x24)

        // Disabling Memory Space Enable stops decoding for that slot only.
        _ = harness.write(device: 4, register: Register.command, size: 2, value: 0)
        #expect(!harness.bridge.mmioWrite(address: 0x1002_0024, size: 4, value: 0xEE))
        #expect(harness.bridge.mmioWrite(address: 0x1000_0014, size: 4, value: 0xFF))
        #expect(devA.barWrites.count == 2)

        // Reset clears all decoded BARs.
        harness.bridge.reset()
        #expect(!harness.bridge.mmioWrite(address: 0x1000_0014, size: 4, value: 0x11))
    }
}
