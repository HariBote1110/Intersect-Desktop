import Foundation
import Testing

@testable import SecantCore

/// A `GPU3DBackend` that records every call. Return codes are set per method name
/// (`returnCodes["submit3D"] = -22`); fences retire only when a test schedules them, and
/// `poll()` delivers the scheduled retirements on the calling thread (the GPU thread).
final class FakeGPU3DBackend: GPU3DBackend, @unchecked Sendable {
    enum Call: Equatable {
        case createContext(id: UInt32, capsetID: UInt32, name: String)
        case destroyContext(UInt32)
        case attachResource(context: UInt32, resource: UInt32)
        case detachResource(context: UInt32, resource: UInt32)
        case createResource3D(GPUResourceCreate3D)
        case createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32)
        case unrefResource(UInt32)
        case attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec])
        case detachBacking(UInt32)
        case transferToHost3D(GPUTransfer3D)
        case transferFromHost3D(GPUTransfer3D)
        case submit3D(context: UInt32, commands: [UInt8])
        case createBlob(GPUBlobCreate, iovecs: [GPUHostIOVec])
        case mapBlob(UInt32)
        case unmapBlob(UInt32)
        case createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64)
        case readPixels(resourceID: UInt32, width: UInt32, height: UInt32, stride: Int)
        case scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?)
        case releaseScanoutTexture(UInt32)
    }

    /// The pixel `readPixels` writes: blue, green, red, alpha.
    static let pixel: [UInt8] = [0x10, 0x20, 0x30, 0xFF]

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var codes: [String: Int32] = [:]
    private var scheduled: [(context: UInt32?, ringIndex: UInt8, fenceID: UInt64)] = []
    private var retiredHandler: ((UInt32?, UInt8, UInt64) -> Void)?
    private var polls = 0
    private var blobPointer: UnsafeMutableRawPointer?

    var capsetList: [GPUCapset] = []
    var capsetPayloads: [UInt32: [UInt8]] = [:]
    /// Runs on the GPU thread before `submit3D` / `transferToHost3D` record their call; a test
    /// blocks here to hold the renderer inside one call.
    var beforeSubmit: (() -> Void)?
    var beforeTransferToHost: (() -> Void)?

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var pollCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return polls
    }

    func setReturnCode(_ code: Int32, for method: String) {
        lock.lock()
        codes[method] = code
        lock.unlock()
    }

    /// Makes the next `poll()` retire the fence on this timeline.
    func scheduleRetirement(context: UInt32?, ringIndex: UInt8 = 0, fenceID: UInt64) {
        lock.lock()
        scheduled.append((context: context, ringIndex: ringIndex, fenceID: fenceID))
        lock.unlock()
    }

    private func record(_ call: Call, method: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(call)
        return codes[method] ?? 0
    }

    // MARK: GPU3DBackend

    var capsets: [GPUCapset] { capsetList }

    func capsetData(id: UInt32, version: UInt32) -> [UInt8]? {
        capsetPayloads[id]
    }

    func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32 {
        record(.createContext(id: id, capsetID: capsetID, name: name), method: "createContext")
    }

    func destroyContext(id: UInt32) {
        _ = record(.destroyContext(id), method: "destroyContext")
    }

    func attachResource(context: UInt32, resource: UInt32) {
        _ = record(.attachResource(context: context, resource: resource), method: "attachResource")
    }

    func detachResource(context: UInt32, resource: UInt32) {
        _ = record(.detachResource(context: context, resource: resource), method: "detachResource")
    }

    func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32 {
        record(.createResource3D(arguments), method: "createResource3D")
    }

    func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 {
        record(.createResource2D(resourceID: resourceID, format: format, width: width, height: height),
               method: "createResource2D")
    }

    func unrefResource(_ resourceID: UInt32) {
        _ = record(.unrefResource(resourceID), method: "unrefResource")
    }

    func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32 {
        record(.attachBacking(resourceID: resourceID, iovecs: iovecs), method: "attachBacking")
    }

    func detachBacking(resourceID: UInt32) {
        _ = record(.detachBacking(resourceID), method: "detachBacking")
    }

    func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32 {
        beforeTransferToHost?()
        return record(.transferToHost3D(arguments), method: "transferToHost3D")
    }

    func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32 {
        record(.transferFromHost3D(arguments), method: "transferFromHost3D")
    }

    private var mutableSubmitCount = 0

    var mutableSubmitCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return mutableSubmitCount
    }

    func submit3D(context: UInt32, commands: UnsafeRawBufferPointer) -> Int32 {
        beforeSubmit?()
        return record(.submit3D(context: context, commands: Array(commands)), method: "submit3D")
    }

    func submit3D(context: UInt32, commands: UnsafeMutableRawBufferPointer) -> Int32 {
        lock.lock()
        mutableSubmitCount += 1
        lock.unlock()
        return submit3D(context: context, commands: UnsafeRawBufferPointer(commands))
    }

    func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32 {
        record(.createBlob(arguments, iovecs: iovecs), method: "createBlob")
    }

    func mapBlob(resourceID: UInt32) -> GPUBlobMapping? {
        lock.lock()
        let code = codes["mapBlob"] ?? 0
        recorded.append(.mapBlob(resourceID))
        let pointer = blobPointer
        lock.unlock()
        guard code == 0, let pointer else { return nil }
        return GPUBlobMapping(pointer: pointer, size: blobMappingSize, mapInfo: blobMapInfo)
    }

    /// The size `mapBlob` reports for the mapping (default 64 KiB).
    var blobMappingSize: UInt64 = 0x1_0000
    /// The map info `mapBlob` reports (default CACHED, 0x01). 0 is a blob with no cache mode.
    var blobMapInfo: UInt32 = 0x01

    /// Sets the pointer `mapBlob` returns.
    func setBlobPointer(_ pointer: UnsafeMutableRawPointer?) {
        lock.lock()
        blobPointer = pointer
        lock.unlock()
    }

    func unmapBlob(resourceID: UInt32) -> Int32 {
        record(.unmapBlob(resourceID), method: "unmapBlob")
    }

    func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32 {
        record(.createFence(context: context, ringIndex: ringIndex, fenceID: fenceID), method: "createFence")
    }

    /// The descriptor `fenceDescriptor` returns per context; a context not listed has none (-1).
    var descriptors: [UInt32: Int32] = [:]

    func fenceDescriptor(context: UInt32?) -> Int32 {
        guard let context else { return -1 }
        lock.lock()
        defer { lock.unlock() }
        return descriptors[context] ?? -1
    }

    func poll() {
        lock.lock()
        polls += 1
        let due = scheduled
        scheduled.removeAll()
        let handler = retiredHandler
        lock.unlock()
        for retirement in due {
            handler?(retirement.context, retirement.ringIndex, retirement.fenceID)
        }
    }

    var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return retiredHandler
        }
        set {
            lock.lock()
            retiredHandler = newValue
            lock.unlock()
        }
    }

    func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                    stride: Int, destination: UnsafeMutableRawPointer) -> Bool {
        lock.lock()
        recorded.append(.readPixels(resourceID: resourceID, width: width, height: height, stride: stride))
        let code = codes["readPixels"] ?? 0
        lock.unlock()
        guard code == 0 else { return false }
        for row in 0..<Int(height) {
            for column in 0..<Int(width) {
                let offset = row * stride + column * 4
                for (index, byte) in Self.pixel.enumerated() {
                    destination.storeBytes(of: byte, toByteOffset: offset + index, as: UInt8.self)
                }
            }
        }
        return true
    }

    /// The texture the fake hands out for a scanout resource, or nil when it cannot share one.
    /// nil (the default) keeps the device's behaviour as it was before the scanout textures.
    var scanoutTextureObject: AnyObject?

    func scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?) -> AnyObject? {
        _ = record(.scanoutTexture(resourceID: resourceID, layout: layout), method: "scanoutTexture")
        return scanoutTextureObject
    }

    func releaseScanoutTexture(resourceID: UInt32) {
        _ = record(.releaseScanoutTexture(resourceID), method: "releaseScanoutTexture")
    }
}

// MARK: - Harness

