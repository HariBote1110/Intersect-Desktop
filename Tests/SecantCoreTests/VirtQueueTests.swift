import Foundation
import Testing

@testable import SecantCore

/// Layout of the rings inside the test memory region, in bytes from its base.
private enum Layout {
    static let base: UInt64 = 0x4000_0000
    static let size = 0x1_0000

    static let descriptorTable = base + 0x0000
    static let availableRing = base + 0x0800
    static let usedRing = base + 0x1000
    static let buffers = base + 0x2000

    /// Available and used ring offsets used by the driver and device.
    enum Ring {
        static let availableFlags = 0
        static let availableIndex = 2
        static let availableEntries = 4
        static let usedFlags = 0
        static let usedIndex = 2
        static let usedEntries = 4
        static let usedEntrySize = 8
    }
}

/// Descriptor flags from virtio 1.2 specification 2.7.5.
private enum DescriptorFlag {
    static let next: UInt16 = 1 << 0
    static let write: UInt16 = 1 << 1
    static let indirect: UInt16 = 1 << 2
}

/// Owns the host allocation that backs guest RAM for one test.
private final class MemoryRegion {
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(base: UInt64 = Layout.base, size: Int = Layout.size) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

/// Mimics the driver side: writes descriptors and the available ring.
private struct Driver {
    let memory: GuestMemory

    /// Writes one descriptor of the table.
    func writeDescriptor(
        index: UInt16,
        address: UInt64,
        length: UInt32,
        flags: UInt16,
        next: UInt16
    ) {
        let base = Layout.descriptorTable + UInt64(index) * 16
        guard let host = memory.pointer(at: base, length: 16) else { return }
        host.storeBytes(of: address, toByteOffset: 0, as: UInt64.self)
        host.storeBytes(of: length, toByteOffset: 8, as: UInt32.self)
        memory.write16(base + 12, flags)
        memory.write16(base + 14, next)
    }

    /// Publishes `head` as the next available entry and advances `available.idx`.
    func publish(head: UInt16, index: UInt16) {
        let slot = UInt64(index) % UInt64(self.size)
        let entry = Layout.availableRing + UInt64(Layout.Ring.availableEntries) + slot * 2
        memory.write16(entry, head)
        memory.write16(Layout.availableRing + UInt64(Layout.Ring.availableIndex), index &+ 1)
    }

    /// Sets the flags word of the available ring.
    func setAvailableFlags(_ flags: UInt16) {
        memory.write16(Layout.availableRing + UInt64(Layout.Ring.availableFlags), flags)
    }

    var size: UInt16 = 8
}

/// Read-only helpers for the device side results in the used ring.
private struct DeviceRings {
    let memory: GuestMemory

    func usedIndex() -> UInt16? {
        memory.read16(Layout.usedRing + UInt64(Layout.Ring.usedIndex))
    }

    func usedEntry(_ slot: Int) -> (head: UInt32, length: UInt32)? {
        let base = Layout.usedRing
            + UInt64(Layout.Ring.usedEntries)
            + UInt64(slot) * UInt64(Layout.Ring.usedEntrySize)
        guard let head = memory.read32(base), let length = memory.read32(base + 4) else {
            return nil
        }
        return (head, length)
    }
}

private struct Harness {
    let region: MemoryRegion
    let queue: VirtQueue
    let driver: Driver
    let rings: DeviceRings

    init(size: UInt16 = 8) {
        let region = MemoryRegion()
        self.region = region
        self.queue = VirtQueue(
            memory: region.memory,
            size: size,
            descriptorTable: Layout.descriptorTable,
            availableRing: Layout.availableRing,
            usedRing: Layout.usedRing
        )
        self.driver = Driver(memory: region.memory, size: size)
        self.rings = DeviceRings(memory: region.memory)
    }

    var memory: GuestMemory { region.memory }
}

@Suite("VirtQueue")
struct VirtQueueTests {
    // MARK: - Chains

