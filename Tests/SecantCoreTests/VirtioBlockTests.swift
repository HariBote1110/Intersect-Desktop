import Foundation
import Testing

@testable import SecantCore

private let sectorSize = 512

/// A page aligned block of host memory registered with `GuestMemory`, plus small
/// helpers for loading and storing guest bytes.
private final class GuestRAM {
    let base: UInt64 = 0x4000_0000
    let size = 0x20_000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init() {
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        allocated.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        pointer = allocated
        memory = GuestMemory(base: base, pointer: allocated, size: size)
    }

    deinit {
        pointer.deallocate()
    }

    func address(_ offset: Int) -> UInt64 {
        base + UInt64(offset)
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

    /// Stores a request header (type u32, reserved u32, sector u64) in little endian.
    func writeRequestHeader(type: UInt32, sector: UInt64, at offset: Int) {
        pointer.storeBytes(of: type.littleEndian, toByteOffset: offset, as: UInt32.self)
        pointer.storeBytes(of: UInt32(0), toByteOffset: offset + 4, as: UInt32.self)
        pointer.storeBytes(of: sector.littleEndian, toByteOffset: offset + 8, as: UInt64.self)
    }
}

/// Builds a split virtqueue in guest memory so the tests can drive the device
/// side themselves: descriptor table, available ring and used ring.
private final class TestQueue {
    static let descriptorTableOffset = 0x1000
    static let availableRingOffset = 0x2000
    static let usedRingOffset = 0x3000

    let ram: GuestRAM
    let queue: VirtQueue
    let size: UInt16 = 8

    private var nextSlot: Int = 0

    init(ram: GuestRAM) {
        self.ram = ram
        queue = VirtQueue(
            memory: ram.memory,
            size: 8,
            descriptorTable: ram.address(Self.descriptorTableOffset),
            availableRing: ram.address(Self.availableRingOffset),
            usedRing: ram.address(Self.usedRingOffset)
        )
    }

    /// Places a chain of buffers in consecutive descriptor slots and links them.
    func buildChain(_ buffers: [VirtQueueBuffer]) -> UInt16 {
        let head = UInt16(nextSlot)
        for (index, buffer) in buffers.enumerated() {
            let slot = nextSlot + index
            let next = index + 1 < buffers.count ? UInt16(slot + 1) : nil
            writeDescriptor(slot: slot, buffer: buffer, next: next)
        }
        nextSlot += buffers.count
        return head
    }

    /// Publishes a chain head in the available ring.
    func publish(_ head: UInt16) {
        let indexOffset = Self.availableRingOffset + 2
        let index = ram.pointer.load(fromByteOffset: indexOffset, as: UInt16.self)
        let ringOffset = Self.availableRingOffset + 4 + Int(index % size) * 2
        ram.pointer.storeBytes(of: head, toByteOffset: ringOffset, as: UInt16.self)
        ram.pointer.storeBytes(of: index &+ 1, toByteOffset: indexOffset, as: UInt16.self)
    }

    var usedIndex: Int {
        Int(ram.pointer.load(fromByteOffset: Self.usedRingOffset + 2, as: UInt16.self))
    }

    func usedEntry(_ index: Int) -> (id: UInt32, length: UInt32) {
        let offset = Self.usedRingOffset + 4 + index * 8
        return (
            ram.pointer.load(fromByteOffset: offset, as: UInt32.self),
            ram.pointer.load(fromByteOffset: offset + 4, as: UInt32.self)
        )
    }

    private func writeDescriptor(slot: Int, buffer: VirtQueueBuffer, next: UInt16?) {
        let offset = Self.descriptorTableOffset + slot * 16
        var flags: UInt16 = 0
        if next != nil { flags |= 1 }               // VIRTQ_DESC_F_NEXT
        if buffer.deviceWritable { flags |= 2 }     // VIRTQ_DESC_F_WRITE
        ram.pointer.storeBytes(of: buffer.address, toByteOffset: offset, as: UInt64.self)
        ram.pointer.storeBytes(of: buffer.length, toByteOffset: offset + 8, as: UInt32.self)
        ram.pointer.storeBytes(of: flags, toByteOffset: offset + 12, as: UInt16.self)
        ram.pointer.storeBytes(of: next ?? 0, toByteOffset: offset + 14, as: UInt16.self)
    }
}

/// A temporary file created with `mkstemp` and removed when the test ends.
private final class TempDisk {
    enum Failure: Error {
        case createFailed
        case openFailed
        case writeFailed
    }

    let path: String
    private(set) var fd: Int32