/// A 3D device with a fake backend, its control and cursor queues in guest RAM.
private final class GPU3DHarness {
    let ram = GPURAM()
    let control: GPUQueue
    let cursor: GPUQueue
    let backend: FakeGPU3DBackend?
    let gpu: VirtioGPU
    private var scratch = 0x1_0000

    init(backend: FakeGPU3DBackend? = FakeGPU3DBackend(),
         capsets: [GPUCapset] = GPU3DConfiguration.neptuneOnly.capsets,
         makeBackend: (@Sendable () throws -> any GPU3DBackend)? = nil,
         blobMapGranule: UInt64 = BlobMapGranule.sixteenKiB) {
        control = GPUQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        cursor = GPUQueue(ram: ram, descriptorOffset: 0x4000, availableOffset: 0x5000, usedOffset: 0x6000)
        self.backend = backend
        // The fake factories never throw; a test that expects a throw builds VirtioGPU itself.
        gpu = try! VirtioGPU(
            width: 1920,
            height: 1080,
            memory: ram.memory,
            threeD: GPU3DConfiguration(capsets: capsets, backend: backend, makeBackend: makeBackend,
                                       blobMapGranule: blobMapGranule)
        )
    }

    /// Hands out a fresh, zeroed guest buffer in the scratch area.
    func allocate(_ count: Int) -> Int {
        let offset = scratch
        scratch += (max(count, 1) + 63) & ~63
        return offset
    }

    /// Queues one controlq request without waiting. Returns the guest offset of its reply.
    func post(_ request: [UInt8], responseLength: Int = 24) -> Int {
        let requestAt = allocate(request.count)
        let responseAt = allocate(responseLength)
        ram.write(request, at: requestAt)
        control.submit([
            VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: ram.address(responseAt), length: UInt32(responseLength), deviceWritable: true),
        ])
        _ = gpu.processQueue(index: 0, queue: control.queue)
        return responseAt
    }

    /// The reply bytes at a guest offset returned by `post`.
    func response(at offset: Int, count: Int) -> [UInt8] {
        ram.read(at: offset, count: count)
    }

    /// Sends one controlq request, waits for the GPU thread and returns the reply bytes.
    func sendControl(_ request: [UInt8], responseLength: Int = 24) -> [UInt8] {
        let responseAt = post(request, responseLength: responseLength)
        gpu.drainGPUThread()
        return response(at: responseAt, count: responseLength)
    }

    /// Sends one controlq request whose device-readable part is split over several descriptors,
    /// waits for the GPU thread and returns the reply bytes.
    func sendControlChain(_ parts: [[UInt8]], responseLength: Int = 24) -> [UInt8] {
        let responseAt = allocate(responseLength)
        var buffers: [VirtQueueBuffer] = parts.map { part in
            let at = allocate(part.count)
            ram.write(part, at: at)
            return VirtQueueBuffer(address: ram.address(at), length: UInt32(part.count), deviceWritable: false)
        }
        buffers.append(VirtQueueBuffer(address: ram.address(responseAt), length: UInt32(responseLength),
                                       deviceWritable: true))
        control.submit(buffers)
        _ = gpu.processQueue(index: 0, queue: control.queue)
        gpu.drainGPUThread()
        return response(at: responseAt, count: responseLength)
    }
}

// MARK: - Request builders (little endian, virtio 1.2 section 5.7.6)

private func w32(_ value: UInt32) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

private func w64(_ value: UInt64) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

/// `virtio_gpu_ctrl_hdr`.
private func header(_ type: UInt32, flags: UInt32 = 0, fence: UInt64 = 0, context: UInt32 = 0, ring: UInt8 = 0) -> [UInt8] {
    w32(type) + w32(flags) + w64(fence) + w32(context) + [ring, 0, 0, 0]
}

private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
}

private func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
}

private func replyType(_ bytes: [UInt8]) -> UInt32 {
    word(bytes, 0)
}

private func ctxCreate(context: UInt32, contextInit: UInt32, name: String) -> [UInt8] {
    let nameBytes = Array(name.utf8)
    var debug = nameBytes + [UInt8](repeating: 0, count: 64 - nameBytes.count)
    debug = Array(debug.prefix(64))
    return header(0x0200, context: context) + w32(UInt32(nameBytes.count)) + w32(contextInit) + debug
}

private func ctxDestroy(context: UInt32) -> [UInt8] {
    header(0x0201, context: context)
}

private func ctxResource(_ type: UInt32, context: UInt32, resource: UInt32) -> [UInt8] {
    header(type, context: context) + w32(resource) + w32(0)
}

private func createResource3D(_ id: UInt32, format: UInt32, width: UInt32, height: UInt32) -> [UInt8] {
    header(0x0204) + w32(id) + w32(2) + w32(format) + w32(0x2) + w32(width) + w32(height)
        + w32(1) + w32(1) + w32(0) + w32(0) + w32(0) + w32(0)
}

private func transfer3D(_ type: UInt32, context: UInt32, box: [UInt32], offset: UInt64,
                        resource: UInt32, level: UInt32, stride: UInt32, layerStride: UInt32) -> [UInt8] {
    header(type, context: context) + box.flatMap { w32($0) } + w64(offset) + w32(resource)
        + w32(level) + w32(stride) + w32(layerStride)
}

private func submit3D(context: UInt32, size: UInt32, commands: [UInt8]) -> [UInt8] {
    header(0x0207, context: context) + w32(size) + w32(0) + commands
}

private func createResource2D(_ id: UInt32, format: UInt32, width: UInt32, height: UInt32) -> [UInt8] {
    header(0x0101) + w32(id) + w32(format) + w32(width) + w32(height)
}

private func rectangle(_ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32) -> [UInt8] {
    w32(x) + w32(y) + w32(width) + w32(height)
}

private func transferToHost2D(_ id: UInt32, _ area: [UInt8], offset: UInt64) -> [UInt8] {
    header(0x0105) + area + w64(offset) + w32(id) + w32(0)
}

private func attachBacking(_ id: UInt32, entries: [(address: UInt64, length: UInt32)]) -> [UInt8] {
    var bytes = header(0x0106) + w32(id) + w32(UInt32(entries.count))
    for entry in entries {
        bytes += w64(entry.address) + w32(entry.length) + w32(0)
    }
    return bytes
}

private func flush(_ id: UInt32, _ area: [UInt8]) -> [UInt8] {
    header(0x0104) + area + w32(id) + w32(0)
}

private func setScanout(_ scanout: UInt32, _ area: [UInt8], resource: UInt32) -> [UInt8] {
    header(0x0103) + area + w32(scanout) + w32(resource)
}

private func getCapsetInfo(_ index: UInt32) -> [UInt8] {
    header(0x0108) + w32(index) + w32(0)
}

private func getCapset(_ id: UInt32, version: UInt32) -> [UInt8] {
    header(0x0109) + w32(id) + w32(version)
}

// MARK: - Contexts and 3D resources

@Suite("VirtioGPU3D contexts and resources")
struct VirtioGPU3DContextTests {
    @Test("CTX_CREATE passes the context, the capset in the low byte of context_init and the debug name")
    func contextCreate() {
        let harness = GPU3DHarness()
        let reply = harness.sendControl(ctxCreate(context: 5, contextInit: 0x0104, name: "abcd"))
        #expect(replyType(reply) == 0x1100)
        #expect(harness.backend?.calls == [.createContext(id: 5, capsetID: 4, name: "abcd")])
    }

    @Test("A context the backend refuses is answered with an unspecified error")
    func contextCreateRefused() {
        let harness = GPU3DHarness()
        harness.backend?.setReturnCode(-22, for: "createContext")
        #expect(replyType(harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))) == 0x1200)
    }

