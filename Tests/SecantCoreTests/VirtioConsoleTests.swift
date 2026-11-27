import Foundation
import Testing

@testable import SecantCore

/// Guest RAM for the virtio-console tests: a page aligned host allocation.
private final class ConsoleRAM {
    static let base: UInt64 = 0x4000_0000
    static let size = 0x10_0000
    /// Buffers are handed out from here, above the queue rings.
    static let scratchStart = 0x8_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory
    private var scratch = scratchStart

    init() {
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: Self.size, alignment: 4096)
        allocated.initializeMemory(as: UInt8.self, repeating: 0, count: Self.size)
        pointer = allocated
        memory = GuestMemory(base: Self.base, pointer: allocated, size: Self.size)
    }

    deinit {
        pointer.deallocate()
    }

    func address(_ offset: Int) -> UInt64 {
        Self.base + UInt64(offset)
    }

    /// A fresh, zeroed, 64 byte aligned buffer in guest RAM.
    func allocate(_ count: Int) -> Int {
        let offset = scratch
        scratch += (max(count, 1) + 63) & ~63
        return offset
    }

    func write(_ bytes: [UInt8], at offset: Int) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { source in
            pointer.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    func read(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }
}

/// One buffer of a guest descriptor chain.
private struct GuestBuffer {
    var offset: Int
    var length: Int
    var writable: Bool
}

/// A split virtqueue of 64 descriptors in `ConsoleRAM`, driven from the test as a guest does.
private final class GuestQueue {
    static let size = 64

    let index: Int
    private let ram: ConsoleRAM
    private let descriptor: Int
    private let available: Int
    private let used: Int
    private var nextSlot = 0
    private var published: UInt16 = 0

    init(ram: ConsoleRAM, index: Int) {
        self.ram = ram
        self.index = index
        descriptor = 0x1000 + index * 0x3000
        available = descriptor + 0x1000
        used = descriptor + 0x2000
    }

    /// Publishes one descriptor chain made of `buffers`.
    func post(_ buffers: [GuestBuffer]) {
        let head = nextSlot
        for (position, buffer) in buffers.enumerated() {
            let slot = (nextSlot + position) % Self.size
            let isLast = position == buffers.count - 1
            let next = (nextSlot + position + 1) % Self.size
            let base = descriptor + slot * 16
            var flags: UInt16 = 0
            if !isLast { flags |= 1 }                  // VIRTQ_DESC_F_NEXT
            if buffer.writable { flags |= 2 }          // VIRTQ_DESC_F_WRITE
            ram.pointer.storeBytes(of: ram.address(buffer.offset), toByteOffset: base, as: UInt64.self)
            ram.pointer.storeBytes(of: UInt32(buffer.length), toByteOffset: base + 8, as: UInt32.self)
            ram.pointer.storeBytes(of: flags, toByteOffset: base + 12, as: UInt16.self)
            ram.pointer.storeBytes(of: UInt16(isLast ? 0 : next), toByteOffset: base + 14, as: UInt16.self)
        }
        nextSlot = (nextSlot + buffers.count) % Self.size

        let slot = Int(published) % Self.size
        ram.pointer.storeBytes(of: UInt16(head), toByteOffset: available + 4 + slot * 2, as: UInt16.self)
        published &+= 1
        ram.pointer.storeBytes(of: published, toByteOffset: available + 2, as: UInt16.self)
    }

    /// Posts a chain holding one device writable buffer and returns its offset in RAM.
    func postWritable(length: Int) -> Int {
        let offset = ram.allocate(length)
        post([GuestBuffer(offset: offset, length: length, writable: true)])
        return offset
    }

    /// Number of elements the device has put on the used ring.
    func usedCount() -> UInt16 {
        ram.pointer.load(fromByteOffset: used + 2, as: UInt16.self)
    }

    /// The `(id, len)` pair of the used ring element `position`.
    func usedElement(_ position: Int) -> (id: UInt32, length: UInt32) {
        let base = used + 4 + (position % Self.size) * 8
        return (
            ram.pointer.load(fromByteOffset: base, as: UInt32.self),
            ram.pointer.load(fromByteOffset: base + 4, as: UInt32.self)
        )
    }

    /// Forgets the rings, as a driver does after a device reset.
    func reset() {
        published = 0
        nextSlot = 0
        ram.pointer.storeBytes(of: UInt16(0), toByteOffset: available + 2, as: UInt16.self)
        ram.pointer.storeBytes(of: UInt16(0), toByteOffset: used + 2, as: UInt16.self)
    }
}

/// Collects values from callbacks that may run on other threads.
private final class Recorder<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }

    var values: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private struct MSI: Equatable {
    var address: UInt64
    var data: UInt32
}

