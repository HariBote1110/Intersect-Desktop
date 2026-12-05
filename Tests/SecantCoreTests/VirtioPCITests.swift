import Foundation
import Testing

@testable import SecantCore

/// A backend that records the transport calls and can be told what to report.
private final class FakeBackend: VirtioDeviceBackend, @unchecked Sendable {
    let deviceType: UInt16 = 2                                  // block
    var deviceFeatures: UInt64 = 1 << 9                          // VIRTIO_BLK_F_FLUSH
    let queueCount = 1
    let maxQueueSize: UInt16 = 256

    /// Shared memory regions the backend declares; empty for a plain device.
    var sharedMemoryRegions: [VirtioSharedMemoryRegion] = []

    private let lock = NSLock()
    private var _baseChanges: [(id: UInt8, base: UInt64?)] = []
    private var _acceptedFeatures: [UInt64] = []
    private var _processedQueues: [Int] = []
    private var _resetCount = 0
    private var _configWrites: [(offset: Int, size: Int, value: UInt64)] = []
    private var _reportUsed = true

    /// When false the backend pretends it had nothing to do, so the transport
    /// must not raise an interrupt.
    var reportUsed: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _reportUsed
        }
        set {
            lock.lock()
            _reportUsed = newValue
            lock.unlock()
        }
    }

    var processedQueues: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return _processedQueues
    }

    var resetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _resetCount
    }

    var configWrites: [(offset: Int, size: Int, value: UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return _configWrites
    }

    func readConfig(offset: Int, size: Int) -> UInt64 {
        // A single byte of device configuration, used to check the routing.
        offset == 0 ? 0x5A : 0
    }

    func writeConfig(offset: Int, size: Int, value: UInt64) {
        lock.lock()
        _configWrites.append((offset: offset, size: size, value: value))
        lock.unlock()
    }

    func processQueue(index: Int, queue: VirtQueue) -> Bool {
        lock.lock()
        _processedQueues.append(index)
        let report = _reportUsed
        lock.unlock()
        guard report else { return false }

        do {
            var pushed = false
            while let chain = try queue.popAvailable() {
                try queue.pushUsed(head: chain.head, writtenLength: 0)
                pushed = true
            }
            return pushed
        } catch {
            return false
        }
    }

    func reset() {
        lock.lock()
        _resetCount += 1
        lock.unlock()
    }

    var baseChanges: [(id: UInt8, base: UInt64?)] {
        lock.lock()
        defer { lock.unlock() }
        return _baseChanges
    }

    var acceptedFeatures: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return _acceptedFeatures
    }

    /// The configuration-change signal the transport connected, if any.
    var configurationSignal: (() -> Void)?

    func connectConfigurationSignal(_ signal: @escaping () -> Void) {
        lock.lock()
        configurationSignal = signal
        lock.unlock()
    }

    func sharedMemoryBaseChanged(id: UInt8, base: UInt64?) {
        lock.lock()
        _baseChanges.append((id: id, base: base))
        lock.unlock()
    }

    func driverFeaturesAccepted(_ features: UInt64) {
        lock.lock()
        _acceptedFeatures.append(features)
        lock.unlock()
    }
}

/// Records the interrupt line transitions reported by the transport.
private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [Bool] = []

    var states: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _states
    }

    func record(_ state: Bool) {
        lock.lock()
        _states.append(state)
        lock.unlock()
    }
}

/// One MSI-X message as the transport hands it to the host.
private struct MSIMessage: Equatable {
    let address: UInt64
    let data: UInt32
}

/// Records the MSI-X messages the transport sends.
private final class MessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [MSIMessage] = []

    var messages: [MSIMessage] {
        lock.lock()
        defer { lock.unlock() }
        return _messages
    }

    func record(address: UInt64, data: UInt32) {
        lock.lock()
        _messages.append(MSIMessage(address: address, data: data))
        lock.unlock()
    }
}

