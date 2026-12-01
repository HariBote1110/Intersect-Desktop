import Foundation
import Testing

@testable import SecantCore

/// Guest RAM for the virtio-gpu tests: a page aligned host allocation.
final class GPURAM {
    static let base: UInt64 = 0x4000_0000
    static let size = 0x4_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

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

/// A split virtqueue of 64 descriptors laid out in `GPURAM`, driven from the test.
final class GPUQueue {
    static let size = 64

    let queue: VirtQueue
    private let ram: GPURAM
    private let availableOffset: Int
    private let descriptorOffset: Int
    private var nextSlot = 0

    init(ram: GPURAM, descriptorOffset: Int, availableOffset: Int, usedOffset: Int) {
        self.ram = ram
        self.descriptorOffset = descriptorOffset
        self.availableOffset = availableOffset
        queue = VirtQueue(
            memory: ram.memory,
            size: UInt16(Self.size),
            descriptorTable: ram.address(descriptorOffset),
            availableRing: ram.address(availableOffset),
            usedRing: ram.address(usedOffset)
        )
    }

    /// Places the buffers in one chain (in consecutive descriptor slots) and publishes it.
    func submit(_ buffers: [VirtQueueBuffer]) {
        let head = nextSlot
        for (index, buffer) in buffers.enumerated() {
            let slot = (nextSlot + index) % Self.size
            let isLast = index == buffers.count - 1
            let next = (nextSlot + index + 1) % Self.size
            writeDescriptor(slot: slot, buffer: buffer, next: isLast ? nil : next)
        }
        nextSlot = (nextSlot + buffers.count) % Self.size
        publish(UInt16(head))
    }

    private func writeDescriptor(slot: Int, buffer: VirtQueueBuffer, next: Int?) {
        let offset = descriptorOffset + slot * 16
        var flags: UInt16 = 0
        if next != nil { flags |= 1 }             // VIRTQ_DESC_F_NEXT
        if buffer.deviceWritable { flags |= 2 }   // VIRTQ_DESC_F_WRITE
        ram.pointer.storeBytes(of: buffer.address, toByteOffset: offset, as: UInt64.self)
        ram.pointer.storeBytes(of: buffer.length, toByteOffset: offset + 8, as: UInt32.self)
        ram.pointer.storeBytes(of: flags, toByteOffset: offset + 12, as: UInt16.self)
        ram.pointer.storeBytes(of: UInt16(next ?? 0), toByteOffset: offset + 14, as: UInt16.self)
    }

    private func publish(_ head: UInt16) {
        let index = ram.pointer.load(fromByteOffset: availableOffset + 2, as: UInt16.self)
        let ringOffset = availableOffset + 4 + Int(index % UInt16(Self.size)) * 2
        ram.pointer.storeBytes(of: head, toByteOffset: ringOffset, as: UInt16.self)
        ram.pointer.storeBytes(of: index &+ 1, toByteOffset: availableOffset + 2, as: UInt16.self)
    }
}

/// The virtio-gpu backend with a control queue and a cursor queue in guest RAM.
/// Records each `onScanoutFlush` call and the flush count the callback read back.
private final class FlushNotices: @unchecked Sendable {
    private let lock = NSLock()
    private var framesRead: [Int] = []

    func record(frames: Int) {
        lock.lock()
        framesRead.append(frames)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return framesRead.count
    }

    var framesSeen: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return framesRead
    }
}

private final class GPUHarness {
    let ram = GPURAM()
    let control: GPUQueue
    let cursor: GPUQueue
    let gpu: VirtioGPU
    private var scratch = 0x1_0000

    init(width: UInt32 = 1920, height: UInt32 = 1080, threeD: GPU3DConfiguration? = nil) {
        control = GPUQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        cursor = GPUQueue(ram: ram, descriptorOffset: 0x4000, availableOffset: 0x5000, usedOffset: 0x6000)
        gpu = try! VirtioGPU(width: width, height: height, memory: ram.memory, threeD: threeD)
    }

    /// Hands out a fresh, zeroed guest buffer in the scratch area.
    private func allocate(_ count: Int) -> Int {
        let offset = scratch
        scratch += (max(count, 1) + 63) & ~63
        return offset
    }

    /// Sends one controlq request and returns the bytes the device wrote back.
    func sendControl(_ request: [UInt8], responseLength: Int = 24) -> [UInt8] {
        let requestAt = allocate(request.count)
        let responseAt = allocate(responseLength)
        ram.write(request, at: requestAt)
        control.submit([
            VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: ram.address(responseAt), length: UInt32(responseLength), deviceWritable: true),
        ])
        _ = gpu.processQueue(index: 0, queue: control.queue)
        return ram.read(at: responseAt, count: responseLength)
    }

    /// Sends one cursorq request and returns the bytes the device wrote back.
    func sendCursor(_ request: [UInt8]) -> [UInt8] {
        let requestAt = allocate(request.count)
        let responseAt = allocate(24)
        ram.write(request, at: requestAt)
        cursor.submit([
            VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: ram.address(responseAt), length: 24, deviceWritable: true),
        ])
        _ = gpu.processQueue(index: 1, queue: cursor.queue)
        return ram.read(at: responseAt, count: 24)
    }
}

/// A block-type backend with nothing to serve: only its identity is under test.
private final class IdentityOnlyBlockBackend: VirtioDeviceBackend, @unchecked Sendable {
    var deviceType: UInt16 { 2 }
    var deviceFeatures: UInt64 { 0 }
    var queueCount: Int { 1 }
    var maxQueueSize: UInt16 { 8 }
    func readConfig(offset: Int, size: Int) -> UInt64 { 0 }
    func writeConfig(offset: Int, size: Int, value: UInt64) {}
    func processQueue(index: Int, queue: VirtQueue) -> Bool { false }
    func reset() {}
}