    @Test("CTX_CREATE with context id 0 is an invalid parameter and the backend is not called")
    func contextCreateZero() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(ctxCreate(context: 0, contextInit: 0, name: "x"))) == 0x1205)
        #expect(harness.backend?.calls == [])
    }

    @Test("CTX_DESTROY calls destroyContext and answers OK")
    func contextDestroy() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(ctxDestroy(context: 5))) == 0x1100)
        #expect(harness.backend?.calls == [.destroyContext(5)])
    }

    @Test("CTX_ATTACH_RESOURCE of a known resource calls the backend; of an unknown one it is an invalid resource")
    func contextAttach() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))
        #expect(replyType(harness.sendControl(ctxResource(0x0202, context: 5, resource: 7))) == 0x1100)
        #expect(replyType(harness.sendControl(ctxResource(0x0202, context: 5, resource: 9))) == 0x1203)
        #expect(harness.backend?.calls.contains(.attachResource(context: 5, resource: 7)) == true)
        #expect(harness.backend?.calls.contains(.attachResource(context: 5, resource: 9)) == false)
    }

    @Test("CTX_DETACH_RESOURCE calls detachResource for a known resource")
    func contextDetach() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))
        #expect(replyType(harness.sendControl(ctxResource(0x0203, context: 5, resource: 7))) == 0x1100)
        #expect(harness.backend?.calls.contains(.detachResource(context: 5, resource: 7)) == true)
    }

    @Test("RESOURCE_CREATE_3D passes every field to the backend; a second create of the same id is an error")
    func resourceCreate3D() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(createResource3D(7, format: 67, width: 64, height: 32))) == 0x1100)
        let expected = GPUResourceCreate3D(resourceID: 7, target: 2, format: 67, bind: 2,
                                           width: 64, height: 32, depth: 1, arraySize: 1,
                                           lastLevel: 0, samples: 0, flags: 0)
        #expect(harness.backend?.calls == [.createResource3D(expected)])
        #expect(replyType(harness.sendControl(createResource3D(7, format: 67, width: 64, height: 32))) == 0x1200)
    }

    @Test("RESOURCE_CREATE_3D with resource id 0 is an invalid resource")
    func resourceCreate3DZero() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(createResource3D(0, format: 1, width: 4, height: 4))) == 0x1203)
        #expect(harness.backend?.calls == [])
    }

    @Test("TRANSFER_TO_HOST_3D and TRANSFER_FROM_HOST_3D pass the box, offset, level, stride and layer stride")
    func transfers3D() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))
        let box: [UInt32] = [1, 2, 0, 3, 2, 1]
        let to = transfer3D(0x0205, context: 5, box: box, offset: 0x40, resource: 7, level: 1, stride: 16, layerStride: 64)
        #expect(replyType(harness.sendControl(to)) == 0x1100)
        let from = transfer3D(0x0206, context: 5, box: box, offset: 0x80, resource: 7, level: 0, stride: 8, layerStride: 0)
        #expect(replyType(harness.sendControl(from)) == 0x1100)
        let boxValue = GPUBox(x: 1, y: 2, z: 0, width: 3, height: 2, depth: 1)
        #expect(harness.backend?.calls.contains(.transferToHost3D(GPUTransfer3D(
            context: 5, resourceID: 7, box: boxValue, offset: 0x40, level: 1, stride: 16, layerStride: 64))) == true)
        #expect(harness.backend?.calls.contains(.transferFromHost3D(GPUTransfer3D(
            context: 5, resourceID: 7, box: boxValue, offset: 0x80, level: 0, stride: 8, layerStride: 0))) == true)
    }

    @Test("SUBMIT_3D hands the command buffer to submit3D")
    func submit() {
        let harness = GPU3DHarness()
        let commands: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 8, commands: commands))) == 0x1100)
        #expect(harness.backend?.calls == [.submit3D(context: 5, commands: commands)])
    }

    @Test("SUBMIT_3D passes the exact command bytes when the request is split over several descriptors")
    func submitSplitChain() {
        let harness = GPU3DHarness()
        let commands: [UInt8] = (0..<24).map { UInt8($0 + 1) }
        let request = submit3D(context: 5, size: 24, commands: commands)
        let parts = [Array(request[0..<10]), Array(request[10..<40]), Array(request[40...])]
        #expect(replyType(harness.sendControlChain(parts)) == 0x1100)
        #expect(harness.backend?.calls == [.submit3D(context: 5, commands: commands)])
    }

    @Test("SUBMIT_3D passes only the declared size when the request carries bytes past it")
    func submitIgnoresTrailingBytes() {
        let harness = GPU3DHarness()
        let commands: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let request = submit3D(context: 5, size: 8, commands: commands) + [99, 98, 97, 96]
        #expect(replyType(harness.sendControl(request)) == 0x1100)
        #expect(harness.backend?.calls == [.submit3D(context: 5, commands: commands)])
    }

    @Test("the request scratch keeps its storage from one control request to the next")
    func requestScratchReusesStorage() {
        let harness = GPU3DHarness()
        let commands: [UInt8] = [UInt8](repeating: 7, count: 256)
        _ = harness.sendControl(submit3D(context: 5, size: 256, commands: commands))
        let capacity = harness.gpu.requestScratchCapacity
        #expect(capacity >= 256 + 32)
        for _ in 0..<200 {
            _ = harness.sendControl(submit3D(context: 5, size: 256, commands: commands))
        }
        #expect(harness.gpu.requestScratchCapacity == capacity)
    }

    @Test("SUBMIT_3D with a size past the request is an invalid parameter")
    func submitTooLong() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 16, commands: [1, 2, 3, 4]))) == 0x1205)
        #expect(harness.backend?.calls == [])
    }

    @Test("SUBMIT_3D of a size that is not a multiple of 4 is an error without a backend call")
    func submitUnaligned() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 6, commands: [1, 2, 3, 4, 5, 6]))) == 0x1200)
        #expect(harness.backend?.calls == [])
    }

    @Test("A backend failure in SUBMIT_3D is answered with an unspecified error")
    func submitRefused() {
        let harness = GPU3DHarness()
        harness.backend?.setReturnCode(-14, for: "submit3D")
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 4, commands: [1, 2, 3, 4]))) == 0x1200)
    }

    @Test("3D commands on a 3D device without a backend are answered with an error and reach nothing")
    func threeDWithoutBackend() {
        let harness = GPU3DHarness(backend: nil)
        #expect(replyType(harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))) == 0x1200)
        #expect(replyType(harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))) == 0x1200)
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 4, commands: [1, 2, 3, 4]))) == 0x1200)
    }
}

// MARK: - 2D commands through the backend

@Suite("VirtioGPU3D 2D commands through the backend")
struct VirtioGPU3D2DTests {
    @Test("RESOURCE_CREATE_2D reaches createResource2D; a refused create leaves no resource behind")
    func create2D() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(createResource2D(3, format: 1, width: 4, height: 2))) == 0x1100)
        #expect(harness.backend?.calls == [.createResource2D(resourceID: 3, format: 1, width: 4, height: 2)])

        harness.backend?.setReturnCode(-12, for: "createResource2D")
        #expect(replyType(harness.sendControl(createResource2D(4, format: 1, width: 4, height: 2))) == 0x1200)
        #expect(replyType(harness.sendControl(header(0x0102) + w32(4) + w32(0))) == 0x1203)
    }

    @Test("ATTACH_BACKING passes the guest ranges to the backend as host iovecs; DETACH_BACKING reaches the backend")
    func backing() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource2D(3, format: 1, width: 4, height: 2))
        let first = harness.allocate(64)
        let second = harness.allocate(32)
        let request = attachBacking(3, entries: [
            (address: harness.ram.address(first), length: 32),
            (address: harness.ram.address(second), length: 16),
        ])
        #expect(replyType(harness.sendControl(request)) == 0x1100)
        let iovecs = [
            GPUHostIOVec(base: harness.ram.pointer.advanced(by: first), length: 32),
            GPUHostIOVec(base: harness.ram.pointer.advanced(by: second), length: 16),
        ]
        #expect(harness.backend?.calls.last == .attachBacking(resourceID: 3, iovecs: iovecs))

        #expect(replyType(harness.sendControl(header(0x0107) + w32(3) + w32(0))) == 0x1100)
        #expect(harness.backend?.calls.last == .detachBacking(3))
    }

    @Test("TRANSFER_TO_HOST_2D is a 3D transfer of the rectangle with the resource's stride")
    func transfer2D() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource2D(3, format: 1, width: 8, height: 4))
        let area = rectangle(2, 1, 3, 2)
        #expect(replyType(harness.sendControl(transferToHost2D(3, area, offset: 0x44))) == 0x1100)
        let expected = GPUTransfer3D(context: 0, resourceID: 3,
                                     box: GPUBox(x: 2, y: 1, z: 0, width: 3, height: 2, depth: 1),
                                     offset: 0x44, level: 0, stride: 32, layerStride: 0)
        #expect(harness.backend?.calls.last == .transferToHost3D(expected))
    }

    @Test("RESOURCE_UNREF reaches unrefResource")
    func unref() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource2D(3, format: 1, width: 4, height: 2))
        #expect(replyType(harness.sendControl(header(0x0102) + w32(3) + w32(0))) == 0x1100)
        #expect(harness.backend?.calls.last == .unrefResource(3))
    }

    @Test("A flush of the scanout resource reads its pixels through the backend into the snapshot")
    func flushReadsPixels() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        let area = rectangle(0, 0, 4, 2)
        #expect(replyType(harness.sendControl(flush(3, area))) == 0x1100)
        #expect(harness.backend?.calls.last == .readPixels(resourceID: 3, width: 4, height: 2, stride: 16))

        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255])
    }

    @Test("A flush of a resource that is not the scanout does not read pixels")
    func flushOfOtherResource() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.sendControl(createResource2D(5, format: 2, width: 4, height: 2))
        _ = harness.sendControl(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(replyType(harness.sendControl(flush(5, rectangle(0, 0, 4, 2)))) == 0x1100)
        #expect(harness.backend?.calls.contains(.readPixels(resourceID: 5, width: 4, height: 2, stride: 16)) == false)
    }
}