/// Owns the host allocation backing `GuestMemory`.
private final class MemoryOwner {
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(base: UInt64, size: Int) {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        self.pointer = pointer
        self.memory = GuestMemory(base: base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

private struct Harness {
    static let ramBase: UInt64 = 0x4000_0000

    let backend: FakeBackend
    let recorder: LineRecorder
    let messages: MessageRecorder
    let owner: MemoryOwner
    let device: VirtioPCIDevice

    init() {
        let backend = FakeBackend()
        let recorder = LineRecorder()
        let messages = MessageRecorder()
        let owner = MemoryOwner(base: Self.ramBase, size: 0x1_0000)
        let device = VirtioPCIDevice(backend: backend, memory: owner.memory)
        device.connectInterrupt { recorder.record($0) }
        device.connectMSI { address, data in messages.record(address: address, data: data) }

        self.backend = backend
        self.recorder = recorder
        self.messages = messages
        self.owner = owner
        self.device = device
    }

    /// Guest physical base address of the queue rings inside guest RAM.
    static let descriptorTable = ramBase
    static let availableRing = ramBase + 0x1000
    static let usedRing = ramBase + 0x2000
    static let buffer = ramBase + 0x3000

    /// Prepares available descriptors so that a notification has work to do.
    /// - Parameters:
    ///   - suppressInterrupt: sets `VIRTQ_AVAIL_F_NO_INTERRUPT`.
    ///   - availableIndex: number of chains published to the available ring.
    func prepareAvailableDescriptor(suppressInterrupt: Bool, availableIndex: UInt16 = 1) {
        let memory = owner.memory

        // Descriptor 0: a four byte read-only buffer inside guest RAM.
        let address = Self.buffer
        memory.write32(Self.descriptorTable + 0, UInt32(truncatingIfNeeded: address))
        memory.write32(Self.descriptorTable + 4, UInt32(truncatingIfNeeded: address >> 32))
        memory.write32(Self.descriptorTable + 8, 4)                    // len
        memory.write16(Self.descriptorTable + 12, 0)                   // flags
        memory.write16(Self.descriptorTable + 14, 0)                   // next

        // Available ring: flags, idx, then one head index per published chain.
        memory.write16(Self.availableRing + 0, suppressInterrupt ? 1 : 0)
        memory.write16(Self.availableRing + 2, availableIndex)
        for slot in 0..<Int(availableIndex) {
            memory.write16(Self.availableRing + 4 + UInt64(slot * 2), 0)
        }

        // Used ring: empty.
        memory.write16(Self.usedRing + 0, 0)
        memory.write16(Self.usedRing + 2, 0)
    }

    func configureQueue(index: UInt16 = 0) {
        device.barWrite(bar: 0, offset: Common.queueSelect, size: 2, value: UInt64(index))
        device.barWrite(bar: 0, offset: Common.queueSize, size: 2, value: 16)
        device.barWrite(bar: 0, offset: Common.queueDescriptor, size: 8, value: Self.descriptorTable)
        device.barWrite(bar: 0, offset: Common.queueDriver, size: 8, value: Self.availableRing)
        device.barWrite(bar: 0, offset: Common.queueDevice, size: 8, value: Self.usedRing)
        device.barWrite(bar: 0, offset: Common.queueEnable, size: 2, value: 1)
    }

    func writeStatus(_ status: UInt64) {
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: status)
    }

    /// Driver side feature negotiation: offer the words the device advertises.
    func acceptFeatures() {
        for select in UInt64(0)...1 {
            device.barWrite(bar: 0, offset: Common.deviceFeatureSelect, size: 4, value: select)
            let offered = device.barRead(bar: 0, offset: Common.deviceFeature, size: 4)
            device.barWrite(bar: 0, offset: Common.driverFeatureSelect, size: 4, value: select)
            device.barWrite(bar: 0, offset: Common.driverFeature, size: 4, value: offered)
        }
    }

    /// Sets MSI-X Enable through the capability, as the guest does.
    func enableMSIX(functionMask: Bool = false) {
        device.capabilityWrite(
            capabilityIndex: 4, offset: 0, size: 2,
            value: functionMask ? 0xC000 : 0x8000
        )
    }

    /// Writes one 16 byte MSI-X table entry.
    func setMSIXEntry(vector: Int, address: UInt64, data: UInt32, masked: Bool) {
        let base = Register.msixTable + UInt64(vector * 16)
        device.barWrite(bar: 0, offset: base, size: 8, value: address)
        device.barWrite(bar: 0, offset: base + 8, size: 4, value: UInt64(data))
        device.barWrite(bar: 0, offset: base + 12, size: 4, value: masked ? 1 : 0)
    }

    /// Selects a queue and writes its `queue_msix_vector`.
    func setQueueVector(queue: UInt16, vector: UInt64) {
        device.barWrite(bar: 0, offset: Common.queueSelect, size: 2, value: UInt64(queue))
        device.barWrite(bar: 0, offset: Common.queueMSIXVector, size: 2, value: vector)
    }

    enum Common {
        static let deviceFeatureSelect: UInt64 = 0x00
        static let deviceFeature: UInt64 = 0x04
        static let driverFeatureSelect: UInt64 = 0x08
        static let driverFeature: UInt64 = 0x0C
        static let configMSIXVector: UInt64 = 0x10
        static let numQueues: UInt64 = 0x12
        static let deviceStatus: UInt64 = 0x14
        static let configGeneration: UInt64 = 0x15
        static let queueSelect: UInt64 = 0x16
        static let queueSize: UInt64 = 0x18
        static let queueMSIXVector: UInt64 = 0x1A
        static let queueEnable: UInt64 = 0x1C
        static let queueNotifyOff: UInt64 = 0x1E
        static let queueDescriptor: UInt64 = 0x20
        static let queueDriver: UInt64 = 0x28
        static let queueDevice: UInt64 = 0x30
    }

    enum Register {
        static let isr: UInt64 = 0x1000
        static let deviceConfig: UInt64 = 0x2000
        static let notify: UInt64 = 0x3000
        static let msixTable: UInt64 = 0x4000
        static let msixPBA: UInt64 = 0x5000
    }
}

@Suite("VirtioPCI")
struct VirtioPCITests {
    // MARK: PCI identity and layout

    @Test("The transport presents the modern virtio-blk PCI identity")
    func pciIdentity() {
        let harness = Harness()
        let device = harness.device

        #expect(device.vendorID == 0x1AF4)
        #expect(device.deviceID == 0x1042)
        #expect(device.revisionID == 1)
        #expect(device.classCode == 0x018000)
        #expect(device.subsystemVendorID == 0x1AF4)
        #expect(device.subsystemID == 0x1100)
        #expect(device.interruptPin == 1)
    }

    @Test("BAR 0 is the only memory BAR and covers 32 KiB")
    func barLayout() {
        let harness = Harness()
        let bars = harness.device.bars

        #expect(bars.count == 6)
        #expect(bars[0]?.size == 0x8000)
        #expect(bars[1] == nil)
        #expect(bars[5] == nil)
    }

    @Test("With a boot framebuffer, BAR 0 is the 16 MiB prefetchable framebuffer and the registers move to BAR 2")
    func bootFramebufferLayout() {
        let owner = MemoryOwner(base: Harness.ramBase, size: 0x1_0000)
        let framebuffer = BootFramebuffer(window: 0x1000_0000..<0x3F00_0000,
                                          map: { _, _, _ in 0 }, unmap: { _, _ in 0 })
        let device = VirtioPCIDevice(backend: FakeBackend(), memory: owner.memory,
                                     bootFramebuffer: framebuffer)

        let bars = device.bars
        #expect(bars.count == 6)
        #expect(bars[0] == PCIBar(size: 0x100_0000, prefetchable: true))
        #expect(bars[1] == nil)
        #expect(bars[2] == PCIBar(size: 0x8000))
        #expect(bars[3] == nil)
        #expect(bars[5] == nil)

        // Every virtio capability names BAR 2, and the MSI-X table and PBA
        // offsets carry BIR 2 in their low three bits.
        let capabilities = device.capabilities
        for capability in capabilities.prefix(4) {
            #expect(capability.body[2] == 2)
        }
        let msix = capabilities[4].body
        #expect(read32(msix, at: 2) == 0x4000 | 2)
        #expect(read32(msix, at: 6) == 0x5000 | 2)
    }

    @Test("With a boot framebuffer, the register block answers on BAR 2 and BAR 0 reads zero")
    func bootFramebufferRegisters() {
        let owner = MemoryOwner(base: Harness.ramBase, size: 0x1_0000)
        let framebuffer = BootFramebuffer(window: 0x1000_0000..<0x3F00_0000,
                                          map: { _, _, _ in 0 }, unmap: { _, _ in 0 })
        let device = VirtioPCIDevice(backend: FakeBackend(), memory: owner.memory,
                                     bootFramebuffer: framebuffer)

        #expect(device.barRead(bar: 2, offset: Harness.Common.numQueues, size: 2) == 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.numQueues, size: 2) == 0)
        device.barWrite(bar: 0, offset: Harness.Common.deviceStatus, size: 1, value: 1)
        #expect(device.barRead(bar: 2, offset: Harness.Common.deviceStatus, size: 1) == 0)
    }

    @Test("The virtio function forwards BAR 0 decoding to the boot framebuffer")
    func bootFramebufferDecodeForwarding() {
        let owner = MemoryOwner(base: Harness.ramBase, size: 0x1_0000)
        var mapped: [UInt64] = []
        var unmapped: [UInt64] = []
        let framebuffer = BootFramebuffer(
            window: 0x1000_0000..<0x3F00_0000,
            map: { base, _, _ in mapped.append(base); return 0 },
            unmap: { base, _ in unmapped.append(base); return 0 })
        let device = VirtioPCIDevice(backend: FakeBackend(), memory: owner.memory,
                                     bootFramebuffer: framebuffer)

        device.barDecodeChanged(bar: 0, address: 0x1000_0000, memoryEnabled: true)
        device.barDecodeChanged(bar: 2, address: 0x2000_0000, memoryEnabled: true)
        device.barDecodeChanged(bar: 0, address: 0x2000_0000, memoryEnabled: true)

        #expect(mapped == [0x1000_0000, 0x2000_0000])
        #expect(unmapped == [0x1000_0000])
    }

    @Test("The four vendor-specific capabilities describe the BAR regions")
    func capabilities() {
        let harness = Harness()
        let capabilities = harness.device.capabilities

        #expect(capabilities.count == 5)
        // The first four are the virtio vendor capabilities; the fifth is MSI-X.
        for capability in capabilities.prefix(4) {
            #expect(capability.id == 0x09)
        }

        // body = cap_len, cfg_type, bar, id, padding[2], offset u32, length u32
        // The notify capability appends `notify_off_multiplier`.
        #expect(capabilities[0].body[1] == 1)                      // common
        #expect(capabilities[0].body[0] == 16)
        #expect(capabilities[0].body[2] == 0)                      // BAR 0
        #expect(read32(capabilities[0].body, at: 6) == 0x0000)     // offset
        #expect(read32(capabilities[0].body, at: 10) == 0x38)      // length

        #expect(capabilities[1].body[1] == 2)                      // notify
        #expect(capabilities[1].body[0] == 20)
        #expect(read32(capabilities[1].body, at: 6) == 0x3000)
        #expect(read32(capabilities[1].body, at: 10) == 4)         // one queue
        #expect(read32(capabilities[1].body, at: 14) == 4)         // multiplier

        #expect(capabilities[2].body[1] == 3)                      // ISR
        #expect(read32(capabilities[2].body, at: 6) == 0x1000)
        #expect(read32(capabilities[2].body, at: 10) == 1)

        #expect(capabilities[3].body[1] == 4)                      // device
        #expect(read32(capabilities[3].body, at: 6) == 0x2000)
    }

    // MARK: Common configuration

    @Test("The common configuration reports the queue count and the MSI-X placeholders")
    func commonConfigIdentity() {
        let harness = Harness()
        let device = harness.device

        #expect(device.barRead(bar: 0, offset: Harness.Common.numQueues, size: 2) == 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.configGeneration, size: 1) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0xFFFF)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 0xFFFF)
    }

    @Test("Every queue field can be selected and read back")
    func queueConfigurationReadBack() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 256)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueNotifyOff, size: 2) == 0)

        // A power of two within the offered maximum is adopted.
        device.barWrite(bar: 0, offset: Harness.Common.queueSize, size: 2, value: 16)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 16)

        // A size above the maximum and a size that is not a power of two are ignored.
        device.barWrite(bar: 0, offset: Harness.Common.queueSize, size: 2, value: 300)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 16)
        device.barWrite(bar: 0, offset: Harness.Common.queueSize, size: 2, value: 3)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 16)

        device.barWrite(bar: 0, offset: Harness.Common.queueDescriptor, size: 8, value: 0x1122_3344_5566_7788)
        device.barWrite(bar: 0, offset: Harness.Common.queueDriver, size: 8, value: 0x4000_1000)
        device.barWrite(bar: 0, offset: Harness.Common.queueDevice, size: 8, value: 0x4000_2000)

        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDescriptor, size: 8)
            == 0x1122_3344_5566_7788)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDriver, size: 8) == 0x4000_1000)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDevice, size: 8) == 0x4000_2000)

        device.barWrite(bar: 0, offset: Harness.Common.queueEnable, size: 2, value: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 1)
    }

    @Test("Queue addresses written as two 32 bit halves keep the high half")
    func queueAddressWrittenInHalves() {
        // edk2 and the Windows drivers write each 64 bit queue address as two 32 bit
        // accesses. A ring above 4 GiB then needs the high half, which must not be
        // dropped: the device would otherwise walk a truncated address.
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 0)
        device.barWrite(bar: 0, offset: Harness.Common.queueDescriptor, size: 4, value: 0x3ecc_7000)
        device.barWrite(bar: 0, offset: Harness.Common.queueDescriptor + 4, size: 4, value: 0x0000_0001)
        device.barWrite(bar: 0, offset: Harness.Common.queueDriver, size: 4, value: 0x3ecc_8000)
        device.barWrite(bar: 0, offset: Harness.Common.queueDriver + 4, size: 4, value: 0x0000_0001)
        device.barWrite(bar: 0, offset: Harness.Common.queueDevice, size: 4, value: 0x3ecc_9000)
        device.barWrite(bar: 0, offset: Harness.Common.queueDevice + 4, size: 4, value: 0x0000_0001)

        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDescriptor, size: 8) == 0x1_3ecc_7000)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDriver, size: 8) == 0x1_3ecc_8000)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDevice, size: 8) == 0x1_3ecc_9000)
    }

    @Test("Unselected or out of range queue fields read as inert values")
    func queueSelectOutOfRange() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 7)
        // An out of range selection is retained verbatim rather than rounded down.
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSelect, size: 2) == 7)
        // A queue that does not exist reports a size of zero.
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 0)

        // Enabling a queue that does not exist has no effect.
        device.barWrite(bar: 0, offset: Harness.Common.queueEnable, size: 2, value: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 0)
    }

    @Test("Reads of any width are served from the common configuration")
    func mixedWidthReads() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 0)
        // A 32-bit read spanning queue_select and queue_size.
        let combined = device.barRead(bar: 0, offset: Harness.Common.queueSelect, size: 4)
        #expect(combined & 0xFFFF == 0)                            // queue_select
        #expect(combined >> 16 == 256)                             // queue_size
    }

    // MARK: Feature negotiation

    @Test("VIRTIO_F_VERSION_1 is always offered in the high word")
    func version1IsOffered() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.deviceFeatureSelect, size: 4, value: 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceFeature, size: 4) == (1 << 9) | (1 << 29))

        device.barWrite(bar: 0, offset: Harness.Common.deviceFeatureSelect, size: 4, value: 1)
        let high = device.barRead(bar: 0, offset: Harness.Common.deviceFeature, size: 4)
        #expect(high & 1 != 0)

        device.barWrite(bar: 0, offset: Harness.Common.deviceFeatureSelect, size: 4, value: 2)
        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceFeature, size: 4) == 0)
    }

    @Test("The driver features read back the selected word of the accepted set")
    func featureNegotiation() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeature, size: 4, value: 1 << 9)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 1)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeature, size: 4, value: 1)

        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.driverFeature, size: 4) == 1 << 9)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.driverFeature, size: 4) == 1)
    }

    @Test("A feature the device does not offer is not accepted")
    func unofferedFeatureIsRejected() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeature, size: 4, value: 0xFFFF_FFFF)
        let accepted = device.barRead(bar: 0, offset: Harness.Common.driverFeature, size: 4)
        #expect(accepted == (1 << 9) | (1 << 29))
    }

    @Test("FEATURES_OK is withheld when VIRTIO_F_VERSION_1 is not acknowledged")
    func featuresOKRequiresVersion1() {
        let harness = Harness()
        let device = harness.device

        // Only the low word is accepted, which omits VIRTIO_F_VERSION_1.
        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Harness.Common.driverFeature, size: 4, value: 1 << 9)
        harness.writeStatus(0x0F)                                  // includes FEATURES_OK

        let status = device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1)
        #expect(status & 0x08 == 0)
    }

    @Test("device_status reads back the written bits once VERSION_1 is acknowledged")
    func deviceStatusReadBack() {
        let harness = Harness()
        let device = harness.device

        harness.acceptFeatures()
        harness.writeStatus(0x01)                                  // ACKNOWLEDGE
        harness.writeStatus(0x03)                                  // + DRIVER
        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1) == 0x03)

        harness.writeStatus(0x0B)                                  // + FEATURES_OK
        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1) == 0x0B)
    }

    // MARK: Device specific configuration

    @Test("The device configuration area is routed to the backend")
    func deviceConfigRouting() {
        let harness = Harness()
        let device = harness.device

        #expect(device.barRead(bar: 0, offset: Harness.Register.deviceConfig, size: 1) == 0x5A)
        #expect(device.barRead(bar: 0, offset: Harness.Register.deviceConfig, size: 4) == 0x5A)

        device.barWrite(bar: 0, offset: Harness.Register.deviceConfig + 4, size: 4, value: 0xABCD)
        let writes = harness.backend.configWrites
        #expect(writes.count == 1)
        #expect(writes.first?.offset == 4)
        #expect(writes.first?.size == 4)
        #expect(writes.first?.value == 0xABCD)
    }

    // MARK: Notification, ISR and interrupt line

    @Test("A notification after queue enable processes exactly that queue")
    func notifyProcessesQueue() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues == [0])
        // The backend consumed the single available chain.
        #expect(harness.owner.memory.read16(Harness.availableRing + 2) != nil)
        #expect(harness.owner.memory.read16(Harness.usedRing + 2) == 1)
    }

    @Test("A notification on a disabled queue is ignored")
    func notifyDisabledQueue() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)

        // Rings are configured but the queue is never enabled.
        harness.device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 0)
        harness.device.barWrite(bar: 0, offset: Harness.Common.queueDescriptor, size: 8, value: Harness.descriptorTable)
        harness.device.barWrite(bar: 0, offset: Harness.Common.queueDriver, size: 8, value: Harness.availableRing)
        harness.device.barWrite(bar: 0, offset: Harness.Common.queueDevice, size: 8, value: Harness.usedRing)

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues.isEmpty)
        #expect(harness.recorder.states.isEmpty)
    }

    @Test("A processed notification sets ISR bit 0 and asserts the interrupt line")
    func notifyRaisesInterrupt() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.recorder.states == [true])
        let isr = harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1)
        #expect(isr == 1)
    }

    @Test("Reading the ISR clears it and deasserts the line")
    func isrReadClearsInterrupt() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.recorder.states == [true])

        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 1)
        #expect(harness.recorder.states == [true, false])
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
        // Nothing was pending, so the line did not change again.
        #expect(harness.recorder.states == [true, false])
    }

    @Test("VIRTQ_AVAIL_F_NO_INTERRUPT suppresses the interrupt but not the processing")
    func noInterruptFlagSuppressesLine() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: true)
        harness.configureQueue()

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues == [0])
        #expect(harness.recorder.states.isEmpty)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A backend that reports nothing to do raises no interrupt")
    func noUsedEntriesRaisesNothing() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        // Nothing is available, so the backend's drain loop pushes nothing.
        harness.owner.memory.write16(Harness.availableRing + 2, 0)
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues == [0])
        #expect(harness.recorder.states.isEmpty)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A notification while the line is already high does not report a change")
    func interruptIsLevelSensitive() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.recorder.states == [true])

        // Queue another chain without acknowledging the ISR. The backend does the
        // work, but the line is already high, so no transition is reported.
        harness.prepareAvailableDescriptor(suppressInterrupt: false, availableIndex: 2)
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues == [0, 0])
        #expect(harness.recorder.states == [true])
        // The ISR bit is still set, so the read returns one and clears once.
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 1)
        #expect(harness.recorder.states == [true, false])
    }

    @Test("Writing the ISR has no effect")
    func isrIsReadOnly() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        harness.device.barWrite(bar: 0, offset: Harness.Register.isr, size: 1, value: 0)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 1)
    }

    // MARK: Reset

    @Test("Writing device_status 0 resets the transport and the backend")
    func resetClearsState() {
        let harness = Harness()
        let device = harness.device

        harness.acceptFeatures()
        harness.writeStatus(0x0B)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 1)

        harness.writeStatus(0)

        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSelect, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 256)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueDescriptor, size: 8) == 0)
        #expect(harness.backend.resetCount == 1)

        device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.driverFeature, size: 4) == 0)
    }

    @Test("Reset restores the queue size to the maximum offered by the device")
    func resetRestoresQueueSize() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.queueSelect, size: 2, value: 0)
        device.barWrite(bar: 0, offset: Harness.Common.queueSize, size: 2, value: 16)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 16)

        harness.writeStatus(0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 256)
    }

    @Test("Reset clears the ISR and deasserts a raised interrupt line")
    func resetDeassertsInterrupt() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.recorder.states == [true])

        harness.writeStatus(0)

        #expect(harness.recorder.states == [true, false])
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A reset queue must be enabled again before it is processed")
    func resetDisablesQueue() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.writeStatus(0)

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.backend.processedQueues.isEmpty)
    }

    // MARK: Public reset (V4e)

    @Test("The public reset does what writing device_status 0 does")
    func publicResetClearsState() {
        let harness = Harness()
        let device = harness.device

        harness.acceptFeatures()
        harness.writeStatus(0x0B)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        device.reset()

        #expect(device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueEnable, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSize, size: 2) == 256)
        #expect(harness.backend.resetCount == 1)
    }

    @Test("The public reset deasserts a raised interrupt line")
    func publicResetDeassertsInterrupt() {
        let harness = Harness()
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.recorder.states == [true])

        harness.device.reset()

        #expect(harness.recorder.states == [true, false])
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("The public reset on a quiet transport reports no line change")
    func publicResetWithLowLine() {
        let harness = Harness()

        harness.device.reset()

        #expect(harness.recorder.states.isEmpty)
        #expect(harness.backend.resetCount == 1)
    }

    @Test("A driver can negotiate from scratch after the public reset")
    func negotiateAfterPublicReset() {
        let harness = Harness()
        harness.acceptFeatures()
        harness.writeStatus(0x0B)
        harness.device.reset()

        harness.acceptFeatures()
        harness.writeStatus(0x01 | 0x02 | 0x08)  // ACKNOWLEDGE | DRIVER | DRIVER_OK
        #expect(harness.device.barRead(bar: 0, offset: Harness.Common.deviceStatus, size: 1)
                == 0x0B)

        // The accepted features survived the renegotiation.
        harness.device.barWrite(bar: 0, offset: Harness.Common.driverFeatureSelect, size: 4, value: 0)
        let accepted = harness.device.barRead(
            bar: 0, offset: Harness.Common.driverFeature, size: 4
        )
        #expect(accepted != 0)

        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.backend.processedQueues == [0])
    }

    // MARK: MSI-X

    @Test("The MSI-X capability places a two vector table and its PBA in BAR 0")
    func msixCapabilityLayout() {
        let harness = Harness()
        let capability = harness.device.capabilities[4]

        #expect(capability.id == 0x11)
        #expect(capability.body.count == 10)
        // Table size minus one: one queue plus the configuration vector.
        #expect(read16(capability.body, at: 0) == 1)
        #expect(read32(capability.body, at: 2) == 0x4000)      // table, BIR 0
        #expect(read32(capability.body, at: 6) == 0x5000)      // PBA, BIR 0
        #expect(harness.device.bars[0]?.size == 0x8000)
    }

    @Test("The capability body reports the live Message Control word")
    func msixCapabilityBodyIsLive() {
        let harness = Harness()
        harness.enableMSIX(functionMask: true)

        let body = harness.device.capabilityBody(capabilityIndex: 4)
        #expect(read16(body, at: 0) == 0xC001)
    }

    // QEMU (hw/virtio/virtio-pci.c, virtio_pci_common_write) stores a written
    // config or queue vector and reads it back whatever the MSI-X Enable state,
    // so the stored value is still there when the driver later enables MSI-X.
    // Only a value at or past the table size reads back as NO_VECTOR.
    @Test("With MSI-X disabled a vector in range is stored and reads back, as in QEMU")
    func msixDisabledVectorStored() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0)
        harness.setQueueVector(queue: 0, vector: 1)

        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 1)
    }

    @Test("With MSI-X disabled an out of range vector reads NO_VECTOR")
    func msixDisabledOutOfRangeVector() {
        let harness = Harness()
        let device = harness.device

        device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0x100)
        harness.setQueueVector(queue: 0, vector: 0x100)

        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0xFFFF)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 0xFFFF)
    }

    @Test("A vector stored while MSI-X was disabled carries a message once MSI-X is enabled")
    func msixStoredVectorUsedAfterEnable() {
        let harness = Harness()
        let device = harness.device
        harness.setQueueVector(queue: 0, vector: 1)
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        harness.enableMSIX()
        device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0000, data: 81)])
        #expect(harness.recorder.states.isEmpty)
    }

    @Test("With MSI-X disabled a stored vector does not stop the queue using INTx")
    func msixDisabledStoredVectorUsesINTx() {
        let harness = Harness()
        let device = harness.device
        harness.setQueueVector(queue: 0, vector: 1)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.messages.messages.isEmpty)
        #expect(harness.recorder.states == [true])
        #expect(device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 1)
    }

    @Test("With MSI-X enabled the vectors are stored, and out of range values read NO_VECTOR")
    func msixVectorRegisters() {
        let harness = Harness()
        let device = harness.device
        harness.enableMSIX()

        device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0)
        device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0x100)
        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0xFFFF)

        harness.setQueueVector(queue: 0, vector: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 1)
        harness.setQueueVector(queue: 0, vector: 0x100)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 0xFFFF)

        // Queue 1 does not exist, so its vector cannot be assigned.
        harness.setQueueVector(queue: 1, vector: 1)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 0xFFFF)
    }

    @Test("A used buffer notification sends the queue's message and no INTx")
    func msixQueueMessage() {
        let harness = Harness()
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.setQueueVector(queue: 0, vector: 1)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0000, data: 81)])
        #expect(harness.recorder.states.isEmpty)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A queue whose vector is NO_VECTOR is processed without any interrupt")
    func msixNoVectorIsSilent() {
        let harness = Harness()
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 80, masked: false)
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.backend.processedQueues == [0])
        #expect(harness.messages.messages.isEmpty)
        #expect(harness.recorder.states.isEmpty)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A masked entry sets its PBA bit, and unmasking sends the held message")
    func msixEntryMask() {
        let harness = Harness()
        let device = harness.device
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: true)
        harness.setQueueVector(queue: 0, vector: 1)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.messages.messages.isEmpty)
        #expect(device.barRead(bar: 0, offset: Harness.Register.msixPBA, size: 4) == 0b10)

        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0000, data: 81)])
        #expect(device.barRead(bar: 0, offset: Harness.Register.msixPBA, size: 4) == 0)
    }

    @Test("The function mask holds messages until it is cleared")
    func msixFunctionMask() {
        let harness = Harness()
        let device = harness.device
        harness.enableMSIX(functionMask: true)
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.setQueueVector(queue: 0, vector: 1)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()

        device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(harness.messages.messages.isEmpty)
        #expect(device.barRead(bar: 0, offset: Harness.Register.msixPBA, size: 4) == 0b10)

        harness.enableMSIX(functionMask: false)

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0000, data: 81)])
        #expect(device.barRead(bar: 0, offset: Harness.Register.msixPBA, size: 4) == 0)
    }

    @Test("A configuration change sends the configuration vector's message")
    func msixConfigurationChange() {
        let harness = Harness()
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 0, address: 0x0802_0040, data: 90, masked: false)

        // NO_VECTOR is the reset value, so nothing is sent yet.
        harness.device.signalConfigurationChange()
        #expect(harness.messages.messages.isEmpty)

        harness.device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0)
        harness.device.signalConfigurationChange()

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0040, data: 90)])
        #expect(harness.recorder.states.isEmpty)
    }

    @Test("A device reset returns the vectors to NO_VECTOR")
    func msixResetClearsVectors() {
        let harness = Harness()
        let device = harness.device
        harness.enableMSIX()
        device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0)
        harness.setQueueVector(queue: 0, vector: 1)

        harness.writeStatus(0)

        #expect(device.barRead(bar: 0, offset: Harness.Common.configMSIXVector, size: 2) == 0xFFFF)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueSelect, size: 2) == 0)
        #expect(device.barRead(bar: 0, offset: Harness.Common.queueMSIXVector, size: 2) == 0xFFFF)
    }

    @Test("Disabling MSI-X hands queue interrupts back to INTx")
    func msixDisableFallsBackToIntx() {
        let harness = Harness()
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.setQueueVector(queue: 0, vector: 1)
        harness.device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0)

        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)

        #expect(harness.messages.messages.isEmpty)
        #expect(harness.recorder.states == [true])
    }

    // MARK: Barriers

    @Test("Accesses outside BAR 0 are ignored")
    func otherBarsAreInert() {
        let harness = Harness()
        let device = harness.device

        #expect(device.barRead(bar: 1, offset: 0, size: 4) == 0)
        device.barWrite(bar: 1, offset: 0, size: 4, value: 0xFFFF)
        #expect(harness.owner.memory.read32(Harness.availableRing) == 0)
        #expect(harness.backend.configWrites.isEmpty)
    }

    private func read16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        guard offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private func read32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        guard offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }
}