/// Reads a configuration register of the function in `slot` through ECAM.
private func configRead(_ bridge: PCIHostBridge, slot: Int, register: Int, size: Int) -> UInt64? {
    let base: UInt64 = 0x3F00_0000
    return bridge.mmioRead(address: base | (UInt64(slot) << 15) | UInt64(register), size: size)
}

// MARK: - Request builders (little endian, virtio 1.2 section 5.7.6)

private func le32(_ value: UInt32) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

private func le64(_ value: UInt64) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

/// `virtio_gpu_ctrl_hdr`: type, flags, fence id, context id, ring index and padding.
private func ctrlHeader(_ type: UInt32, flags: UInt32 = 0, fence: UInt64 = 0, context: UInt32 = 0) -> [UInt8] {
    le32(type) + le32(flags) + le64(fence) + le32(context) + [0, 0, 0, 0]
}

private func rect(_ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32) -> [UInt8] {
    le32(x) + le32(y) + le32(width) + le32(height)
}

private func createResource(_ id: UInt32, format: UInt32, width: UInt32, height: UInt32) -> [UInt8] {
    ctrlHeader(0x0101) + le32(id) + le32(format) + le32(width) + le32(height)
}

private func unrefResource(_ id: UInt32) -> [UInt8] {
    ctrlHeader(0x0102) + le32(id) + le32(0)
}

private func setScanout(_ scanout: UInt32, _ area: [UInt8], resource: UInt32) -> [UInt8] {
    ctrlHeader(0x0103) + area + le32(scanout) + le32(resource)
}

private func flushResource(_ id: UInt32, _ area: [UInt8]) -> [UInt8] {
    ctrlHeader(0x0104) + area + le32(id) + le32(0)
}

private func transferToHost(_ id: UInt32, _ area: [UInt8], offset: UInt64) -> [UInt8] {
    ctrlHeader(0x0105) + area + le64(offset) + le32(id) + le32(0)
}

private func attachBacking(_ id: UInt32, entries: [(address: UInt64, length: UInt32)]) -> [UInt8] {
    var bytes = ctrlHeader(0x0106) + le32(id) + le32(UInt32(entries.count))
    for entry in entries {
        bytes += le64(entry.address) + le32(entry.length) + le32(0)
    }
    return bytes
}

private func detachBacking(_ id: UInt32) -> [UInt8] {
    ctrlHeader(0x0107) + le32(id) + le32(0)
}

/// `virtio_gpu_update_cursor` and `virtio_gpu_move_cursor` share one layout.
private func cursorCommand(_ type: UInt32) -> [UInt8] {
    ctrlHeader(type) + le32(0) + le32(10) + le32(10) + le32(0) + le32(0) + le32(0) + le32(0) + le32(0)
}

private func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
}

private func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
}

/// Response types (virtio 1.2 section 5.7.6.7).
private enum Response {
    static let okNoData: UInt32 = 0x1100
    static let okDisplayInfo: UInt32 = 0x1101
    static let okCapsetInfo: UInt32 = 0x1102
    static let okCapset: UInt32 = 0x1103
    static let errorUnspecified: UInt32 = 0x1200
    static let errorInvalidScanout: UInt32 = 0x1202
    static let errorInvalidResource: UInt32 = 0x1203
    static let errorInvalidParameter: UInt32 = 0x1205
}

/// `VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM`, bytes B, G, R, X in memory.
private let formatB8G8R8X8: UInt32 = 2

/// The first `count` bytes of a captured frame.
private func bytesOf(_ frame: BGRXFrame, count: Int) -> [UInt8] {
    (0..<count).map { frame.pointer.load(fromByteOffset: $0, as: UInt8.self) }
}

/// The RGBA value the snapshot reports for pixel `index` of the test frame.
private func expectedPixel(_ index: Int) -> [UInt8] {
    [UInt8(index * 10 + 3), UInt8(index * 10 + 2), UInt8(index * 10 + 1), 255]
}

/// `virtio_gpu_update_cursor`: position, resource and hot spot (virtio 1.2, 5.7.6.10).
private func updateCursor(x: UInt32, y: UInt32, resource: UInt32, hotX: UInt32 = 0, hotY: UInt32 = 0) -> [UInt8] {
    ctrlHeader(0x0300) + le32(0) + le32(x) + le32(y) + le32(0)
        + le32(resource) + le32(hotX) + le32(hotY) + le32(0)
}

/// `virtio_gpu_move_cursor`: the same layout as the update, with only the position read.
private func moveCursor(x: UInt32, y: UInt32, resource: UInt32 = 0xDEAD) -> [UInt8] {
    ctrlHeader(0x0301) + le32(0) + le32(x) + le32(y) + le32(0)
        + le32(resource) + le32(0) + le32(0) + le32(0)
}

/// Creates a resource of `format`, backs it with `pixels` at guest offset 0x8000 and
/// transfers the whole of it to the host.
private func uploadResource(_ harness: GPUHarness, id: UInt32, format: UInt32,
                            width: UInt32, height: UInt32, pixels: [UInt8]) {
    harness.ram.write(pixels, at: 0x8000)
    _ = harness.sendControl(createResource(id, format: format, width: width, height: height))
    _ = harness.sendControl(attachBacking(id, entries: [(harness.ram.address(0x8000), UInt32(pixels.count))]))
    _ = harness.sendControl(transferToHost(id, rect(0, 0, width, height), offset: 0))
}