// MARK: - Capsets from the backend

@Suite("VirtioGPU3D capsets from the backend")
struct VirtioGPU3DCapsetTests {
    private static let venus = GPUCapset(id: 4, maxVersion: 0, data: [9, 8, 7, 6])

    @Test("GET_CAPSET_INFO reports the backend's capsets and num_capsets counts them")
    func capsetInfoFromBackend() {
        let backend = FakeGPU3DBackend()
        backend.capsetList = [Self.venus]
        let harness = GPU3DHarness(backend: backend, capsets: [Self.venus])
        #expect(harness.gpu.readConfig(offset: 12, size: 4) == 1)

        let reply = harness.sendControl(getCapsetInfo(0), responseLength: 40)
        #expect(replyType(reply) == 0x1102)
        #expect(word(reply, 24) == 4)
        #expect(word(reply, 28) == 0)
        #expect(word(reply, 32) == 4)
    }

    @Test("GET_CAPSET returns the backend's data, and an unknown id is an invalid parameter")
    func capsetFromBackend() {
        let backend = FakeGPU3DBackend()
        backend.capsetList = [Self.venus]
        backend.capsetPayloads = [4: [9, 8, 7, 6]]
        let harness = GPU3DHarness(backend: backend, capsets: [Self.venus])

        let reply = harness.sendControl(getCapset(4, version: 0), responseLength: 28)
        #expect(replyType(reply) == 0x1103)
        #expect(Array(reply[24..<28]) == [9, 8, 7, 6])
        #expect(replyType(harness.sendControl(getCapset(9, version: 0))) == 0x1205)
    }
}

/// The renderer is made on the GPU thread, before the device serves anything.
@Suite("VirtioGPU3D renderer made on the GPU thread")
struct VirtioGPU3DMakeBackendTests {
    private static let venus = GPUCapset(id: 4, maxVersion: 0, data: [9, 8, 7, 6])

    /// The name of the thread each factory call ran on.
    private final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String?] = []

        func record() {
            lock.lock()
            names.append(Thread.current.name)
            lock.unlock()
        }

        var all: [String?] {
            lock.lock()
            defer { lock.unlock() }
            return names
        }
    }

    private struct RendererRefused: Error, Equatable {}

    @Test("makeBackend runs once on the GPU thread, and its capsets are the ones GET_CAPSET_INFO serves")
    func makeBackendOnGPUThread() {
        let log = ThreadLog()
        let made = FakeGPU3DBackend()
        made.capsetList = [Self.venus]
        let harness = GPU3DHarness(backend: nil, capsets: [Self.venus]) {
            log.record()
            return made
        }

        #expect(log.all == ["secant.virtio-gpu.3d"])
        #expect(harness.gpu.readConfig(offset: 12, size: 4) == 1)
        let reply = harness.sendControl(getCapsetInfo(0), responseLength: 40)
        #expect(replyType(reply) == 0x1102)
        #expect(word(reply, 24) == 4)
        #expect(log.all.count == 1)
    }

    @Test("a makeBackend that throws fails device creation with that error")
    func makeBackendThrows() {
        #expect(throws: RendererRefused()) {
            _ = try VirtioGPU(
                width: 1920,
                height: 1080,
                memory: GPURAM().memory,
                threeD: GPU3DConfiguration(capsets: [Self.venus], makeBackend: { throw RendererRefused() })
            )
        }
    }

    @Test("the summary counts the 3D commands the GPU thread serves")
    func summaryCountsGPUThreadCommands() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))
        _ = harness.sendControl(ctxCreate(context: 6, contextInit: 0, name: "y"))
        #expect(harness.gpu.summary().contains("commands [CTX_CREATE=2]"))
    }

    @Test("the summary keeps the command counts and the reset count after the guest resets the device")
    func summarySurvivesReset() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))
        harness.gpu.reset()
        harness.gpu.drainGPUThread()
        let summary = harness.gpu.summary()
        #expect(summary.contains("commands [CTX_CREATE=1]"))
        #expect(summary.contains("1 reset(s)"))
    }

    @Test("the command trace writes one line per 3D command with its arguments and reply")
    func commandTraceLinesCarryArguments() {
        let harness = GPU3DHarness()
        let lines = LineBox()
        harness.gpu.commandTrace = GPUCommandTrace(sink: { lines.add($0) })
        _ = harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "dwm"))
        _ = harness.sendControl(createResource3D(9, format: 2, width: 64, height: 32))
        harness.gpu.drainGPUThread()
        let written = lines.all
        #expect(written.contains { $0.hasPrefix("gpu3d: CTX_CREATE ctx=5 ") && $0.contains("name=dwm") && $0.hasSuffix("-> OK_NODATA") })
        #expect(written.contains { $0.contains("RESOURCE_CREATE_3D ctx=0 res=9 ") && $0.contains("format=2") && $0.contains("64x32") })
    }
}

/// Counts the used-ring signals the GPU thread sends, and records blob map hooks.
private final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [Int] = []
    private var blobEvents: [(offset: UInt64, mapped: Bool, pointer: UnsafeMutableRawPointer?)] = []

    func signal(_ queue: Int) {
        lock.lock()
        signals.append(queue)
        lock.unlock()
    }

    func blob(offset: UInt64, mapping: GPUBlobMapping?) {
        lock.lock()
        blobEvents.append((offset: offset, mapped: mapping != nil, pointer: mapping?.pointer))
        lock.unlock()
    }

    var signalCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return signals.count
    }

    var blobs: [(offset: UInt64, mapped: Bool, pointer: UnsafeMutableRawPointer?)] {
        lock.lock()
        defer { lock.unlock() }
        return blobEvents
    }
}

// MARK: - Fences and the GPU thread

@Suite("VirtioGPU3D fences and GPU thread")
struct VirtioGPU3DFenceTests {
    private let commands: [UInt8] = [1, 2, 3, 4]