/// Reads a little-endian 32 bit value from a capability body.
private func sharedRead32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
}

@Suite("VirtioPCI shared memory")
struct VirtioPCISharedMemoryTests {
    private static let eightGiB: UInt64 = 0x2_0000_0000
    private static let sharedBAR = 4

    private func makeDevice(
        regions: [VirtioSharedMemoryRegion]
    ) -> (VirtioPCIDevice, FakeBackend, MemoryOwner) {
        let owner = MemoryOwner(base: 0x4000_0000, size: 0x1_0000)
        let backend = FakeBackend()
        backend.sharedMemoryRegions = regions
        let device = VirtioPCIDevice(backend: backend, memory: owner.memory)
        return (device, backend, owner)
    }

    @Test("Without shared memory there is no BAR 4 and only the five virtio-pci capabilities")
    func plainDeviceHasNoSharedBAR() {
        let (device, _, owner) = makeDevice(regions: [])
        withExtendedLifetime(owner) {
            #expect(device.bars.count == 6)
            #expect(device.bars[Self.sharedBAR] == nil)
            #expect(device.capabilities.count == 5)
        }
    }

    @Test("A shared memory region is a 64 bit prefetchable BAR 4 of the region's size")
    func sharedRegionBAR() {
        let (device, _, owner) = makeDevice(regions: [VirtioSharedMemoryRegion(id: 1, size: Self.eightGiB)])
        withExtendedLifetime(owner) {
            #expect(device.bars[Self.sharedBAR] == PCIBar(size: Self.eightGiB, prefetchable: true, is64Bit: true))
            // The high dword of the 64 bit BAR belongs to BAR 4 and stays empty.
            #expect(device.bars[Self.sharedBAR + 1] == nil)
            // BAR 0 keeps the register block.
            #expect(device.bars[0] == PCIBar(size: VirtioPCIDevice.barSize))
        }
    }