@Suite("VirtioGPU")
struct VirtioGPUTests {
    // MARK: - Display information

    @Test("GET_DISPLAY_INFO reports scanout 0 enabled at the preferred size")
    func displayInfo() {
        let harness = GPUHarness(width: 1920, height: 1080)
        let response = harness.sendControl(ctrlHeader(0x0100), responseLength: 408)
        #expect(u32(response, 0) == Response.okDisplayInfo)
        #expect(u32(response, 24) == 0)          // x
        #expect(u32(response, 28) == 0)          // y
        #expect(u32(response, 32) == 1920)       // width
        #expect(u32(response, 36) == 1080)       // height
        #expect(u32(response, 40) == 1)          // enabled
        #expect(u32(response, 48 + 16) == 0)     // scanout 1 is not enabled
    }

    // MARK: - The full 2D flow

    @Test("A 4 by 2 B8G8R8X8 frame is created, backed across a page, scanned out, transferred and flushed")
    func fullFlow() {
        let harness = GPUHarness()
        // Eight pixels, B G R X each. Bytes 0..<20 sit in one entry that ends
        // past the page boundary at 0xA000; bytes 20..<32 sit in a second entry.
        var frame: [UInt8] = []
        for index in 0..<8 {
            frame += [UInt8(index * 10 + 1), UInt8(index * 10 + 2), UInt8(index * 10 + 3), 0xEE]
        }
        harness.ram.write(Array(frame[0..<20]), at: 0x9FF0)
        harness.ram.write(Array(frame[20..<32]), at: 0xB000)

        let created = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        #expect(u32(created, 0) == Response.okNoData)

        let attached = harness.sendControl(attachBacking(1, entries: [
            (harness.ram.address(0x9FF0), 20),
            (harness.ram.address(0xB000), 12),
        ]))
        #expect(u32(attached, 0) == Response.okNoData)

        let scanned = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        #expect(u32(scanned, 0) == Response.okNoData)
        #expect(harness.gpu.snapshotRGBA() != nil)

        // Transfer the 2 by 1 rectangle at (0, 1). As the driver sends it, the
        // offset is the rectangle's origin in the backing: row 1, column 0, byte 16.
        let transferred = harness.sendControl(transferToHost(1, rect(0, 1, 2, 1), offset: 16))
        #expect(u32(transferred, 0) == Response.okNoData)

        let flushed = harness.sendControl(flushResource(1, rect(0, 0, 4, 2)))
        #expect(u32(flushed, 0) == Response.okNoData)
        #expect(harness.gpu.frameCount == 1)

        guard let snapshot = harness.gpu.snapshotRGBA() else {
            Issue.record("the snapshot is nil while a scanout is set")
            return
        }
        #expect(snapshot.width == 4)
        #expect(snapshot.height == 2)

        let blank: [UInt8] = [0, 0, 0, 255]
        let expected = blank + blank + blank + blank
            + expectedPixel(4) + expectedPixel(5) + blank + blank
        #expect(snapshot.pixels == expected)
    }

    // MARK: - Flush notification

    @Test("onScanoutFlush runs once per flush of the scanout resource and not for another resource")
    func scanoutFlushNotifies() {
        let harness = GPUHarness()
        let notices = FlushNotices()
        let gpu = harness.gpu
        gpu.onScanoutFlush = { notices.record(frames: gpu.frameCount) }

        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(createResource(2, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))

        _ = harness.sendControl(flushResource(2, rect(0, 0, 4, 2)))
        #expect(notices.count == 0)

        _ = harness.sendControl(flushResource(1, rect(0, 0, 4, 2)))
        #expect(notices.count == 1)

        _ = harness.sendControl(flushResource(1, rect(0, 0, 4, 2)))
        #expect(notices.count == 2)

        // The callback read `frameCount`, which takes the device lock: it ran outside that lock,
        // and the counts it saw match the flushes of the scanout.
        #expect(notices.framesSeen == [1, 2])
    }

    // MARK: - Capture for the display window