/// Control message header (virtio 1.2, 5.3.6.1): id, event, value, little endian.
private func controlBytes(id: UInt32, event: UInt16, value: UInt16) -> [UInt8] {
    var bytes: [UInt8] = []
    for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: id >> shift)) }
    for shift in stride(from: 0, to: 16, by: 8) { bytes.append(UInt8(truncatingIfNeeded: event >> shift)) }
    for shift in stride(from: 0, to: 16, by: 8) { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) }
    return bytes
}

private func parseControl(_ bytes: [UInt8]) -> (id: UInt32, event: UInt16, value: UInt16) {
    let id = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    let event = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
    let value = UInt16(bytes[6]) | UInt16(bytes[7]) << 8
    return (id, event, value)
}

/// The control events of the specification.
private enum Event {
    static let deviceReady: UInt16 = 0
    static let portAdd: UInt16 = 1
    static let portReady: UInt16 = 3
    static let portOpen: UInt16 = 6
    static let portName: UInt16 = 7
}

/// A virtio-console device behind the real transport, with six queues driven
/// from the test.
private final class ConsoleHarness {
    static let ringBase: UInt64 = 0x4000_0000
    static let msixAddress: UInt64 = 0xFEE0_0000
    static let clipboardPort: UInt32 = 1
    static let portRX = 4
    static let controlRX = 2
    static let controlTX = 3
    static let portTX = 5

    let ram = ConsoleRAM()
    let console: VirtioConsole
    let device: VirtioPCIDevice
    let queues: [GuestQueue]
    let msi = Recorder<MSI>()
    let received = Recorder<Data>()

    init() {
        console = VirtioConsole(memory: ram.memory)
        device = VirtioPCIDevice(backend: console, memory: ram.memory)
        device.connectMSI { [msi] address, data in msi.append(MSI(address: address, data: data)) }
        console.onReceive = { [received] data in received.append(data) }
        console.requestService = { [weak device] index in device?.serviceQueueFromHost(index: index) }
        let ram = self.ram
        queues = (0..<6).map { GuestQueue(ram: ram, index: $0) }
    }

    private func write(_ value: UInt64, size: Int, at offset: UInt64) {
        device.barWrite(bar: 0, offset: offset, size: size, value: value)
    }

    /// Feature negotiation and the status sequence up to DRIVER_OK.
    func negotiate(finish: Bool = true) {
        write(0, size: 1, at: 0x14)                               // reset
        write(0x03, size: 1, at: 0x14)                            // ACKNOWLEDGE | DRIVER
        for select in UInt64(0)...1 {
            write(select, size: 4, at: 0x00)
            let offered = device.barRead(bar: 0, offset: 0x04, size: 4)
            write(select, size: 4, at: 0x08)
            write(offered, size: 4, at: 0x0C)
        }
        write(0x0B, size: 1, at: 0x14)                            // ... | FEATURES_OK
        if finish {
            write(0x0F, size: 1, at: 0x14)                        // ... | DRIVER_OK
        }
    }

    /// Enables every queue with 64 descriptors.
    func configureQueues() {
        for queue in queues {
            write(UInt64(queue.index), size: 2, at: 0x16)
            write(UInt64(GuestQueue.size), size: 2, at: 0x18)
            write(ram.address(queue.index * 0x3000 + 0x1000), size: 8, at: 0x20)
            write(ram.address(queue.index * 0x3000 + 0x1000 + 0x1000), size: 8, at: 0x28)
            write(ram.address(queue.index * 0x3000 + 0x1000 + 0x2000), size: 8, at: 0x30)
            write(1, size: 2, at: 0x1C)
        }
    }

    /// Notifies one queue (`queue_notify_off` equals the queue index).
    func notify(_ index: Int) {
        write(0, size: 2, at: 0x3000 + UInt64(index) * 4)
    }

    /// Enables MSI-X and assigns `queue`'s vector to `vector`.
    func enableMSIX(queue: Int, vector: UInt64) {
        device.capabilityWrite(capabilityIndex: 4, offset: 0, size: 2, value: 0x8000)
        write(UInt64(queue), size: 2, at: 0x16)
        write(vector, size: 2, at: 0x1A)
    }

    func setMSIXEntry(vector: Int, address: UInt64, data: UInt32) {
        let base = 0x4000 + UInt64(vector * 16)
        write(address, size: 8, at: base)
        write(UInt64(data), size: 4, at: base + 8)
        write(0, size: 4, at: base + 12)
    }

    /// The guest sends one control message on the control transmit queue.
    func guestControl(id: UInt32, event: UInt16, value: UInt16, trailing: [UInt8] = []) {
        let bytes = controlBytes(id: id, event: event, value: value) + trailing
        let offset = ram.allocate(bytes.count)
        ram.write(bytes, at: offset)
        queues[Self.controlTX].post([GuestBuffer(offset: offset, length: bytes.count, writable: false)])
        notify(Self.controlTX)
    }