    @Test("The shared memory capability is cfg_type 8 with cap_len 24, BAR 4 and shmid 1")
    func sharedCapabilityBytes() {
        let (device, _, owner) = makeDevice(regions: [VirtioSharedMemoryRegion(id: 1, size: Self.eightGiB)])
        withExtendedLifetime(owner) {
            let capabilities = device.capabilities
            #expect(capabilities.count == 6)
            // MSI-X keeps its place at index 4; the shared memory capability follows it.
            #expect(capabilities[4].id == 0x11)

            let capability = capabilities[5]
            #expect(capability.id == 0x09)
            #expect(capability.body.count == 22)
            #expect(capability.body[0] == 24)                       // cap_len
            #expect(capability.body[1] == 8)                        // cfg_type
            #expect(capability.body[2] == 4)                        // bar
            #expect(capability.body[3] == 1)                        // id (shmid)
            #expect(capability.body[4] == 0 && capability.body[5] == 0)
            #expect(sharedRead32(capability.body, at: 6) == 0)      // offset
            #expect(sharedRead32(capability.body, at: 10) == 0)     // length, low
            #expect(sharedRead32(capability.body, at: 14) == 0)     // offset, high
            #expect(sharedRead32(capability.body, at: 18) == 2)     // length, high (8 GiB)
        }
    }

