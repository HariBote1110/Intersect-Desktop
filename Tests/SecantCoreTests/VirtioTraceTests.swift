import Foundation
import Testing

@testable import SecantCore

/// A block-like backend with two queues. Its notifications report nothing to do.
private final class TraceBackend: VirtioDeviceBackend, @unchecked Sendable {
    let deviceType: UInt16 = 2
    var deviceFeatures: UInt64 = 1 << 9
    let queueCount = 2
    let maxQueueSize: UInt16 = 256

    func readConfig(offset: Int, size: Int) -> UInt64 {
        offset == 0 ? 0x5A : 0
    }

    func writeConfig(offset: Int, size: Int, value: UInt64) {}

    func processQueue(index: Int, queue: VirtQueue) -> Bool { false }

    func reset() {}
}

/// Collects the trace lines a device emits, in order.
private final class TraceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _lines
    }

    func append(_ line: String) {
        lock.lock()
        _lines.append(line)
        lock.unlock()
    }
}

/// Owns the host allocation backing `GuestMemory`.
private final class TraceMemory {
    static let base: UInt64 = 0x4000_0000
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init() {
        let size = 0x1_0000
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: Self.base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

@Suite("virtio-pci handshake trace")
struct VirtioTraceTests {
    private enum Common {
        static let deviceFeatureSelect: UInt64 = 0x00
        static let deviceFeature: UInt64 = 0x04
        static let driverFeatureSelect: UInt64 = 0x08
        static let driverFeature: UInt64 = 0x0C
        static let configMSIXVector: UInt64 = 0x10
        static let deviceStatus: UInt64 = 0x14
        static let queueSelect: UInt64 = 0x16
        static let queueSize: UInt64 = 0x18
        static let queueMSIXVector: UInt64 = 0x1A
        static let queueEnable: UInt64 = 0x1C
        static let queueDescriptor: UInt64 = 0x20
        static let queueDriver: UInt64 = 0x28
        static let queueDevice: UInt64 = 0x30
    }

    private static let deviceConfigOffset: UInt64 = 0x2000
    private static let notifyOffset: UInt64 = 0x3000

    // MARK: Selection

    @Test("The trace variable selects no slots, every slot, or a list of slots")
    func selectionParsing() {
        #expect(VirtioTraceSelection.parse(nil) == .off)
        #expect(VirtioTraceSelection.parse("") == .off)
        #expect(VirtioTraceSelection.parse("x") == .off)
        #expect(VirtioTraceSelection.parse("all") == .all)
        #expect(VirtioTraceSelection.parse("4") == .slots([4]))
        #expect(VirtioTraceSelection.parse(" 4, 6 ") == .slots([4, 6]))
        #expect(VirtioTraceSelection.all.includes(slot: 9))
        #expect(VirtioTraceSelection.slots([4]).includes(slot: 1) == false)
        #expect(VirtioTraceSelection.slots([4]).includes(slot: 4))
    }

    @Test("A selection that does not name a slot makes no tracer")
    func untracedSlotHasNoTracer() {
        let lines = TraceLines()
        #expect(VirtioTraceSelection.off.makeTracer(slot: 4, sink: lines.append) == nil)
        #expect(VirtioTraceSelection.slots([1]).makeTracer(slot: 4, sink: lines.append) == nil)
        #expect(VirtioTraceSelection.slots([4]).makeTracer(slot: 4, sink: lines.append) != nil)
    }

    // MARK: Formatting

    @Test("Status bits decode to flag names in handshake order")
    func statusFlagNames() {
        #expect(virtioStatusFlagNames(0x0F) == "ACK|DRIVER|FEATURES_OK|DRIVER_OK")
        #expect(virtioStatusFlagNames(0x80) == "FAILED")
        #expect(virtioStatusFlagNames(0x00) == "none")
        #expect(virtioStatusFlagNames(0x0B) == "ACK|DRIVER|FEATURES_OK")
        #expect(virtioStatusFlagNames(0x40) == "NEEDS_RESET")
        #expect(virtioStatusFlagNames(0x10) == "0x10")
    }

    @Test("A status write describes the old and the applied value")
    func statusWriteDescription() {
        #expect(describeVirtioStatusWrite(old: 0x00, requested: 0x01, applied: 0x01)
            == "device_status 0x00 (none) -> 0x01 (ACK)")
        #expect(describeVirtioStatusWrite(old: 0x0B, requested: 0x0F, applied: 0x0F)
            == "device_status 0x0B (ACK|DRIVER|FEATURES_OK) -> 0x0F (ACK|DRIVER|FEATURES_OK|DRIVER_OK)")
    }