    @Test("An unfenced SUBMIT_3D is answered at once and creates no fence")
    func unfencedImmediate() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(submit3D(context: 5, size: 4, commands: commands))) == 0x1100)
        #expect(harness.backend?.calls.contains(where: {
            if case .createFence = $0 { return true }
            return false
        }) == false)
    }

    @Test("A fenced SUBMIT_3D is answered only after the backend retires its fence, with the fence echoed")
    func fencedWaitsForRetirement() {
        let harness = GPU3DHarness()
        let at = harness.post(header(0x0207, flags: 1, fence: 42, context: 5) + w32(4) + w32(0) + commands)
        harness.gpu.drainGPUThread()
        #expect(harness.response(at: at, count: 24) == [UInt8](repeating: 0, count: 24))
        #expect(harness.backend?.calls.last == .createFence(context: nil, ringIndex: 0, fenceID: 42))

        harness.backend?.scheduleRetirement(context: nil, fenceID: 42)
        harness.gpu.drainGPUThread()
        let reply = harness.response(at: at, count: 24)
        #expect(replyType(reply) == 0x1100)
        #expect(word(reply, 4) == 1)
        #expect(u64(reply, 8) == 42)
        #expect(word(reply, 16) == 5)
    }

    @Test("A ring fence is on its context's timeline: a global retirement does not complete it")
    func ringTimeline() {
        let harness = GPU3DHarness()
        let request = header(0x0207, flags: 3, fence: 7, context: 5, ring: 2) + w32(4) + w32(0) + commands
        let at = harness.post(request)
        harness.backend?.scheduleRetirement(context: nil, ringIndex: 0, fenceID: 7)
        harness.gpu.drainGPUThread()
        #expect(replyType(harness.response(at: at, count: 24)) == 0)

        harness.backend?.scheduleRetirement(context: 5, ringIndex: 2, fenceID: 7)
        harness.gpu.drainGPUThread()
        let reply = harness.response(at: at, count: 24)
        #expect(replyType(reply) == 0x1100)
        #expect(word(reply, 4) == 3)
        #expect(reply[20] == 2)
        #expect(harness.backend?.calls.contains(.createFence(context: 5, ringIndex: 2, fenceID: 7)) == true)
    }

    @Test("A retirement completes the replies up to its fence id, in submission order, and keeps the rest")
    func orderedCompletion() {
        let harness = GPU3DHarness()
        let first = harness.post(header(0x0207, flags: 1, fence: 1, context: 5) + w32(4) + w32(0) + commands)
        let second = harness.post(header(0x0207, flags: 1, fence: 2, context: 5) + w32(4) + w32(0) + commands)
        let third = harness.post(header(0x0207, flags: 1, fence: 3, context: 5) + w32(4) + w32(0) + commands)
        harness.gpu.drainGPUThread()
        harness.backend?.scheduleRetirement(context: nil, fenceID: 2)
        harness.gpu.drainGPUThread()

        #expect(u64(harness.response(at: first, count: 24), 8) == 1)
        #expect(u64(harness.response(at: second, count: 24), 8) == 2)
        #expect(harness.response(at: third, count: 24) == [UInt8](repeating: 0, count: 24))

        harness.backend?.scheduleRetirement(context: nil, fenceID: 3)
        harness.gpu.drainGPUThread()
        #expect(u64(harness.response(at: third, count: 24), 8) == 3)
    }

    @Test("A fenced command that the backend refuses is answered at once with the error")
    func failedFencedCommand() {
        let harness = GPU3DHarness()
        harness.backend?.setReturnCode(-14, for: "submit3D")
        let reply = harness.sendControl(header(0x0207, flags: 1, fence: 9, context: 5) + w32(4) + w32(0) + commands)
        #expect(replyType(reply) == 0x1200)
        #expect(u64(reply, 8) == 9)
        #expect(harness.backend?.calls.contains(where: {
            if case .createFence = $0 { return true }
            return false
        }) == false)
    }

    @Test("A refused fence creation is answered with an unspecified error")
    func refusedFence() {
        let harness = GPU3DHarness()
        harness.backend?.setReturnCode(-12, for: "createFence")
        let reply = harness.sendControl(header(0x0207, flags: 1, fence: 9, context: 5) + w32(4) + w32(0) + commands)
        #expect(replyType(reply) == 0x1200)
    }

    @Test("The GPU thread polls the backend while a fence is pending, and the transport hears of each used batch")
    func pollsAndSignals() {
        let harness = GPU3DHarness()
        let log = SignalLog()
        harness.gpu.connectUsedRingSignal { log.signal($0) }
        let before = harness.backend?.pollCount ?? 0
        _ = harness.post(header(0x0207, flags: 1, fence: 1, context: 5) + w32(4) + w32(0) + commands)
        harness.gpu.drainGPUThread()
        #expect((harness.backend?.pollCount ?? 0) > before)
        #expect(log.signalCount == 0)

        _ = harness.post(ctxDestroy(context: 5))
        harness.gpu.drainGPUThread()
        #expect(log.signalCount == 1)
    }

    @Test("stop() joins the GPU thread: requests after it are not served, and a second stop returns")
    func stopJoins() {
        let harness = GPU3DHarness()
        harness.gpu.stop()
        harness.gpu.stop()
        let at = harness.post(ctxCreate(context: 5, contextInit: 0, name: "x"))
        harness.gpu.drainGPUThread()
        #expect(harness.response(at: at, count: 24) == [UInt8](repeating: 0, count: 24))
        #expect(harness.backend?.calls == [])
    }

    @Test("reset() releases the backend's contexts and resources on the GPU thread")
    func resetReleases() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))
        _ = harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))
        harness.gpu.reset()
        harness.gpu.drainGPUThread()
        let calls = harness.backend?.calls ?? []
        #expect(calls.contains(.destroyContext(5)))
        #expect(calls.contains(.unrefResource(7)))
    }
}

// MARK: - Blob resources and the scanout blob

@Suite("VirtioGPU3D blobs and scanout blob")
struct VirtioGPU3DBlobTests {
    private func blobCreate(context: UInt32 = 5, resource: UInt32, memory: UInt32, flags: UInt32 = 0,
                            blobID: UInt64 = 0, size: UInt64, entries: [(address: UInt64, length: UInt32)] = []) -> [UInt8] {
        var bytes = header(0x010c, context: context) + w32(resource) + w32(memory) + w32(flags)
            + w32(UInt32(entries.count)) + w64(blobID) + w64(size)
        for entry in entries {
            bytes += w64(entry.address) + w32(entry.length) + w32(0)
        }
        return bytes
    }

    private func mapBlob(resource: UInt32, offset: UInt64) -> [UInt8] {
        header(0x0208, context: 5) + w32(resource) + w32(0) + w64(offset)
    }

    private func unmapBlob(resource: UInt32) -> [UInt8] {
        header(0x0209, context: 5) + w32(resource) + w32(0)
    }