    @Test("A barDecodeChanged report of BAR 4 reaches the backend once per base and nil after decode is off")
    func baseChangesReachBackend() {
        let (device, backend, owner) = makeDevice(regions: [VirtioSharedMemoryRegion(id: 1, size: Self.eightGiB)])
        withExtendedLifetime(owner) {
            // An unassigned, disabled BAR is not a change from the initial state.
            device.barDecodeChanged(bar: Self.sharedBAR, address: 0, memoryEnabled: false)
            #expect(backend.baseChanges.isEmpty)

            device.barDecodeChanged(bar: Self.sharedBAR, address: 0x8_0000_0000, memoryEnabled: true)
            device.barDecodeChanged(bar: Self.sharedBAR, address: 0x8_0000_0000, memoryEnabled: true)
            #expect(backend.baseChanges.count == 1)
            #expect(backend.baseChanges.first?.id == 1)
            #expect(backend.baseChanges.first?.base == 0x8_0000_0000)

            device.barDecodeChanged(bar: Self.sharedBAR, address: 0x8_0000_0000, memoryEnabled: false)
            #expect(backend.baseChanges.count == 2)
            #expect(backend.baseChanges.last?.base == nil)

            // Reports for other BARs do not concern the region.
            device.barDecodeChanged(bar: 0, address: 0x1000_0000, memoryEnabled: true)
            #expect(backend.baseChanges.count == 2)
        }
    }