    @Test("captureScanout turns a resource in RGB byte order into BGRX")
    func captureScanoutSwapsRGBResource() {
        let harness = GPUHarness()
        // R8G8B8X8 (format 134): memory order R, G, B, X. One pixel, then the second.
        harness.ram.write([0x10, 0x20, 0x30, 0xEE, 0x40, 0x50, 0x60, 0xEE], at: 0x8000)
        _ = harness.sendControl(createResource(1, format: 134, width: 2, height: 1))
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x8000), 8)]))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 2, 1), resource: 1))
        _ = harness.sendControl(transferToHost(1, rect(0, 0, 2, 1), offset: 0))

        let frame = BGRXFrame()
        #expect(harness.gpu.captureScanout(into: frame) == 0...0)
        #expect(bytesOf(frame, count: 8) == [0x30, 0x20, 0x10, 0xFF, 0x60, 0x50, 0x40, 0xFF])
    }

    @Test("hasScanout is true only while scanout 0 shows a resource")
    func hasScanoutFollowsSetScanout() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        #expect(harness.gpu.hasScanout == false)
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        #expect(harness.gpu.hasScanout == true)
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 0))
        #expect(harness.gpu.hasScanout == false)
    }

    @Test("captureScanout copies the scanout as BGRX and reports only the rows a transfer changed")
    func captureScanoutReportsChangedRows() {
        let harness = GPUHarness()
        var first: [UInt8] = []
        for index in 0..<8 {
            let base = UInt8(index * 10)
            first += [base + 1, base + 2, base + 3, 0xEE]
        }
        harness.ram.write(first, at: 0x8000)
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x8000), 32)]))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        _ = harness.sendControl(transferToHost(1, rect(0, 0, 4, 2), offset: 0))

        let frame = BGRXFrame()
        #expect(harness.gpu.captureScanout(into: frame) == 0...1)
        #expect(frame.width == 4)
        #expect(frame.height == 2)
        #expect(bytesOf(frame, count: 32) == first)
        #expect(harness.gpu.captureScanout(into: frame) == nil)

        // The second row changes; the transfer rewrites only that row.
        var second: [UInt8] = []
        for index in 0..<4 {
            let base = UInt8(200 + index)
            second += [base, base + 1, base + 2, 0xEE]
        }
        harness.ram.write(second, at: 0x8000 + 16)
        _ = harness.sendControl(transferToHost(1, rect(0, 1, 4, 1), offset: 16))
        #expect(harness.gpu.captureScanout(into: frame) == 1...1)
        #expect(bytesOf(frame, count: 32) == Array(first[0..<16]) + second)
    }

    @Test("A transfer that fails part way leaves the host copy of the resource untouched")
    func failedTransferLeavesPixelsAlone() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        // Only the first row is backed, so the second row of the transfer cannot be read.
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x8000), 16)]))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        let frame = BGRXFrame()
        #expect(harness.gpu.captureScanout(into: frame) == 0...1)

        harness.ram.write([UInt8](repeating: 0x7A, count: 16), at: 0x8000)
        let response = harness.sendControl(transferToHost(1, rect(0, 0, 4, 2), offset: 0))

        #expect(u32(response, 0) == Response.errorUnspecified)
        #expect(harness.gpu.captureScanout(into: frame) == nil)
    }

    // MARK: - Error replies

    @Test("SET_SCANOUT on an unknown resource is answered with an invalid resource id")
    func setScanoutUnknownResource() {
        let harness = GPUHarness()
        let response = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 99))
        #expect(u32(response, 0) == Response.errorInvalidResource)
        #expect(harness.gpu.snapshotRGBA() == nil)
    }

    @Test("TRANSFER_TO_HOST_2D on an unknown resource is answered with an invalid resource id")
    func transferUnknownResource() {
        let harness = GPUHarness()
        let response = harness.sendControl(transferToHost(99, rect(0, 0, 1, 1), offset: 0))
        #expect(u32(response, 0) == Response.errorInvalidResource)
    }

    @Test("An unknown scanout is answered with an invalid scanout id")
    func unknownScanout() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        let response = harness.sendControl(setScanout(3, rect(0, 0, 4, 2), resource: 1))
        #expect(u32(response, 0) == 0x1202)
    }

    @Test("A backing address outside guest RAM is answered with an error and nothing crashes")
    func backingOutsideRAM() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        let response = harness.sendControl(attachBacking(1, entries: [(0x1000_0000, 32)]))
        #expect(u32(response, 0) == Response.errorUnspecified)
    }

    @Test("A transfer whose backing is too short is answered with an error")
    func transferBackingTooShort() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x9FF0), 8)]))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        // Row 1 starts at byte 16, which the 8 byte backing does not reach.
        let response = harness.sendControl(transferToHost(1, rect(0, 1, 2, 1), offset: 16))
        #expect(u32(response, 0) == Response.errorUnspecified)
    }

    @Test("A resource with an unknown format is answered with an invalid parameter")
    func unknownFormat() {
        let harness = GPUHarness()
        let response = harness.sendControl(createResource(1, format: 99, width: 4, height: 2))
        #expect(u32(response, 0) == Response.errorInvalidParameter)
    }

    @Test("RESOURCE_UNREF removes the resource, and a second unref is an error")
    func unref() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        let first = harness.sendControl(unrefResource(1))
        #expect(u32(first, 0) == Response.okNoData)
        let second = harness.sendControl(unrefResource(1))
        #expect(u32(second, 0) == Response.errorInvalidResource)
    }

    @Test("Detaching the backing of a known resource is answered OK")
    func detachBackingOK() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        let response = harness.sendControl(detachBacking(1))
        #expect(u32(response, 0) == Response.okNoData)
    }

    @Test("An unknown command is answered with an error")
    func unknownCommand() {
        let harness = GPUHarness()
        // GET_CAPSET_INFO, which this device does not offer.
        let response = harness.sendControl(ctrlHeader(0x0108))
        #expect(u32(response, 0) == Response.errorUnspecified)
    }

    // MARK: - Fences

    @Test("A request with the fence flag is answered with the fence and context ids echoed")
    func fenceEcho() {
        let harness = GPUHarness()
        let fence: UInt64 = 0x0123_4567_89AB_CDEF
        let response = harness.sendControl(ctrlHeader(0x0100, flags: 1, fence: fence, context: 7))
        #expect(u32(response, 0) == Response.okDisplayInfo)
        #expect(u32(response, 4) == 1)           // VIRTIO_GPU_FLAG_FENCE
        #expect(u64(response, 8) == fence)
        #expect(u32(response, 16) == 7)
    }

    // MARK: - Cursor queue

    @Test("The cursor queue answers UPDATE_CURSOR and MOVE_CURSOR with OK_NODATA")
    func cursorCommands() {
        let harness = GPUHarness()
        let update = harness.sendCursor(cursorCommand(0x0300))
        #expect(u32(update, 0) == Response.okNoData)
        let move = harness.sendCursor(cursorCommand(0x0301))
        #expect(u32(move, 0) == Response.okNoData)
    }

    // MARK: - Hardware cursor

    @Test("UPDATE_CURSOR stores the resource, hot spot and position, and shows the cursor")
    func updateCursorSetsState() {
        let harness = GPUHarness()
        #expect(harness.gpu.cursorSnapshot() == nil)
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 9, count: 8))

        _ = harness.sendCursor(updateCursor(x: 100, y: 200, resource: 5, hotX: 3, hotY: 4))
        let cursor = harness.gpu.cursorSnapshot()
        #expect(cursor?.resourceID == 5)
        #expect(cursor?.x == 100)
        #expect(cursor?.y == 200)
        #expect(cursor?.hotX == 3)
        #expect(cursor?.hotY == 4)
        #expect(cursor?.width == 2)
        #expect(cursor?.height == 1)
        #expect(cursor?.visible == true)
    }

    @Test("UPDATE_CURSOR with resource 0 hides the cursor")
    func resourceZeroHidesCursor() {
        let harness = GPUHarness()
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 9, count: 8))
        _ = harness.sendCursor(updateCursor(x: 100, y: 200, resource: 5))
        #expect(harness.gpu.cursorSnapshot()?.visible == true)

        let reply = harness.sendCursor(updateCursor(x: 100, y: 200, resource: 0))
        #expect(u32(reply, 0) == Response.okNoData)
        #expect(harness.gpu.cursorSnapshot()?.visible == false)
    }

    @Test("MOVE_CURSOR changes only the position")
    func moveCursorChangesOnlyPosition() {
        let harness = GPUHarness()
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 9, count: 8))
        _ = harness.sendCursor(updateCursor(x: 10, y: 20, resource: 5, hotX: 3, hotY: 4))
        let before = harness.gpu.cursorSnapshot()

        let reply = harness.sendCursor(moveCursor(x: 40, y: 50))
        #expect(u32(reply, 0) == Response.okNoData)
        let after = harness.gpu.cursorSnapshot()
        #expect(after?.x == 40)
        #expect(after?.y == 50)
        #expect(after?.resourceID == before?.resourceID)
        #expect(after?.hotX == 3)
        #expect(after?.hotY == 4)
        #expect(after?.visible == true)
        #expect(after?.generation == before?.generation)
        #expect(after?.pixels == before?.pixels)
    }

    @Test("The cursor image is BGRA, with alpha 255 for X formats and the channels reordered for RGB formats")
    func cursorImageConversion() {
        let cases: [(format: UInt32, memory: [UInt8], expected: [UInt8])] = [
            (1, [10, 20, 30, 40, 50, 60, 70, 80], [10, 20, 30, 40, 50, 60, 70, 80]),       // B8G8R8A8
            (3, [10, 20, 30, 40, 50, 60, 70, 80], [10, 20, 30, 40, 50, 60, 70, 80]),       // A8R8G8B8
            (67, [10, 20, 30, 40, 50, 60, 70, 80], [30, 20, 10, 40, 70, 60, 50, 80]),      // R8G8B8A8
            (2, [10, 20, 30, 0xEE, 50, 60, 70, 0xEE], [10, 20, 30, 255, 50, 60, 70, 255]), // B8G8R8X8
            (134, [10, 20, 30, 0xEE, 50, 60, 70, 0xEE], [30, 20, 10, 255, 70, 60, 50, 255]), // R8G8B8X8
        ]
        for testCase in cases {
            let harness = GPUHarness()
            uploadResource(harness, id: 5, format: testCase.format, width: 2, height: 1, pixels: testCase.memory)
            _ = harness.sendCursor(updateCursor(x: 0, y: 0, resource: 5))
            #expect(harness.gpu.cursorSnapshot()?.pixels == testCase.expected, "format \(testCase.format)")
        }
    }

    @Test("A transfer to the cursor resource refreshes its image and bumps the generation")
    func transferRefreshesCursorImage() {
        let harness = GPUHarness()
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 0, count: 8))
        _ = harness.sendCursor(updateCursor(x: 0, y: 0, resource: 5))
        let before = harness.gpu.cursorSnapshot()

        // The guest writes new pixels, then transfers them: the update may have
        // arrived first, so the image must follow the transfer.
        harness.ram.write([1, 2, 3, 4, 5, 6, 7, 8], at: 0x8000)
        _ = harness.sendControl(transferToHost(5, rect(0, 0, 2, 1), offset: 0))
        let after = harness.gpu.cursorSnapshot()
        #expect(after?.pixels == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(after?.generation == (before?.generation ?? 0) + 1)

        // A transfer to another resource leaves the cursor alone.
        uploadResource(harness, id: 6, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 0, count: 8))
        #expect(harness.gpu.cursorSnapshot()?.generation == after?.generation)
    }

    @Test("onCursorChange fires once per change, after the lock is released, and the callback can read the cursor")
    func cursorChangeNotifies() {
        let harness = GPUHarness()
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 0, count: 8))
        let gpu = harness.gpu
        let notices = FlushNotices()
        gpu.onCursorChange = { notices.record(frames: gpu.cursorSnapshot()?.x ?? -1) }

        _ = harness.sendCursor(updateCursor(x: 10, y: 20, resource: 5))   // shows: change 1
        _ = harness.sendCursor(moveCursor(x: 10, y: 20))                  // same place: no change
        _ = harness.sendCursor(moveCursor(x: 30, y: 40))                  // change 2
        uploadResource(harness, id: 5, format: 1, width: 2, height: 1, pixels: [UInt8](repeating: 7, count: 8))
        _ = harness.sendCursor(updateCursor(x: 30, y: 40, resource: 0))   // hides: change 4 (the transfer was change 3)

        #expect(notices.count == 4)
        #expect(notices.framesSeen == [10, 30, 30, 30])
    }

    @Test("onCursorChange is not fired by a control command that touches no cursor")
    func unrelatedCommandDoesNotNotify() {
        let harness = GPUHarness()
        let notices = FlushNotices()
        harness.gpu.onCursorChange = { notices.record(frames: 0) }
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        #expect(notices.count == 0)
    }

    // MARK: - Configuration space

    @Test("num_scanouts is one and num_capsets is zero")
    func configCounts() {
        let harness = GPUHarness()
        #expect(harness.gpu.readConfig(offset: 8, size: 4) == 1)
        #expect(harness.gpu.readConfig(offset: 12, size: 4) == 0)
    }

    @Test("Writing events_clear clears the bits in events_read")
    func eventsClear() {
        let harness = GPUHarness()
        harness.gpu.raiseEvent(1)   // VIRTIO_GPU_EVENT_DISPLAY
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 1)
        harness.gpu.writeConfig(offset: 4, size: 4, value: 1)
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 0)
    }

    // MARK: - Warm reset

    @Test("reset() drops the resources, and the snapshot becomes nil")
    func resetDropsState() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        #expect(harness.gpu.snapshotRGBA() != nil)

        harness.gpu.reset()

        #expect(harness.gpu.snapshotRGBA() == nil)
        let response = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        #expect(u32(response, 0) == Response.errorInvalidResource)
    }

    // MARK: - Scanout content

    @Test("hasScanoutContent becomes true only after a transfer to the scanout resource")
    func scanoutContentTracksTransfers() {
        let harness = GPUHarness()
        let backing: [UInt8] = Array(repeating: 0x7F, count: 32)
        harness.ram.write(backing, at: 0x9000)
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(createResource(2, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x9000), 32)]))
        _ = harness.sendControl(attachBacking(2, entries: [(harness.ram.address(0x9000), 32)]))

        // SET_SCANOUT alone is not content: the scanout still shows ramfb.
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        #expect(harness.gpu.hasScanoutContent == false)

        // A transfer to another resource does not count.
        _ = harness.sendControl(transferToHost(2, rect(0, 0, 4, 2), offset: 0))
        #expect(harness.gpu.hasScanoutContent == false)

        // A transfer to the scanout resource does.
        _ = harness.sendControl(transferToHost(1, rect(0, 0, 4, 2), offset: 0))
        #expect(harness.gpu.hasScanoutContent == true)

        // A new SET_SCANOUT starts from no content again.
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 2))
        #expect(harness.gpu.hasScanoutContent == false)
        _ = harness.sendControl(transferToHost(2, rect(0, 0, 4, 2), offset: 0))
        #expect(harness.gpu.hasScanoutContent == true)

        // SET_SCANOUT with resource 0 disables the scanout and clears the flag.
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 0))
        #expect(harness.gpu.hasScanoutContent == false)
    }

    @Test("A failed transfer to the scanout resource does not set hasScanoutContent")
    func failedTransferKeepsFlagClear() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))

        // No backing is attached, so the transfer cannot gather its pixels.
        let response = harness.sendControl(transferToHost(1, rect(0, 0, 4, 2), offset: 0))
        #expect(u32(response, 0) == Response.errorUnspecified)
        #expect(harness.gpu.hasScanoutContent == false)
    }

    @Test("reset() clears hasScanoutContent")
    func resetClearsScanoutContent() {
        let harness = GPUHarness()
        harness.ram.write(Array(repeating: 0x7F, count: 32), at: 0x9000)
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(attachBacking(1, entries: [(harness.ram.address(0x9000), 32)]))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        _ = harness.sendControl(transferToHost(1, rect(0, 0, 4, 2), offset: 0))
        #expect(harness.gpu.hasScanoutContent == true)

        harness.gpu.reset()
        #expect(harness.gpu.hasScanoutContent == false)
    }

    // MARK: - PCI identity

    @Test("The virtio-gpu function reports the display class and the GPU subsystem in config space")
    func pciIdentity() {
        let ram = GPURAM()
        let bridge = PCIHostBridge(
            ecamBase: 0x3F00_0000,
            busCount: 16,
            mmioWindow: 0x1000_0000..<0x3F00_0000,
            spiForSlotPin: { _, _ in 3 },
            raiseSPI: { _, _ in }
        )
        let gpu = try! VirtioGPU(width: 1920, height: 1080, memory: ram.memory)
        bridge.attach(VirtioPCIDevice(backend: gpu, memory: ram.memory), slot: 4)

        #expect(configRead(bridge, slot: 4, register: 0x00, size: 2) == 0x1AF4)
        #expect(configRead(bridge, slot: 4, register: 0x02, size: 2) == 0x1050)
        // Revision 1, then the class code: base class 0x03 (display), subclass 0x80 (other).
        #expect(configRead(bridge, slot: 4, register: 0x08, size: 4) == 0x03_80_00_01)
        // The subsystem keeps the transport's 0x1100: edk2 binds the GPU only with it
        // (run with 0x0010 got no commands at all).
        #expect(configRead(bridge, slot: 4, register: 0x2C, size: 4) == 0x1100_1AF4)
    }

    @Test("A virtio-blk function keeps the mass storage class and its subsystem")
    func blockIdentityUnchanged() {
        let ram = GPURAM()
        let bridge = PCIHostBridge(
            ecamBase: 0x3F00_0000,
            busCount: 16,
            mmioWindow: 0x1000_0000..<0x3F00_0000,
            spiForSlotPin: { _, _ in 3 },
            raiseSPI: { _, _ in }
        )
        bridge.attach(VirtioPCIDevice(backend: IdentityOnlyBlockBackend(), memory: ram.memory), slot: 1)

        #expect(configRead(bridge, slot: 1, register: 0x08, size: 4) == 0x01_80_00_01)
        #expect(configRead(bridge, slot: 1, register: 0x2C, size: 4) == 0x1100_1AF4)
    }
}