    @Test("A guest blob passes its entries to the backend as host iovecs")
    func guestBlob() {
        let harness = GPU3DHarness()
        let at = harness.allocate(128)
        let request = blobCreate(resource: 11, memory: 1, blobID: 3, size: 128,
                                 entries: [(address: harness.ram.address(at), length: 128)])
        #expect(replyType(harness.sendControl(request)) == 0x1100)
        // The blob belongs to the command's context (here 5, the helper's default).
        let expected = GPUBlobCreate(context: 5, resourceID: 11, blobMemory: 1, blobFlags: 0, blobID: 3, size: 128)
        #expect(harness.backend?.calls.last == .createBlob(expected, iovecs: [
            GPUHostIOVec(base: harness.ram.pointer.advanced(by: at), length: 128),
        ]))
    }

    @Test("A host blob passes no iovecs")
    func hostBlob() {
        let harness = GPU3DHarness()
        #expect(replyType(harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))) == 0x1100)
        #expect(harness.backend?.calls.last == .createBlob(
            GPUBlobCreate(context: 5, resourceID: 11, blobMemory: 2, blobFlags: 0, blobID: 0, size: 4096), iovecs: []))
    }

    @Test("A guest blob entry outside guest RAM is answered with an error and the backend is not called")
    func blobOutsideRAM() {
        let harness = GPU3DHarness()
        let request = blobCreate(resource: 11, memory: 1, size: 64, entries: [(address: 0x10, length: 64)])
        #expect(replyType(harness.sendControl(request)) == 0x1200)
        #expect(harness.backend?.calls == [])
    }

    @Test("RESOURCE_MAP_BLOB replies OK_MAP_INFO with the map info and calls the hook with the offset")
    func mapReplies() {
        let harness = GPU3DHarness()
        let log = SignalLog()
        harness.gpu.blobMapped = { offset, mapping in log.blob(offset: offset, mapping: mapping) }
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))

        let reply = harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)
        #expect(replyType(reply) == 0x1105)
        #expect(word(reply, 24) == 0x01)
        #expect(log.blobs.count == 1)
        #expect(log.blobs.first?.offset == 0x10000)
        #expect(log.blobs.first?.mapped == true)
        #expect(log.blobs.first?.pointer == harness.ram.pointer.advanced(by: pointer))
    }

    @Test("A map beyond the host visible region is refused without a backend call")
    func mapOutsideRegion() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        let region: UInt64 = 8 << 30
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: region))) == 0x1205)
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: region - 0x8000))) == 0x1205)
        #expect(harness.backend?.calls.contains(.mapBlob(11)) == false)
    }

    @Test("RESOURCE_UNMAP_BLOB calls unmapBlob and the hook with nil")
    func unmapCallsHook() {
        let harness = GPU3DHarness()
        let log = SignalLog()
        harness.gpu.blobMapped = { offset, mapping in log.blob(offset: offset, mapping: mapping) }
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)

        #expect(replyType(harness.sendControl(unmapBlob(resource: 11))) == 0x1100)
        #expect(harness.backend?.calls.last == .unmapBlob(11))
        #expect(log.blobs.last?.offset == 0x10000)
        #expect(log.blobs.last?.mapped == false)
    }

    @Test("RESOURCE_MAP_BLOB at an offset that is not 16 KiB aligned is refused without a backend call")
    func mapUnalignedOffset() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x1000))) == 0x1200)
        #expect(harness.backend?.calls.contains(.mapBlob(11)) == false)
    }

    @Test("With a 4 KiB granule a map at 0x1_0020_1000 (4 KiB aligned only) replies OK_MAP_INFO")
    func mapAtFourKiBGranule() {
        let harness = GPU3DHarness(blobMapGranule: BlobMapGranule.fourKiB)
        let log = SignalLog()
        harness.gpu.blobMapped = { offset, mapping in log.blob(offset: offset, mapping: mapping) }
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x20_1000))

        let reply = harness.sendControl(mapBlob(resource: 11, offset: 0x1_0020_1000), responseLength: 32)
        #expect(replyType(reply) == 0x1105)
        #expect(log.blobs.first?.offset == 0x1_0020_1000)
        #expect(log.blobs.first?.mapped == true)
    }

    @Test("With a 16 KiB granule a map at 0x1_0020_1000 is refused without a backend call")
    func mapAtFourKiBOffsetRefusedAtSixteenKiB() {
        let harness = GPU3DHarness(blobMapGranule: BlobMapGranule.sixteenKiB)
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x20_1000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x1_0020_1000))) == 0x1200)
        #expect(harness.backend?.calls.contains(.mapBlob(11)) == false)
    }

    @Test("With a 4 KiB granule a map at an offset that is not 4 KiB aligned is refused")
    func mapUnalignedAtFourKiBGranule() {
        let harness = GPU3DHarness(blobMapGranule: BlobMapGranule.fourKiB)
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x800))) == 0x1200)
        #expect(harness.backend?.calls.contains(.mapBlob(11)) == false)
    }

    @Test("A map that overlaps an existing mapping is refused with invalid parameter")
    func mapOverlap() {
        let harness = GPU3DHarness()
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(blobCreate(resource: 12, memory: 2, size: 0x1_0000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)) == 0x1105)
        #expect(replyType(harness.sendControl(mapBlob(resource: 12, offset: 0x18000))) == 0x1205)
        #expect(harness.backend?.calls.contains(.mapBlob(12)) == false)
        #expect(replyType(harness.sendControl(mapBlob(resource: 12, offset: 0x20000), responseLength: 32)) == 0x1105)
    }

    @Test("Moving the host visible region unmaps each mapping, then maps it again at the new base")
    func baseMoveRemaps() {
        let harness = GPU3DHarness()
        let log = SignalLog()
        harness.gpu.blobMapped = { offset, mapping in log.blob(offset: offset, mapping: mapping) }
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        harness.gpu.sharedMemoryBaseChanged(id: 1, base: 0x80_0000_0000)
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)
        let before = log.blobs.count
        harness.gpu.sharedMemoryBaseChanged(id: 1, base: 0x90_0000_0000)
        let moved = Array(log.blobs.dropFirst(before))
        #expect(moved.map(\.mapped) == [false, true])
        #expect(moved.map(\.offset) == [0x10000, 0x10000])
        harness.gpu.sharedMemoryBaseChanged(id: 1, base: nil)
        #expect(log.blobs.last?.mapped == false)
    }

    @Test("A device reset unmaps every mapping through the hook and the backend")
    func resetUnmapsMappings() {
        let harness = GPU3DHarness()
        let log = SignalLog()
        harness.gpu.blobMapped = { offset, mapping in log.blob(offset: offset, mapping: mapping) }
        let pointer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: pointer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)
        harness.gpu.reset()
        harness.gpu.drainGPUThread()
        #expect(log.blobs.last?.offset == 0x10000)
        #expect(log.blobs.last?.mapped == false)
        #expect(harness.backend?.calls.contains(.unmapBlob(11)) == true)
    }

    /// `SET_SCANOUT_BLOB` (96 bytes) for scanout 0: the shown area is the whole frame, plane 0
    /// has `stride` and `offset`, and the frame is `width` × `height`.
    private func setScanoutBlob(resource: UInt32, width: UInt32, height: UInt32, format: UInt32 = 1,
                                stride: UInt32, offset: UInt32 = 0) -> [UInt8] {
        header(0x010d) + rectangle(0, 0, width, height) + w32(0) + w32(resource) + w32(width) + w32(height)
            + w32(format) + w32(0) + w32(stride) + [UInt8](repeating: 0, count: 12)
            + w32(offset) + [UInt8](repeating: 0, count: 12)
    }

    /// The `BLOB_SCANOUT` trace lines of a run (the commands themselves are logged as `SET_SCANOUT_BLOB`).
    private func blobScanoutLines(_ lines: LineBox) -> [String] {
        lines.all.filter {
            $0.hasPrefix("gpu3d: BLOB_SCANOUT") && !$0.hasPrefix("gpu3d: BLOB_SCANOUT head ")
                && !$0.hasPrefix("gpu3d: BLOB_SCANOUT frame ")
        }
    }

    private func isReadPixels(_ call: FakeGPU3DBackend.Call) -> Bool {
        if case .readPixels = call { return true }
        return false
    }

    @Test("SET_SCANOUT_BLOB sets the scanout, and a flush copies its frame from the host pointer")
    func scanoutBlobFlush() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write([0x10, 0x20, 0x30, 0xFF] + [0x10, 0x20, 0x30, 0xFF]
                          + [0x10, 0x20, 0x30, 0xFF] + [0x10, 0x20, 0x30, 0xFF]
                          + [UInt8](repeating: 0, count: 16), at: buffer)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        let area = rectangle(0, 0, 4, 2)
        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16))) == 0x1100)
        #expect(harness.gpu.hasScanout)

        #expect(replyType(harness.sendControl(flush(11, area))) == 0x1100)
        #expect(harness.backend?.calls.contains(where: isReadPixels) == false)
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255])
    }

    @Test("A blob frame copies width x height pixels with the plane's stride and offset")
    func blobFrameUsesStrideAndOffset() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(128)
        // 8 bytes of junk, then three rows of four pixels, each row followed by 16 bytes of junk.
        harness.ram.write([UInt8](repeating: 0xEE, count: 8), at: buffer)
        for row in 0..<3 {
            var pixels: [UInt8] = []
            for column in 0..<4 {
                pixels += [0x40, 0x20, UInt8(row * 0x10 + column), 0xFF]
            }
            harness.ram.write(pixels, at: buffer + 8 + row * 32)
            harness.ram.write([UInt8](repeating: 0xEE, count: 16), at: buffer + 8 + row * 32 + 16)
        }
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 4, height: 3, stride: 32, offset: 8))) == 0x1100)
        #expect(replyType(harness.sendControl(flush(11, rectangle(0, 0, 4, 3)))) == 0x1100)

        var expected: [UInt8] = []
        for row in 0..<3 {
            for column in 0..<4 {
                expected += [UInt8(row * 0x10 + column), 0x20, 0x40, 255]
            }
        }
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.height == 3)
        #expect(snapshot?.pixels == expected)
    }

    /// Writes a 4 × 3 blob frame (stride 32, offset 0) whose pixel (row, column) is
    /// `[0x40, row × 4 + column, generation, 0xFF]` in BGRA; each row's bytes after its four
    /// pixels hold 0xEE, which no frame ever reads.
    private func writeBlobFrame(_ harness: GPU3DHarness, at buffer: Int, generation: UInt8) {
        for row in 0..<3 {
            var bytes: [UInt8] = []
            for column in 0..<4 {
                bytes += [generation, UInt8(row * 4 + column), 0x40, 0xFF]
            }
            bytes += [UInt8](repeating: 0xEE, count: 16)
            harness.ram.write(bytes, at: buffer + row * 32)
        }
    }

    /// The RGBA frame that `writeBlobFrame` gives, with the pixels of `generation` where `inside` holds.
    private func expectedBlobFrame(_ generation: (Int, Int) -> UInt8) -> [UInt8] {
        var expected: [UInt8] = []
        for row in 0..<3 {
            for column in 0..<4 {
                expected += [0x40, UInt8(row * 4 + column), generation(row, column), 255]
            }
        }
        return expected
    }

    @Test("the first flush after SET_SCANOUT_BLOB copies the whole frame; later flushes copy only their rectangle")
    func blobFlushCopiesRectangle() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(128)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        writeBlobFrame(harness, at: buffer, generation: 0x11)
        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 4, height: 3, stride: 32))) == 0x1100)

        // The guest changes the whole blob, but the first flush names only one pixel: it copies all of it.
        writeBlobFrame(harness, at: buffer, generation: 0x22)
        #expect(replyType(harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))) == 0x1100)
        #expect(harness.gpu.snapshotRGBA()?.pixels == expectedBlobFrame { _, _ in 0x22 })

        // A later flush of row 1, columns 1 and 2 copies only those pixels; the rest keeps its pixels.
        writeBlobFrame(harness, at: buffer, generation: 0x33)
        #expect(replyType(harness.sendControl(flush(11, rectangle(1, 1, 2, 1)))) == 0x1100)
        #expect(harness.gpu.snapshotRGBA()?.pixels == expectedBlobFrame { row, column in
            row == 1 && (column == 1 || column == 2) ? 0x33 : 0x22
        })
    }

    @Test("a flush copies only its rectangle from the host pointer, so the rest of the frame keeps its earlier pixels")
    func dirtyRectangleCopiesNothingElse() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(128)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        writeBlobFrame(harness, at: buffer, generation: 0x11)
        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 4, height: 3, stride: 32))) == 0x1100)
        #expect(replyType(harness.sendControl(flush(11, rectangle(0, 0, 4, 3)))) == 0x1100)

        // Only the bottom-right 2 x 2 rectangle is flushed; everything outside it changes in the blob only.
        writeBlobFrame(harness, at: buffer, generation: 0x44)
        #expect(replyType(harness.sendControl(flush(11, rectangle(2, 1, 2, 2)))) == 0x1100)
        #expect(harness.gpu.snapshotRGBA()?.pixels == expectedBlobFrame { row, column in
            row >= 1 && column >= 2 ? 0x44 : 0x11
        })
    }

    @Test("Blob frames convert the scanout's format like the 2D path: BGRA-ordered formats and RGBA-ordered formats")
    func blobFrameFormats() {
        let bgraOrdered: [UInt32] = [1, 2, 3, 4]
        let rgbaOrdered: [UInt32] = [67, 68, 121, 134]
        for format in bgraOrdered + rgbaOrdered {
            let harness = GPU3DHarness()
            let buffer = harness.allocate(4)
            harness.ram.write([0x40, 0x20, 0x10, 0xFF], at: buffer)
            _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
            harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
            _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, format: format, stride: 4))
            _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
            let expected: [UInt8] = bgraOrdered.contains(format) ? [0x10, 0x20, 0x40, 255] : [0x40, 0x20, 0x10, 255]
            #expect(harness.gpu.snapshotRGBA()?.pixels == expected, "format \(format)")
        }
    }

    @Test("A guest-mapped blob is read through the guest's mapping, and mapBlob is not called again")
    func guestMappedBlobIsReadThroughGuestMapping() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(16)
        harness.ram.write([0x40, 0x20, 0x10, 0xFF], at: buffer)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)) == 0x1105)

        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))) == 0x1100)
        #expect(replyType(harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))) == 0x1100)
        #expect(harness.gpu.snapshotRGBA()?.pixels == [0x10, 0x20, 0x40, 255])
        #expect(harness.backend?.calls.filter { $0 == .mapBlob(11) }.count == 1)
    }

    @Test("A host-mapped blob is mapped once for all flushes, and unmapped before its resource is unreferenced")
    func hostMappedBlobIsMappedOnceAndUnmappedOnUnref() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(16)
        harness.ram.write([0x40, 0x20, 0x10, 0xFF], at: buffer)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        #expect(harness.backend?.calls.filter { $0 == .mapBlob(11) }.count == 1)
        #expect(harness.gpu.snapshotRGBA()?.pixels == [0x10, 0x20, 0x40, 255])

        #expect(replyType(harness.sendControl(header(0x0102) + w32(11) + w32(0))) == 0x1100)
        #expect(harness.backend?.calls.suffix(2) == [.unmapBlob(11), .unrefResource(11)])
    }

    @Test("A guest map of a host-mapped blob reuses that mapping instead of calling mapBlob again")
    func guestMapReusesHostMapping() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        #expect(harness.backend?.calls.filter { $0 == .mapBlob(11) }.count == 1)

        let reply = harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)
        #expect(replyType(reply) == 0x1105)
        #expect(harness.backend?.calls.filter { $0 == .mapBlob(11) }.count == 1)
        #expect(replyType(harness.sendControl(unmapBlob(resource: 11))) == 0x1100)
        #expect(harness.backend?.calls.last == .unmapBlob(11))
    }

    @Test("A blob without a cache mode is refused for a guest map, and its mapping stays for the scanout")
    func noCacheModeMappingStaysForScanout() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(16)
        harness.ram.write([0x40, 0x20, 0x10, 0xFF], at: buffer)
        harness.backend?.blobMapInfo = 0
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        #expect(replyType(harness.sendControl(mapBlob(resource: 11, offset: 0x10000), responseLength: 32)) == 0x1200)
        #expect(harness.gpu.blobMapping(11) == nil)

        #expect(replyType(harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))) == 0x1100)
        #expect(replyType(harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))) == 0x1100)
        #expect(harness.gpu.snapshotRGBA()?.pixels == [0x10, 0x20, 0x40, 255])
        #expect(harness.backend?.calls.filter { $0 == .mapBlob(11) }.count == 1)
        #expect(harness.backend?.calls.contains(.unmapBlob(11)) == false)
    }

    @Test("A blob frame that runs past the mapping keeps the previous frame")
    func outOfBoundsKeepsPreviousFrame() {
        let harness = GPU3DHarness()
        let buffer = harness.allocate(16)
        harness.ram.write([0x40, 0x20, 0x10, 0xFF, 0x40, 0x20, 0x11, 0xFF], at: buffer)
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 2, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 2)))
        let good: [UInt8] = [0x10, 0x20, 0x40, 255, 0x11, 0x20, 0x40, 255]
        #expect(harness.gpu.snapshotRGBA()?.pixels == good)

        // The second row starts 128 KiB in, past the 64 KiB mapping: the copy is refused.
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 2, stride: 0x2_0000))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 2)))
        #expect(harness.gpu.snapshotRGBA()?.pixels == good)
        #expect(harness.gpu.hasScanoutContent == false)
    }

    @Test("The trace logs the first 32 bytes of a blob scanout's mapping once, with the pointer")
    func blobScanoutHeadIsLoggedOnce() {
        let harness = GPU3DHarness()
        let lines = LineBox()
        harness.gpu.commandTrace = GPUCommandTrace(sink: { lines.add($0) })
        let buffer = harness.allocate(16)
        harness.ram.write([0x40, 0x20, 0x10, 0xFF, 0x01, 0x02], at: buffer)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        let heads = lines.all.filter { $0.hasPrefix("gpu3d: BLOB_SCANOUT head ") }
        #expect(heads.count == 1)
        #expect(heads.first?.contains("bytes=40 20 10 ff 01 02 00 ") == true)
        #expect(heads.first?.contains("res=11 ptr=") == true)
    }

    @Test("Each blob scanout flush hashes the copied frame: changes are logged, unchanged flushes counted")
    func blobScanoutFrameHashes() {
        let harness = GPU3DHarness()
        let lines = LineBox()
        harness.gpu.commandTrace = GPUCommandTrace(sink: { lines.add($0) })
        let buffer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        harness.ram.write([1, 2, 3, 4], at: buffer)
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 1, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))
        harness.ram.write([5, 6, 7, 8], at: buffer)
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 1)))

        let frames = lines.all.filter { $0.hasPrefix("gpu3d: BLOB_SCANOUT frame res=11") }
        #expect(frames.count == 4)
        #expect(frames.first?.contains("first") == true)
        #expect(frames.dropFirst().first?.contains("unchanged=1") == true)
        #expect(frames.dropFirst(2).first?.contains("unchanged=2") == true)
        #expect(frames.last?.contains("changed") == true)
    }

    @Test("The trace logs one BLOB_SCANOUT line per source and one per failure, not one per flush")
    func blobScanoutTraceLines() {
        let harness = GPU3DHarness()
        let lines = LineBox()
        harness.gpu.commandTrace = GPUCommandTrace(sink: { lines.add($0) })
        let buffer = harness.allocate(16)
        harness.backend?.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 0x1_0000))
        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 2, stride: 4))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 2)))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 2)))
        #expect(blobScanoutLines(lines) == [
            "gpu3d: BLOB_SCANOUT res=11 source=host-map size=65536 1x2 stride=4 offset=0 needed=8 format=1",
        ])

        _ = harness.sendControl(setScanoutBlob(resource: 11, width: 1, height: 2, stride: 0x2_0000))
        _ = harness.sendControl(flush(11, rectangle(0, 0, 1, 2)))
        let failures = blobScanoutLines(lines).dropFirst()
        #expect(failures.count == 1)
        #expect(failures.first?.hasPrefix("gpu3d: BLOB_SCANOUT failed res=11 reason=bounds") == true)
    }

    @Test("SET_SCANOUT_BLOB on another scanout is an invalid scanout, and an oversize rectangle is refused")
    func scanoutBlobRefused() {
        let harness = GPU3DHarness()
        _ = harness.sendControl(blobCreate(resource: 11, memory: 2, size: 4096))
        let base = header(0x010d)
        let rect = rectangle(0, 0, 4, 2)
        #expect(replyType(harness.sendControl(base + rect + w32(1) + w32(11) + w32(4) + w32(2) + w32(2) + w32(0)
            + [UInt8](repeating: 0, count: 32))) == 0x1202)
        #expect(replyType(harness.sendControl(base + rectangle(2, 0, 4, 2) + w32(0) + w32(11) + w32(4) + w32(2) + w32(2) + w32(0)
            + [UInt8](repeating: 0, count: 32))) == 0x1205)
    }
}