    @Test("A single buffer chain reports one buffer")
    func singleBufferChain() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 512,
            flags: 0,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        let chain = try #require(try harness.queue.popAvailable())
        #expect(chain.head == 0)
        #expect(chain.buffers == [
            VirtQueueBuffer(address: Layout.buffers, length: 512, deviceWritable: false)
        ])
    }

    @Test("A chained request keeps the buffers in chain order")
    func multiBufferChain() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 3,
            address: Layout.buffers,
            length: 16,
            flags: DescriptorFlag.next,
            next: 5
        )
        harness.driver.writeDescriptor(
            index: 5,
            address: Layout.buffers + 0x100,
            length: 4096,
            flags: DescriptorFlag.next | DescriptorFlag.write,
            next: 1
        )
        harness.driver.writeDescriptor(
            index: 1,
            address: Layout.buffers + 0x200,
            length: 1,
            flags: DescriptorFlag.write,
            next: 0
        )
        harness.driver.publish(head: 3, index: 0)

        let chain = try #require(try harness.queue.popAvailable())
        #expect(chain.head == 3)
        #expect(chain.buffers == [
            VirtQueueBuffer(address: Layout.buffers, length: 16, deviceWritable: false),
            VirtQueueBuffer(address: Layout.buffers + 0x100, length: 4096, deviceWritable: true),
            VirtQueueBuffer(address: Layout.buffers + 0x200, length: 1, deviceWritable: true)
        ])
    }

    @Test("Chains are taken in publication order and then the queue reports empty")
    func sequentialChains() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 32,
            flags: 0,
            next: 0
        )
        harness.driver.writeDescriptor(
            index: 2,
            address: Layout.buffers + 0x40,
            length: 64,
            flags: DescriptorFlag.write,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)
        harness.driver.publish(head: 2, index: 1)

        let first = try #require(try harness.queue.popAvailable())
        #expect(first.head == 0)
        #expect(first.buffers.map(\.length) == [32])

        let second = try #require(try harness.queue.popAvailable())
        #expect(second.head == 2)
        #expect(second.buffers.map(\.length) == [64])

        #expect(try harness.queue.popAvailable() == nil)
    }

    @Test("The available index wraps from 0xFFFF to zero")
    func availableIndexWraps() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 8,
            flags: 0,
            next: 0
        )
        harness.driver.writeDescriptor(
            index: 6,
            address: Layout.buffers + 0x20,
            length: 9,
            flags: 0,
            next: 0
        )
        harness.driver.writeDescriptor(
            index: 2,
            address: Layout.buffers + 0x40,
            length: 3,
            flags: 0,
            next: 0
        )

        // Consume entries 0 ... 0xFFFE so the next one is published at 0xFFFF.
        for index in 0..<UInt16(0xFFFF) {
            harness.driver.publish(head: 0, index: index)
            let chain = try #require(try harness.queue.popAvailable())
            #expect(chain.head == 0)
        }
        #expect(try harness.queue.popAvailable() == nil)

        // Index 0xFFFF uses slot 7; after it the index wraps to zero and slot 0 is
        // reused for the following publication.
        harness.driver.publish(head: 6, index: 0xFFFF)
        let last = try #require(try harness.queue.popAvailable())
        #expect(last.head == 6)
        #expect(last.buffers.map(\.length) == [9])

        harness.driver.publish(head: 2, index: 0)
        let wrapped = try #require(try harness.queue.popAvailable())
        #expect(wrapped.head == 2)
        #expect(wrapped.buffers.map(\.length) == [3])

        #expect(try harness.queue.popAvailable() == nil)
    }

    // MARK: - Used ring

    @Test("pushUsed writes the head and length and advances used.idx")
    func pushUsedRing() throws {
        let harness = Harness()
        try harness.queue.pushUsed(head: 3, writtenLength: 513)
        try harness.queue.pushUsed(head: 5, writtenLength: 0)

        #expect(harness.rings.usedIndex() == 2)
        let first = try #require(harness.rings.usedEntry(0))
        #expect(first.head == 3)
        #expect(first.length == 513)
        let second = try #require(harness.rings.usedEntry(1))
        #expect(second.head == 5)
        #expect(second.length == 0)
    }

    @Test("used.idx wraps after 0xFFFF and reuses the ring slots")
    func usedIndexWraps() throws {
        let harness = Harness()
        // Pretend the driver already consumed a full round: the next slot is 0xFFFF % 8 = 7.
        #expect(harness.memory.write16(Layout.usedRing + UInt64(Layout.Ring.usedIndex), 0xFFFF))
        try harness.queue.pushUsed(head: 7, writtenLength: 1)

        #expect(harness.rings.usedIndex() == 0)
        let entry = try #require(harness.rings.usedEntry(7))
        #expect(entry.head == 7)
        #expect(entry.length == 1)

        // The following push reuses slot 0.
        try harness.queue.pushUsed(head: 2, writtenLength: 4)
        #expect(harness.rings.usedIndex() == 1)
        let wrapped = try #require(harness.rings.usedEntry(0))
        #expect(wrapped.head == 2)
        #expect(wrapped.length == 4)
    }

    // MARK: - Interrupt suppression

    @Test("An empty available flags word asks for an interrupt")
    func interruptByDefault() {
        let harness = Harness()
        harness.driver.setAvailableFlags(0)
        #expect(harness.queue.shouldInterrupt())
    }

    @Test("VIRTQ_AVAIL_F_NO_INTERRUPT suppresses the interrupt")
    func noInterruptFlag() {
        let harness = Harness()
        harness.driver.setAvailableFlags(1)
        #expect(harness.queue.shouldInterrupt() == false)

        // Unrelated bits do not change the decision.
        harness.driver.setAvailableFlags(0xFFFE)
        #expect(harness.queue.shouldInterrupt())

        harness.driver.setAvailableFlags(0xFFFF)
        #expect(harness.queue.shouldInterrupt() == false)
    }

    // MARK: - Bounds

    @Test("An available ring outside guest RAM is rejected")
    func availableRingOutOfBounds() {
        let region = MemoryRegion()
        let queue = VirtQueue(
            memory: region.memory,
            size: 8,
            descriptorTable: Layout.descriptorTable,
            availableRing: Layout.base + UInt64(Layout.size),
            usedRing: Layout.usedRing
        )
        #expect(throws: VirtQueueError.outOfBounds) {
            _ = try queue.popAvailable()
        }
    }

    @Test("A descriptor table outside guest RAM is rejected")
    func descriptorTableOutOfBounds() {
        let region = MemoryRegion()
        let queue = VirtQueue(
            memory: region.memory,
            size: 8,
            descriptorTable: Layout.base + UInt64(Layout.size) - 8,
            availableRing: Layout.availableRing,
            usedRing: Layout.usedRing
        )
        let driver = Driver(memory: region.memory, size: 8)
        driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.outOfBounds) {
            _ = try queue.popAvailable()
        }
    }

    @Test("A buffer address outside guest RAM is rejected")
    func bufferOutOfBounds() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.base + UInt64(Layout.size) - 4,
            length: 8,
            flags: DescriptorFlag.write,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.outOfBounds) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("A used ring outside guest RAM reports out of bounds")
    func usedRingOutOfBounds() {
        let region = MemoryRegion()
        let queue = VirtQueue(
            memory: region.memory,
            size: 8,
            descriptorTable: Layout.descriptorTable,
            availableRing: Layout.availableRing,
            usedRing: Layout.base + UInt64(Layout.size) - 4
        )
        #expect(throws: VirtQueueError.outOfBounds) {
            try queue.pushUsed(head: 0, writtenLength: 1)
        }
    }

    @Test("An empty buffer at the very end of RAM is still accepted")
    func emptyBufferAtEndOfMemory() throws {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.base + UInt64(Layout.size),
            length: 0,
            flags: DescriptorFlag.write,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        let chain = try #require(try harness.queue.popAvailable())
        #expect(chain.buffers == [
            VirtQueueBuffer(address: Layout.base + UInt64(Layout.size), length: 0, deviceWritable: true)
        ])
    }

    // MARK: - Malformed chains

    @Test("A chain that loops back on itself is malformed")
    func loopingChain() {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 8,
            flags: DescriptorFlag.next,
            next: 1
        )
        harness.driver.writeDescriptor(
            index: 1,
            address: Layout.buffers + 0x20,
            length: 8,
            flags: DescriptorFlag.next,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("A chain longer than the queue size is malformed")
    func chainLongerThanQueue() {
        let harness = Harness(size: 4)
        // Every descriptor points at the next one, so the walk never terminates
        // before it exceeds the queue size.
        for index in UInt16(0)..<4 {
            harness.driver.writeDescriptor(
                index: index,
                address: Layout.buffers + UInt64(index) * 0x10,
                length: 8,
                flags: DescriptorFlag.next,
                next: (index + 1) % 4
            )
        }
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("A next index outside the descriptor table is malformed")
    func nextIndexOutOfRange() {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 8,
            flags: DescriptorFlag.next,
            next: 8
        )
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("An available entry whose head is outside the table is malformed")
    func headOutOfRange() {
        let harness = Harness()
        harness.driver.publish(head: 99, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("An indirect descriptor is malformed")
    func indirectDescriptor() {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 8,
            flags: DescriptorFlag.indirect,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("A malformed chain is not consumed, so the queue stays stopped on it")
    func malformedChainStaysPending() {
        let harness = Harness()
        harness.driver.writeDescriptor(
            index: 0,
            address: Layout.buffers,
            length: 8,
            flags: DescriptorFlag.next,
            next: 0
        )
        harness.driver.publish(head: 0, index: 0)

        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
        // The driver index was not advanced, so the same broken chain comes back.
        #expect(throws: VirtQueueError.malformedChain) {
            _ = try harness.queue.popAvailable()
        }
    }

    @Test("EVENT_IDX suppresses interrupts until used.idx crosses used_event and publishes avail_event")
    func eventIndexInterruptsAndAvailEvent() throws {
        let queueSize: UInt16 = 8
        let region = MemoryRegion()
        let queue = VirtQueue(
            memory: region.memory,
            size: queueSize,
            descriptorTable: Layout.descriptorTable,
            availableRing: Layout.availableRing,
            usedRing: Layout.usedRing,
            eventIndex: true
        )
        let driver = Driver(memory: region.memory, size: queueSize)

        // used_event sits right after available.ring[queueSize].
        let usedEventAddr = Layout.availableRing + 4 + UInt64(queueSize) * 2
        // avail_event sits right after used.ring[queueSize].
        let availEventAddr = Layout.usedRing + 4 + UInt64(queueSize) * 8

        // Draining an empty queue publishes avail_event = 0.
        #expect(try queue.popAvailable() == nil)
        #expect(region.memory.read16(availEventAddr) == 0)

        // Publish one chain, consume it, then drain: avail_event advances to 1.
        driver.writeDescriptor(index: 0, address: Layout.buffers, length: 16, flags: 0, next: 0)
        driver.publish(head: 0, index: 0)
        #expect(try queue.popAvailable()?.head == 0)
        #expect(try queue.popAvailable() == nil)
        #expect(region.memory.read16(availEventAddr) == 1)

        // Driver asks to be interrupted only when used.idx passes 1 (i.e. 2nd completion).
        region.memory.write16(usedEventAddr, 1)
        try queue.pushUsed(head: 0, writtenLength: 16)
        #expect(queue.shouldInterrupt() == false)

        // Second completion crosses used_event = 1 -> interrupt fires.
        try queue.pushUsed(head: 1, writtenLength: 16)
        #expect(queue.shouldInterrupt() == true)

        // With no further completions, shouldInterrupt stays false.
        #expect(queue.shouldInterrupt() == false)
    }
}