    @Test("A device without shared memory never reports a base")
    func plainDeviceReportsNoBase() {
        let (device, backend, owner) = makeDevice(regions: [])
        withExtendedLifetime(owner) {
            device.barDecodeChanged(bar: Self.sharedBAR, address: 0x8_0000_0000, memoryEnabled: true)
            #expect(backend.baseChanges.isEmpty)
        }
    }

    @Test("FEATURES_OK reports the accepted feature bits to the backend once")
    func acceptedFeaturesReported() {
        let (device, backend, owner) = makeDevice(regions: [])
        withExtendedLifetime(owner) {
            // Offer VIRTIO_BLK_F_FLUSH (bit 9) and VERSION_1 (bit 32).
            device.barWrite(bar: 0, offset: 0x08, size: 4, value: 0)
            device.barWrite(bar: 0, offset: 0x0C, size: 4, value: 1 << 9)
            device.barWrite(bar: 0, offset: 0x08, size: 4, value: 1)
            device.barWrite(bar: 0, offset: 0x0C, size: 4, value: 1)
            device.barWrite(bar: 0, offset: 0x14, size: 1, value: 0x0B)   // ACK | DRIVER | FEATURES_OK
            device.barWrite(bar: 0, offset: 0x14, size: 1, value: 0x0B)

            #expect(backend.acceptedFeatures == [(1 << 9) | (1 << 32)])
        }
    }
}