/// Collects trace lines from the GPU thread.
private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// Holds the fake renderer inside one call until the test releases it.
private final class RendererHold: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func hold() {
        entered.signal()
        released.wait()
    }

    func release() {
        released.signal()
    }
}

/// Carries a closure to another thread; the test that builds it waits for that thread.
private struct UncheckedJob: @unchecked Sendable {
    let run: () -> Void
}

@Suite("VirtioGPU3D renderer calls outside the device lock")
struct VirtioGPU3DUnlockedBackendTests {
    /// Runs one MOVE_CURSOR through the cursor queue on the calling thread, as a vCPU does.
    private func moveCursor(_ harness: GPU3DHarness, x: UInt32, y: UInt32) {
        let request = header(0x0301) + w32(0) + w32(x) + w32(y) + w32(0)
        let requestAt = harness.allocate(request.count)
        let replyAt = harness.allocate(24)
        harness.ram.write(request, at: requestAt)
        harness.cursor.submit([
            VirtQueueBuffer(address: harness.ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: harness.ram.address(replyAt), length: 24, deviceWritable: true),
        ])
        _ = harness.gpu.processQueue(index: 1, queue: harness.cursor.queue)
    }

    /// Runs `work` on another thread and reports whether it returned within one second.
    private func returnsPromptly(_ work: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let job = UncheckedJob(run: work)
        Thread {
            job.run()
            done.signal()
        }.start()
        return done.wait(timeout: .now() + 1) == .success
    }