/// `VIRTIO_GPU_CMD_GET_CAPSET_INFO`: index and padding after the header (virtio 1.2, 5.7.6.8).
private func getCapsetInfo(_ index: UInt32, flags: UInt32 = 0, fence: UInt64 = 0, context: UInt32 = 0) -> [UInt8] {
    ctrlHeader(0x0108, flags: flags, fence: fence, context: context) + le32(index) + le32(0)
}

/// `VIRTIO_GPU_CMD_GET_CAPSET`: capset id and version after the header.
private func getCapset(_ id: UInt32, version: UInt32) -> [UInt8] {
    ctrlHeader(0x0109) + le32(id) + le32(version)
}

@Suite("VirtioGPU 3D")
struct VirtioGPU3DTests {
    // MARK: - Features and configuration

    @Test("A 2D device offers no feature bits and reports no capsets")
    func twoDimensionalFeatures() {
        let harness = GPUHarness()
        #expect(harness.gpu.deviceFeatures == 0)
        #expect(harness.gpu.readConfig(offset: 12, size: 4) == 0)
    }

    @Test("A 3D device offers VIRGL, RESOURCE_BLOB and CONTEXT_INIT and nothing else")
    func threeDimensionalFeatures() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        // VIRTIO_GPU_F_VIRGL (0), VIRTIO_GPU_F_RESOURCE_BLOB (3), VIRTIO_GPU_F_CONTEXT_INIT (4).
        #expect(harness.gpu.deviceFeatures == (1 << 0) | (1 << 3) | (1 << 4))
        #expect(harness.gpu.readConfig(offset: 12, size: 4) == 1)
    }

    // MARK: - GET_CAPSET_INFO

    @Test("GET_CAPSET_INFO index 0 reports Neptune: id 7, max version 0, max size 60")
    func capsetInfoNeptune() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let response = harness.sendControl(getCapsetInfo(0), responseLength: 40)
        #expect(u32(response, 0) == Response.okCapsetInfo)
        #expect(u32(response, 24) == 7)
        #expect(u32(response, 28) == 0)
        #expect(u32(response, 32) == 60)
        #expect(u32(response, 36) == 0)
    }

    @Test("GET_CAPSET_INFO for an index at or past the count is answered with an invalid parameter")
    func capsetInfoOutOfRange() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let response = harness.sendControl(getCapsetInfo(1), responseLength: 40)
        #expect(u32(response, 0) == Response.errorInvalidParameter)
    }

    @Test("A GET_CAPSET_INFO with the fence flag echoes the fence and the context")
    func capsetInfoFenceEcho() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let fence: UInt64 = 0x0102_0304_0506_0708
        let response = harness.sendControl(getCapsetInfo(0, flags: 1, fence: fence, context: 9), responseLength: 40)
        #expect(u32(response, 0) == Response.okCapsetInfo)
        #expect(u32(response, 4) == 1)           // VIRTIO_GPU_FLAG_FENCE
        #expect(u64(response, 8) == fence)
        #expect(u32(response, 16) == 9)
    }

    @Test("A GET_CAPSET_INFO shorter than 32 bytes is answered with an error")
    func capsetInfoShortRequest() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let response = harness.sendControl(ctrlHeader(0x0108) + le32(0), responseLength: 40)
        #expect(u32(response, 0) == Response.errorUnspecified)
    }

    // MARK: - GET_CAPSET

    @Test("GET_CAPSET for Neptune version 0 returns 60 bytes, the first word 2 and the rest zero")
    func capsetNeptune() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let response = harness.sendControl(getCapset(7, version: 0), responseLength: 24 + 60)
        #expect(u32(response, 0) == Response.okCapset)
        #expect(Array(response[24..<84]) == [2, 0, 0, 0] + [UInt8](repeating: 0, count: 56))
    }

    @Test("GET_CAPSET for an unknown id or a version above the max is answered with an invalid parameter")
    func capsetRejected() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let unknownID = harness.sendControl(getCapset(8, version: 0), responseLength: 84)
        #expect(u32(unknownID, 0) == Response.errorInvalidParameter)
        let versionTooHigh = harness.sendControl(getCapset(7, version: 1), responseLength: 84)
        #expect(u32(versionTooHigh, 0) == Response.errorInvalidParameter)
    }

    @Test("A GET_CAPSET reply into a buffer shorter than the data is cut to the buffer")
    func capsetShortBuffer() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        let response = harness.sendControl(getCapset(7, version: 0), responseLength: 30)
        #expect(u32(response, 0) == Response.okCapset)
        #expect(u32(response, 24) == 2)
    }

    @Test("A 2D device answers GET_CAPSET_INFO and GET_CAPSET with an error, as before")
    func capsetsAbsentWithout3D() {
        let harness = GPUHarness()
        #expect(u32(harness.sendControl(getCapsetInfo(0), responseLength: 40), 0) == Response.errorUnspecified)
        #expect(u32(harness.sendControl(getCapset(7, version: 0), responseLength: 84), 0) == Response.errorUnspecified)
    }
}