    init(content: [UInt8], readOnly: Bool = false) throws {
        let template = NSTemporaryDirectory() + "vmm-virtio-block-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let writable = mkstemp(&templateBytes)
        guard writable >= 0 else { throw Failure.createFailed }
        path = String(cString: templateBytes)
        fd = writable

        var written = 0
        try content.withUnsafeBytes { buffer in
            while written < content.count {
                let result = pwrite(
                    writable,
                    buffer.baseAddress!.advanced(by: written),
                    content.count - written,
                    off_t(written)
                )
                if result <= 0 { throw Failure.writeFailed }
                written += result
            }
        }

        if readOnly {
            close(writable)
            fd = open(path, O_RDONLY)
            guard fd >= 0 else {
                unlink(path)
                throw Failure.openFailed
            }
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
        unlink(path)
    }

    func contents() -> [UInt8] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return [] }
        return Array(data)
    }
}

/// Convenience wrapper that owns the guest RAM, the queue and a backend.
private struct DiskHarness {
    let ram: GuestRAM
    let queue: TestQueue
    let disk: TempDisk
    let backend: VirtioBlockBackend

    init(content: [UInt8], readOnly: Bool = false) throws {
        ram = GuestRAM()
        queue = TestQueue(ram: ram)
        disk = try TempDisk(content: content, readOnly: readOnly)
        backend = try VirtioBlockBackend(
            fileDescriptor: disk.fd,
            readOnly: readOnly,
            memory: ram.memory
        )
    }
}

private func makePattern(count: Int, seed: UInt8 = 3) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: Int($0) * 7 + Int(seed)) }
}

@Suite("VirtioBlock")
struct VirtioBlockTests {
    // MARK: - Configuration space