    /// Fresh rings and a fresh device, as after a reset.
    func resetGuest() {
        for queue in queues {
            queue.reset()
        }
    }
}

@Suite("virtio-console: named port, control messages and host to guest data")
struct VirtioConsoleTests {
    @Test("The device identifies itself as a multiport console with six queues")
    func identity() {
        let harness = ConsoleHarness()
        let console = harness.console

        #expect(console.deviceType == 3)
        #expect(console.queueCount == 6)
        #expect(console.deviceFeatures & (1 << 1) != 0)     // VIRTIO_CONSOLE_F_MULTIPORT
        #expect(console.pciClassCode == 0x078000)
        #expect(console.pciSubsystemID == 0x1100)
        #expect(harness.device.deviceID == 0x1043)
    }

    @Test("The configuration space reports max_nr_ports 2 and zero size and emergency write")
    func configuration() {
        let harness = ConsoleHarness()
        let base: UInt64 = 0x2000

        #expect(harness.device.barRead(bar: 0, offset: base + 0, size: 2) == 0)    // cols
        #expect(harness.device.barRead(bar: 0, offset: base + 2, size: 2) == 0)    // rows
        #expect(harness.device.barRead(bar: 0, offset: base + 4, size: 4) == 2)    // max_nr_ports
        #expect(harness.device.barRead(bar: 0, offset: base + 8, size: 4) == 0)    // emerg_wr
    }

    @Test("DEVICE_READY from the guest is answered with PORT_ADD for port 1 only")
    func deviceReadyAddsOnlyThePort() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()