@Suite("VirtioGPU host visible memory")
struct VirtioGPUHostVisibleTests {
    private static let eightGiB: UInt64 = 8 << 30

    @Test("A 3D device declares region 1 of the configured host visible size, 8 GiB by default")
    func threeDDeclaresRegion() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        #expect(harness.gpu.sharedMemoryRegions == [VirtioSharedMemoryRegion(id: 1, size: Self.eightGiB)])
        #expect(GPU3DConfiguration.neptuneOnly.hostVisibleSize == Self.eightGiB)

        let sized = GPU3DConfiguration(capsets: GPU3DConfiguration.neptuneOnly.capsets, hostVisibleSize: 1 << 30)
        let small = GPUHarness(threeD: sized)
        #expect(small.gpu.sharedMemoryRegions == [VirtioSharedMemoryRegion(id: 1, size: 1 << 30)])
    }

    @Test("A 2D device declares no shared memory")
    func twoDDeclaresNothing() {
        let harness = GPUHarness()
        #expect(harness.gpu.sharedMemoryRegions.isEmpty)
    }

    @Test("The base of the host visible region is recorded as the transport reports it")
    func baseIsRecorded() {
        let harness = GPUHarness(threeD: .neptuneOnly)
        #expect(harness.gpu.hostVisibleBaseAddress == nil)

        harness.gpu.sharedMemoryBaseChanged(id: 1, base: 0x8_0000_0000)
        #expect(harness.gpu.hostVisibleBaseAddress == 0x8_0000_0000)

        harness.gpu.sharedMemoryBaseChanged(id: 1, base: nil)
        #expect(harness.gpu.hostVisibleBaseAddress == nil)
    }
}