/// Holds the first lowering of the interrupt line inside the handler, so that a raise
/// made by another thread can reach the handler before the lowering finishes.
private final class LoweringGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = true
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func hold(_ level: Bool) {
        guard !level else { return }
        lock.lock()
        let first = armed
        armed = false
        lock.unlock()
        guard first else { return }
        entered.signal()
        _ = release.wait(timeout: .now() + 5)
    }
}

@Suite("VirtioPCI interrupt delivery order")
struct VirtioPCIInterruptOrderTests {
    @Test("A raise that follows a concurrent ISR read reaches the line last, so the line ends high")
    func raiseAfterAcknowledgementIsDeliveredLast() {
        let harness = Harness()
        let gate = LoweringGate()
        let levels = LineRecorder()
        harness.device.connectInterrupt { level in
            gate.hold(level)
            levels.record(level)
        }
        harness.acceptFeatures()
        harness.writeStatus(0x0F)
        harness.prepareAvailableDescriptor(suppressInterrupt: false)
        harness.configureQueue()
        harness.device.barWrite(bar: 0, offset: Harness.Register.notify, size: 4, value: 0)
        #expect(levels.states == [true])

        // Thread A acknowledges the interrupt: the state goes low and the lowering is held.
        let acknowledged = DispatchSemaphore(value: 0)
        let device = harness.device
        Thread {
            _ = device.barRead(bar: 0, offset: Harness.Register.isr, size: 1)
            acknowledged.signal()
        }.start()
        #expect(gate.entered.wait(timeout: .now() + 2) == .success)

        // Thread B completes a used buffer: the state goes high again.
        let raised = DispatchSemaphore(value: 0)
        harness.owner.memory.write16(Harness.availableRing + 4 + 16 * 2, 1)
        harness.owner.memory.write16(Harness.usedRing + 2, 2)
        Thread {
            device.usedRingUpdated(index: 0)
            raised.signal()
        }.start()
        Thread.sleep(forTimeInterval: 0.1)
        gate.release.signal()

        #expect(acknowledged.wait(timeout: .now() + 2) == .success)
        #expect(raised.wait(timeout: .now() + 2) == .success)
        // The state is high, so the line must end high: the lowering may not overtake the raise.
        #expect(levels.states.last == true)
    }
}

/// The configuration-change signal a backend connects: INTx sets ISR bit 1, MSI-X sends the
/// configuration vector's message.
struct VirtioPCIConfigurationSignalTests {
    @Test("A backend's configuration signal sets ISR bit 1 and raises the line under INTx")
    func intxSetsConfigBit() {
        let harness = Harness()
        #expect(harness.backend.configurationSignal != nil)
        harness.backend.configurationSignal?()

        #expect(harness.recorder.states == [true])
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 2)
        #expect(harness.device.barRead(bar: 0, offset: Harness.Register.isr, size: 1) == 0)
    }

    @Test("A backend's configuration signal sends the configuration vector's message under MSI-X")
    func msixConfigurationSignal() {
        let harness = Harness()
        harness.enableMSIX()
        harness.setMSIXEntry(vector: 0, address: 0x0802_0040, data: 90, masked: false)
        harness.device.barWrite(bar: 0, offset: Harness.Common.configMSIXVector, size: 2, value: 0)

        harness.backend.configurationSignal?()

        #expect(harness.messages.messages == [MSIMessage(address: 0x0802_0040, data: 90)])
        #expect(harness.recorder.states.isEmpty)
    }
}