        let rx = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.controlRX)
        harness.guestControl(id: 0, event: Event.deviceReady, value: 1)

        let queue = harness.queues[ConsoleHarness.controlRX]
        #expect(queue.usedCount() == 1)
        #expect(queue.usedElement(0).length == 8)
        #expect(parseControl(harness.ram.read(at: rx, count: 8)) == (1, Event.portAdd, 0))
    }

    @Test("PORT_READY for port 1 is answered with PORT_NAME, then PORT_OPEN")
    func portReadyNamesAndOpensThePort() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()

        let add = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        let name = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        let open = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.controlRX)
        harness.guestControl(id: 0, event: Event.deviceReady, value: 1)
        harness.guestControl(id: 1, event: Event.portReady, value: 1)

        let queue = harness.queues[ConsoleHarness.controlRX]
        #expect(queue.usedCount() == 3)
        #expect(parseControl(harness.ram.read(at: add, count: 8)) == (1, Event.portAdd, 0))

        let nameBytes = Array("org.secant.clipboard".utf8)
        #expect(queue.usedElement(1).length == UInt32(8 + nameBytes.count))
        let nameReply = harness.ram.read(at: name, count: 8 + nameBytes.count)
        #expect(parseControl(Array(nameReply[0..<8])) == (1, Event.portName, 1))
        #expect(Array(nameReply[8...]) == nameBytes)

        #expect(parseControl(harness.ram.read(at: open, count: 8)) == (1, Event.portOpen, 1))
    }

    @Test("Control messages wait for receive buffers and are delivered once the guest posts them")
    func controlMessagesWaitForBuffers() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()

        harness.guestControl(id: 0, event: Event.deviceReady, value: 1)
        #expect(harness.queues[ConsoleHarness.controlRX].usedCount() == 0)

        let rx = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.controlRX)

        #expect(harness.queues[ConsoleHarness.controlRX].usedCount() == 1)
        #expect(parseControl(harness.ram.read(at: rx, count: 8)) == (1, Event.portAdd, 0))
    }

    @Test("The guest's port 1 transmit bytes reach onReceive, across chained buffers")
    func guestTransmitReachesHost() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()

        let first = harness.ram.allocate(2)
        let second = harness.ram.allocate(2)
        harness.ram.write(Array("ab".utf8), at: first)
        harness.ram.write(Array("cd".utf8), at: second)
        harness.queues[ConsoleHarness.portTX].post([
            GuestBuffer(offset: first, length: 2, writable: false),
            GuestBuffer(offset: second, length: 2, writable: false),
        ])
        harness.notify(ConsoleHarness.portTX)
        harness.console.waitForReceiveDelivery()

        #expect(harness.received.values == [Data("abcd".utf8)])
        #expect(harness.queues[ConsoleHarness.portTX].usedCount() == 1)
    }

    @Test("Host data sent before any receive buffer is buffered, then split over small buffers with the port 1 MSI")
    func bufferedHostDataIsDeliveredWithMSI() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()
        harness.enableMSIX(queue: ConsoleHarness.portRX, vector: 4)
        harness.setMSIXEntry(vector: 4, address: ConsoleHarness.msixAddress, data: 0x44)

        let payload = Data((0..<40).map { UInt8($0 + 1) })
        harness.console.send(payload, port: ConsoleHarness.clipboardPort)
        #expect(harness.msi.values.isEmpty)

        let rx = harness.queues[ConsoleHarness.portRX]
        let buffers = (0..<3).map { _ in rx.postWritable(length: 16) }
        harness.notify(ConsoleHarness.portRX)

        #expect(rx.usedCount() == 3)
        #expect(rx.usedElement(0).length == 16)
        #expect(rx.usedElement(1).length == 16)
        #expect(rx.usedElement(2).length == 8)

        var delivered: [UInt8] = []
        delivered += harness.ram.read(at: buffers[0], count: 16)
        delivered += harness.ram.read(at: buffers[1], count: 16)
        delivered += harness.ram.read(at: buffers[2], count: 8)
        #expect(delivered == Array(payload))

        #expect(harness.msi.values == [MSI(address: ConsoleHarness.msixAddress, data: 0x44)])
    }

    @Test("Host data is pushed to posted buffers without a guest notification")
    func hostSendPushesWithoutNotification() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()
        harness.enableMSIX(queue: ConsoleHarness.portRX, vector: 4)
        harness.setMSIXEntry(vector: 4, address: ConsoleHarness.msixAddress, data: 0x44)

        let rx = harness.queues[ConsoleHarness.portRX].postWritable(length: 64)
        harness.console.send(Data("pushed".utf8), port: ConsoleHarness.clipboardPort)

        #expect(harness.queues[ConsoleHarness.portRX].usedCount() == 1)
        #expect(harness.ram.read(at: rx, count: 6) == Array("pushed".utf8))
        #expect(harness.msi.values == [MSI(address: ConsoleHarness.msixAddress, data: 0x44)])
    }

    @Test("serviceQueueFromHost does nothing before DRIVER_OK, and delivers once the driver is OK")
    func hostServiceWaitsForDriverOK() {
        let harness = ConsoleHarness()
        harness.negotiate(finish: false)
        harness.configureQueues()

        let rx = harness.queues[ConsoleHarness.portRX]
        let first = rx.postWritable(length: 64)
        harness.console.send(Data("first".utf8), port: ConsoleHarness.clipboardPort)
        harness.device.serviceQueueFromHost(index: ConsoleHarness.portRX)
        #expect(rx.usedCount() == 0)
        #expect(harness.msi.values.isEmpty)

        harness.device.barWrite(bar: 0, offset: 0x14, size: 1, value: 0x0F)
        let second = rx.postWritable(length: 64)
        harness.console.send(Data("second".utf8), port: ConsoleHarness.clipboardPort)

        // Both sends were still buffered, so the first posted buffer takes them together.
        #expect(rx.usedCount() == 1)
        #expect(harness.ram.read(at: first, count: 11) == Array("firstsecond".utf8))
        #expect(harness.ram.read(at: second, count: 6) == [0, 0, 0, 0, 0, 0])
    }

    @Test("The traffic totals in the summary survive a device reset, which Windows also performs at shutdown")
    func countersSurviveReset() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()
        _ = harness.queues[ConsoleHarness.portRX].postWritable(length: 64)
        harness.console.send(Data("hello".utf8), port: ConsoleHarness.clipboardPort)
        #expect(harness.console.summary().contains("to guest 5 bytes"))

        harness.device.reset()
        #expect(harness.console.summary().contains("to guest 5 bytes"))
    }

    @Test("A device reset clears the ports, the control state and the buffered host data")
    func resetClearsState() {
        let harness = ConsoleHarness()
        harness.negotiate()
        harness.configureQueues()
        _ = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.controlRX)
        harness.guestControl(id: 0, event: Event.deviceReady, value: 1)
        #expect(harness.queues[ConsoleHarness.controlRX].usedCount() == 1)

        harness.console.send(Data("stale".utf8), port: ConsoleHarness.clipboardPort)
        harness.device.reset()
        harness.resetGuest()

        harness.negotiate()
        harness.configureQueues()
        let rx = harness.queues[ConsoleHarness.portRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.portRX)
        #expect(harness.queues[ConsoleHarness.portRX].usedCount() == 0)
        #expect(harness.ram.read(at: rx, count: 5) == [0, 0, 0, 0, 0])

        let control = harness.queues[ConsoleHarness.controlRX].postWritable(length: 64)
        harness.notify(ConsoleHarness.controlRX)
        harness.guestControl(id: 0, event: Event.deviceReady, value: 1)
        #expect(harness.queues[ConsoleHarness.controlRX].usedCount() == 1)
        #expect(parseControl(harness.ram.read(at: control, count: 8)) == (1, Event.portAdd, 0))
    }
}