    @Test("capacity reports the number of 512-byte sectors")
    func capacityIsReportedInSectors() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize * 3))
        #expect(harness.backend.readConfig(offset: 0, size: 8) == 3)
        #expect(harness.backend.readConfig(offset: 0, size: 4) == 3)
        #expect(harness.backend.readConfig(offset: 4, size: 4) == 0)
    }

    @Test("other configuration fields read as zero")
    func otherConfigurationFieldsAreZero() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        #expect(harness.backend.readConfig(offset: 8, size: 4) == 0)
        #expect(harness.backend.readConfig(offset: 0x20, size: 1) == 0)
    }

    @Test("features include FLUSH and only report RO for a read-only disk")
    func featureBits() throws {
        let writable = try DiskHarness(content: makePattern(count: sectorSize))
        #expect(writable.backend.deviceFeatures & (1 << 9) != 0)
        #expect(writable.backend.deviceFeatures & (1 << 5) == 0)
        #expect(writable.backend.deviceType == 2)
        #expect(writable.backend.queueCount == 1)
        #expect(writable.backend.maxQueueSize == 256)

        let readOnly = try DiskHarness(content: makePattern(count: sectorSize), readOnly: true)
        #expect(readOnly.backend.deviceFeatures & (1 << 5) != 0)
    }

    // MARK: - IN

    @Test("IN reads the requested sector and reports success")
    func readRequest() throws {
        let content = makePattern(count: sectorSize * 2)
        let harness = try DiskHarness(content: content)

        harness.ram.writeRequestHeader(type: 0, sector: 0, at: 0x6000)
        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedIndex == 1)
        let entry = harness.queue.usedEntry(0)
        #expect(entry.id == UInt32(head))
        #expect(entry.length == 513)
        #expect(harness.ram.read(at: 0x7000, count: 512) == Array(content[0..<sectorSize]))
        #expect(harness.ram.read(at: 0x8000, count: 1) == [0])
    }

    @Test("IN reads from a non-zero sector")
    func readFromSecondSector() throws {
        let content = makePattern(count: sectorSize * 3)
        let harness = try DiskHarness(content: content)

        harness.ram.writeRequestHeader(type: 0, sector: 2, at: 0x6000)
        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.ram.read(at: 0x7000, count: 512) == Array(content[sectorSize * 2..<sectorSize * 3]))
        #expect(harness.ram.read(at: 0x8000, count: 1) == [0])
    }

    // MARK: - OUT

    @Test("OUT writes the buffer and reports success")
    func writeRequest() throws {
        let original = makePattern(count: sectorSize * 2, seed: 11)
        let harness = try DiskHarness(content: original)
        let replacement = makePattern(count: sectorSize, seed: 200)
        harness.ram.write(replacement, at: 0x7000)
        harness.ram.writeRequestHeader(type: 1, sector: 1, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        let entry = harness.queue.usedEntry(0)
        #expect(entry.length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [0])
        #expect(harness.disk.contents() == Array(original[0..<sectorSize]) + replacement)
    }

    // MARK: - FLUSH

    @Test("FLUSH reports success with only the status byte written")
    func flushRequest() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 4, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [0])
    }

    // MARK: - GET_ID

    @Test("GET_ID returns the NUL padded serial number")
    func identityRequest() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 8, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 20, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 21)
        let identity = harness.ram.read(at: 0x7000, count: 20)
        #expect(identity == Array("intersect-vmm-disk".utf8) + [0, 0])
        #expect(harness.ram.read(at: 0x8000, count: 1) == [0])
    }

    @Test("GET_ID is truncated to a short buffer")
    func identityTruncatedToBufferLength() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 8, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 8, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 9)
        #expect(harness.ram.read(at: 0x7000, count: 8) == Array("intersec".utf8))
    }

    // MARK: - Rejected requests

    @Test("an unknown request type reports UNSUPP")
    func unknownRequestType() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 99, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [2])
    }

    @Test("a read beyond the disk reports IOERR")
    func readBeyondCapacity() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 0, sector: 1, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [1])
    }

    @Test("a write beyond the disk reports IOERR")
    func writeBeyondCapacity() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.write(makePattern(count: sectorSize), at: 0x7000)
        harness.ram.writeRequestHeader(type: 1, sector: 4, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.ram.read(at: 0x8000, count: 1) == [1])
    }

    @Test("OUT on a read-only disk reports IOERR and leaves the file alone")
    func writeOnReadOnlyDisk() throws {
        let original = makePattern(count: sectorSize)
        let harness = try DiskHarness(content: original, readOnly: true)
        harness.ram.write(makePattern(count: sectorSize, seed: 77), at: 0x7000)
        harness.ram.writeRequestHeader(type: 1, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [1])
        #expect(harness.disk.contents() == original)
    }

    @Test("a short header reports IOERR")
    func shortHeader() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.write([0, 0, 0, 0, 0, 0, 0, 0], at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 8, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: true),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 1)
        #expect(harness.ram.read(at: 0x8000, count: 1) == [1])
    }

    @Test("a missing status buffer is reported with a zero length")
    func missingStatusBuffer() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 0, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x7000), length: 512, deviceWritable: false),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedIndex == 1)
        let entry = harness.queue.usedEntry(0)
        #expect(entry.id == UInt32(head))
        #expect(entry.length == 0)
    }

    @Test("a read-only status buffer is reported with a zero length")
    func nonWritableStatusBuffer() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 4, sector: 0, at: 0x6000)

        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: false),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedEntry(0).length == 0)
    }

    // MARK: - Queue processing

    @Test("an empty queue is not served")
    func emptyQueue() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue) == false)
        #expect(harness.queue.usedIndex == 0)
    }

    @Test("every available chain is served in one pass")
    func servesAllChains() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))

        for index in 0..<3 {
            harness.ram.writeRequestHeader(type: 4, sector: 0, at: 0x6000 + index * 0x100)
            let head = harness.queue.buildChain([
                VirtQueueBuffer(
                    address: harness.ram.address(0x6000 + index * 0x100),
                    length: 16,
                    deviceWritable: false
                ),
                VirtQueueBuffer(
                    address: harness.ram.address(0x8000 + index * 0x10),
                    length: 1,
                    deviceWritable: true
                ),
            ])
            harness.queue.publish(head)
        }

        #expect(harness.backend.processQueue(index: 0, queue: harness.queue.queue))
        #expect(harness.queue.usedIndex == 3)
        for index in 0..<3 {
            #expect(harness.queue.usedEntry(index).length == 1)
            #expect(harness.ram.read(at: 0x8000 + index * 0x10, count: 1) == [0])
        }
    }

    @Test("only queue zero exists")
    func otherQueueIndexIsIgnored() throws {
        let harness = try DiskHarness(content: makePattern(count: sectorSize))
        harness.ram.writeRequestHeader(type: 4, sector: 0, at: 0x6000)
        let head = harness.queue.buildChain([
            VirtQueueBuffer(address: harness.ram.address(0x6000), length: 16, deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(0x8000), length: 1, deviceWritable: true),
        ])
        harness.queue.publish(head)

        #expect(harness.backend.processQueue(index: 1, queue: harness.queue.queue) == false)
        #expect(harness.queue.usedIndex == 0)
    }
}