    @Test("A refused FEATURES_OK is named in the status line")
    func statusWriteRefusedFeaturesOK() {
        #expect(describeVirtioStatusWrite(old: 0x01, requested: 0x09, applied: 0x01)
            == "device_status 0x01 (ACK) -> 0x01 (ACK); FEATURES_OK refused")
    }

    @Test("A status write of zero is described as a reset")
    func statusWriteReset() {
        #expect(describeVirtioStatusWrite(old: 0x0F, requested: 0x00, applied: 0x00)
            == "device_status 0x0F (ACK|DRIVER|FEATURES_OK|DRIVER_OK) -> 0x00 (none); reset")
    }

    // MARK: Traced device

    @Test("A traced device records a simulated handshake in order")
    func handshakeIsRecorded() {
        let lines = TraceLines()
        let memory = TraceMemory()
        let tracer = VirtioTracer(slot: 4, sink: lines.append)
        let device = VirtioPCIDevice(backend: TraceBackend(), memory: memory.memory, trace: tracer)

        // MSI-X Enable, as the guest sets it before the queue setup.
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0x8000)

        for status: UInt64 in [0x01, 0x03] {
            device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: status)
        }
        device.barWrite(bar: 0, offset: Common.deviceFeatureSelect, size: 4, value: 0)
        #expect(device.barRead(bar: 0, offset: Common.deviceFeature, size: 4) == 0x2000_0200)
        device.barWrite(bar: 0, offset: Common.deviceFeatureSelect, size: 4, value: 1)
        #expect(device.barRead(bar: 0, offset: Common.deviceFeature, size: 4) == 0x1)

        device.barWrite(bar: 0, offset: Common.driverFeatureSelect, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Common.driverFeature, size: 4, value: 0x200)
        device.barWrite(bar: 0, offset: Common.driverFeatureSelect, size: 4, value: 1)
        device.barWrite(bar: 0, offset: Common.driverFeature, size: 4, value: 0x1)
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x0B)

        device.barWrite(bar: 0, offset: Common.queueSelect, size: 2, value: 0)
        device.barWrite(bar: 0, offset: Common.queueSize, size: 2, value: 128)
        device.barWrite(bar: 0, offset: Common.configMSIXVector, size: 2, value: 0)
        device.barWrite(bar: 0, offset: Common.queueMSIXVector, size: 2, value: 0)
        let base = TraceMemory.base
        device.barWrite(bar: 0, offset: Common.queueDescriptor, size: 8, value: base)
        device.barWrite(bar: 0, offset: Common.queueDriver, size: 8, value: base + 0x1000)
        device.barWrite(bar: 0, offset: Common.queueDevice, size: 8, value: base + 0x2000)
        device.barWrite(bar: 0, offset: Common.queueEnable, size: 2, value: 1)
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x0F)

        #expect(device.barRead(bar: 0, offset: Self.deviceConfigOffset, size: 1) == 0x5A)
        for _ in 0..<5 {
            device.barWrite(bar: 0, offset: Self.notifyOffset, size: 2, value: 0)
        }
        device.emitTraceSummary()

        let recorded = lines.lines
        let expected = [
            "MSI-X enable 0 -> 1",
            "device_status 0x00 (none) -> 0x01 (ACK)",
            "device_status 0x01 (ACK) -> 0x03 (ACK|DRIVER)",
            "device_feature_select 0",
            "device_feature read select 0 value 0x20000200",
            "device_feature_select 1",
            "device_feature read select 1 value 0x00000001",
            "driver_feature_select 0",
            "driver_feature write select 0 value 0x00000200",
            "driver_feature_select 1",
            "driver_feature write select 1 value 0x00000001",
            "device_status 0x03 (ACK|DRIVER) -> 0x0B (ACK|DRIVER|FEATURES_OK)",
            "driver features accepted 0x0000000100000200",
            "queue_select 0",
            "queue 0 size write 0x0080 adopted",
            "msix_config write 0x0000 read back 0x0000",
            "queue 0 msix_vector write 0x0000 read back 0x0000",
            "queue 0 enable size 128 descriptor 0x0000000040000000 driver 0x0000000040001000 device 0x0000000040002000",
            "device_status 0x0B (ACK|DRIVER|FEATURES_OK) -> 0x0F (ACK|DRIVER|FEATURES_OK|DRIVER_OK)",
            "device config read offset 0x0000 size 1 value 0x5A",
            "notification queue 0 count 1 handled",
            "notification queue 0 count 2 handled",
            "notification queue 0 count 3 handled",
            "notification queue 0 count 4 handled",
            "notifications queue 0: 5 (first 4 logged)",
        ]
        #expect(recorded == expected.map { "virtio-pci[slot 4]: " + $0 })
    }

    @Test("Each change of MSI-X Enable or Function Mask is recorded on its own line")
    func msixCapabilityChangesAreRecorded() {
        let lines = TraceLines()
        let device = VirtioPCIDevice(
            backend: TraceBackend(),
            memory: TraceMemory().memory,
            trace: VirtioTracer(slot: 4, sink: lines.append)
        )
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0x8000)
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0xC000)
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0xC000)
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0x0000)

        #expect(lines.lines == [
            "virtio-pci[slot 4]: MSI-X enable 0 -> 1",
            "virtio-pci[slot 4]: MSI-X function mask 0 -> 1",
            "virtio-pci[slot 4]: MSI-X enable 1 -> 0",
            "virtio-pci[slot 4]: MSI-X function mask 1 -> 0",
        ])
    }

    @Test("A refused FEATURES_OK without VERSION_1 is recorded")
    func refusedFeaturesOKIsRecorded() {
        let lines = TraceLines()
        let device = VirtioPCIDevice(
            backend: TraceBackend(),
            memory: TraceMemory().memory,
            trace: VirtioTracer(slot: 4, sink: lines.append)
        )
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x01)
        device.barWrite(bar: 0, offset: Common.driverFeatureSelect, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Common.driverFeature, size: 4, value: 0)
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x09)

        #expect(lines.lines.last == "virtio-pci[slot 4]: device_status 0x01 (ACK) -> 0x01 (ACK); FEATURES_OK refused")
        #expect(device.barRead(bar: 0, offset: Common.deviceStatus, size: 1) == 0x01)
    }

    @Test("A FAILED status write is recorded by name")
    func failedStatusIsRecorded() {
        let lines = TraceLines()
        let device = VirtioPCIDevice(
            backend: TraceBackend(),
            memory: TraceMemory().memory,
            trace: VirtioTracer(slot: 4, sink: lines.append)
        )
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x80)
        #expect(lines.lines == ["virtio-pci[slot 4]: device_status 0x00 (none) -> 0x80 (FAILED)"])
    }

    @Test("An untraced device has no tracer and records nothing")
    func untracedDeviceIsSilent() {
        let lines = TraceLines()
        let device = VirtioPCIDevice(backend: TraceBackend(), memory: TraceMemory().memory)
        device.barWrite(bar: 0, offset: Common.deviceStatus, size: 1, value: 0x01)
        device.emitTraceSummary()
        #expect(lines.lines.isEmpty)
    }
}