/// Counts the configuration-change interrupts the device raises.
private final class ConfigInterruptCounter {
    var count = 0
}

/// Host-side window size requests: the reported size, the event and the interrupt.
struct VirtioGPUDisplaySizeTests {
    /// Reads the size GET_DISPLAY_INFO reports for scanout 0.
    private func reportedSize(_ harness: GPUHarness) -> (width: UInt32, height: UInt32) {
        let response = harness.sendControl(ctrlHeader(0x0100), responseLength: 408)
        return (u32(response, 32), u32(response, 36))
    }

    @Test("requestDisplaySize changes the size GET_DISPLAY_INFO reports for scanout 0")
    func requestChangesDisplayInfo() {
        let harness = GPUHarness(width: 1920, height: 1080)
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        let response = harness.sendControl(ctrlHeader(0x0100), responseLength: 408)
        #expect(u32(response, 32) == 1280)
        #expect(u32(response, 36) == 720)
        #expect(u32(response, 40) == 1)
    }

    @Test("A size change sets VIRTIO_GPU_EVENT_DISPLAY in events_read")
    func requestSetsDisplayEvent() {
        let harness = GPUHarness()
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 0)
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 1)
    }

    @Test("A size change raises the configuration interrupt exactly once")
    func requestRaisesInterruptOnce() {
        let harness = GPUHarness()
        let counter = ConfigInterruptCounter()
        harness.gpu.connectConfigurationSignal { counter.count += 1 }
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        #expect(counter.count == 1)
    }

    @Test("A request for the size already reported is a no-op, and so is a repeat of a change")
    func sameSizeIsNoOp() {
        let harness = GPUHarness(width: 1920, height: 1080)
        let counter = ConfigInterruptCounter()
        harness.gpu.connectConfigurationSignal { counter.count += 1 }

        harness.gpu.requestDisplaySize(width: 1920, height: 1080)
        #expect(counter.count == 0)
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 0)

        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        #expect(counter.count == 1)
    }

    @Test("Sizes are clamped to 640 by 480 at least and 8192 by 8192 at most")
    func clamps() {
        let harness = GPUHarness()
        harness.gpu.requestDisplaySize(width: 100, height: 100)
        let small = reportedSize(harness)
        #expect(small.width == 640)
        #expect(small.height == 480)

        harness.gpu.requestDisplaySize(width: 20000, height: 20000)
        let large = reportedSize(harness)
        #expect(large.width == 8192)
        #expect(large.height == 8192)
    }

    @Test("Width is rounded down to a multiple of 8 and height to a multiple of 2")
    func rounds() {
        let harness = GPUHarness()
        harness.gpu.requestDisplaySize(width: 1001, height: 555)
        let size = reportedSize(harness)
        #expect(size.width == 1000)
        #expect(size.height == 554)
    }

    @Test("events_clear clears the display event and the reported size stays")
    func clearAfterRequest() {
        let harness = GPUHarness()
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        harness.gpu.writeConfig(offset: 4, size: 4, value: 1)
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 0)
        let size = reportedSize(harness)
        #expect(size.width == 1280)
        #expect(size.height == 720)
    }

    @Test("A size change works on a 3D device too")
    func threeDimensional() {
        let harness = GPUHarness(width: 1920, height: 1080, threeD: GPU3DConfiguration.neptuneOnly)
        let counter = ConfigInterruptCounter()
        harness.gpu.connectConfigurationSignal { counter.count += 1 }
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        let size = reportedSize(harness)
        #expect(size.width == 1280)
        #expect(size.height == 720)
        #expect(harness.gpu.readConfig(offset: 0, size: 4) == 1)
        #expect(counter.count == 1)
    }

    @Test("A size change leaves the guest's scanout as it was")
    func scanoutUntouched() {
        let harness = GPUHarness()
        _ = harness.sendControl(createResource(1, format: formatB8G8R8X8, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rect(0, 0, 4, 2), resource: 1))
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        #expect(harness.gpu.hasScanout == true)
    }

    @Test("reset() keeps the size the window asked for")
    func resetKeepsRequestedSize() {
        let harness = GPUHarness()
        harness.gpu.requestDisplaySize(width: 1280, height: 720)
        harness.gpu.reset()
        let size = reportedSize(harness)
        #expect(size.width == 1280)
        #expect(size.height == 720)
    }
}