    @Test("A SUBMIT_3D held in the renderer does not block a cursor command or the display reads")
    func submitLeavesDeviceLockFree() throws {
        let harness = GPU3DHarness()
        let backend = try #require(harness.backend)
        _ = harness.sendControl(ctxCreate(context: 5, contextInit: 0, name: "x"))
        moveCursor(harness, x: 10, y: 20)
        #expect(harness.gpu.cursorSnapshot()?.x == 10)

        let hold = RendererHold()
        backend.beforeSubmit = { hold.hold() }
        defer { hold.release() }
        let commands: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let replyAt = harness.post(submit3D(context: 5, size: 8, commands: commands))
        #expect(hold.entered.wait(timeout: .now() + 5) == .success)

        let gpu = harness.gpu
        #expect(returnsPromptly {
            moveCursor(harness, x: 100, y: 200)
            _ = gpu.cursorSnapshot()
            _ = gpu.hasScanout
        })

        hold.release()
        harness.gpu.drainGPUThread()
        #expect(replyType(harness.response(at: replyAt, count: 24)) == 0x1100)
        #expect(harness.gpu.cursorSnapshot()?.x == 100)
    }

    @Test("A TRANSFER_TO_HOST_3D held in the renderer does not block the cursor; the scanout gets content once it returns")
    func transferLeavesDeviceLockFree() throws {
        let harness = GPU3DHarness()
        let backend = try #require(harness.backend)
        _ = harness.sendControl(createResource3D(7, format: 1, width: 4, height: 4))
        _ = harness.sendControl(setScanout(0, rectangle(0, 0, 4, 4), resource: 7))
        #expect(harness.gpu.hasScanoutContent == false)

        let hold = RendererHold()
        backend.beforeTransferToHost = { hold.hold() }
        defer { hold.release() }
        let replyAt = harness.post(transfer3D(0x0205, context: 5, box: [0, 0, 0, 4, 4, 1], offset: 0,
                                              resource: 7, level: 0, stride: 16, layerStride: 0))
        #expect(hold.entered.wait(timeout: .now() + 5) == .success)

        let gpu = harness.gpu
        #expect(returnsPromptly {
            moveCursor(harness, x: 30, y: 40)
            _ = gpu.cursorSnapshot()
            _ = gpu.hasScanout
        })

        hold.release()
        harness.gpu.drainGPUThread()
        #expect(replyType(harness.response(at: replyAt, count: 24)) == 0x1100)
        #expect(harness.gpu.hasScanoutContent == true)
    }

    @Test("SUBMIT_3D uses the mutable-buffer backend overload directly without an extra copy")
    func submit3DUsesMutableOverloadDirectly() throws {
        let harness = GPU3DHarness()
        let backend = try #require(harness.backend)
        let commands: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        #expect(replyType(harness.sendControl(submit3D(context: 3, size: 8, commands: commands))) == 0x1100)
        #expect(backend.mutableSubmitCalls == 1)
        #expect(backend.calls == [.submit3D(context: 3, commands: commands)])
    }

    @Test("GPU3DWorker handles rapid request bursts and drain without lost wakeups")
    func gpu3DWorkerBurstAndDrain() {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var rounds = 0
        }
        let counter = Counter()
        let worker = GPU3DWorker(serve: {
            counter.lock.lock()
            counter.rounds += 1
            counter.lock.unlock()
            return false
        })
        worker.start()
        defer { worker.stop() }

        for _ in 0..<200 {
            worker.request()
        }
        worker.drain()
        counter.lock.lock()
        let totalRounds = counter.rounds
        counter.lock.unlock()
        #expect(totalRounds >= 1)
    }
}
