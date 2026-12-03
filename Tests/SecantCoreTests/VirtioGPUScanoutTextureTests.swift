import Foundation
import Testing

@testable import SecantCore

/// The scanout textures of the virtio-gpu device: the renderer hands out a Metal texture for
/// the shown resource, and the device publishes it for the display. While a texture is
/// published the host copy of the frame is made on demand, not on every flush.
@Suite("VirtioGPU scanout textures")
struct VirtioGPUScanoutTextureTests {

    /// A 3D device with a fake backend, its control queue in guest RAM. The fake hands out a
    /// texture when one is set, and records the calls it made.
    private final class Harness {
        let ram = GPURAM()
        let control: GPUQueue
        let backend: ScanoutFakeBackend
        let gpu: VirtioGPU
        private var scratch = 0x1_0000

        /// The type of the reply of the last request.
        private func replyType(_ bytes: [UInt8]) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << (8 * UInt32($1)) }
        }

        init(backend: ScanoutFakeBackend = ScanoutFakeBackend()) {
            control = GPUQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
            self.backend = backend
            gpu = try! VirtioGPU(
                width: 1920,
                height: 1080,
                memory: ram.memory,
                threeD: GPU3DConfiguration(capsets: GPU3DConfiguration.neptuneOnly.capsets, backend: backend)
            )
        }

        /// Hands out a fresh, zeroed guest buffer in the scratch area.
        func allocate(_ count: Int) -> Int {
            let offset = scratch
            scratch += (max(count, 1) + 63) & ~63
            return offset
        }

        /// Sends one controlq request, waits for the GPU thread and returns the reply's type.
        @discardableResult
        func send(_ request: [UInt8], responseLength: Int = 24) -> UInt32 {
            let requestAt = allocate(request.count)
            let responseAt = allocate(responseLength)
            ram.write(request, at: requestAt)
            control.submit([
                VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
                VirtQueueBuffer(address: ram.address(responseAt), length: UInt32(responseLength), deviceWritable: true),
            ])
            _ = gpu.processQueue(index: 0, queue: control.queue)
            gpu.drainGPUThread()
            return replyType(ram.read(at: responseAt, count: responseLength))
        }
    }

    /// A fake backend that hands out one texture for every scanout, and counts the calls it
    /// made, so a test can see which texture was released and when.
    private final class ScanoutFakeBackend: GPU3DBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Call] = []
        private var released: [UInt32] = []
        private var textures: [UInt32: AnyObject] = [:]
        private var nextTextureID = 0

        enum Call: Equatable {
            case scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?)
            case releaseScanoutTexture(UInt32)
            case readPixels(resourceID: UInt32, width: UInt32, height: UInt32, stride: Int)
        }

        /// The texture handed out for a resource, when the fake shares one.
        var sharesTextures = true

        /// Makes the next readback fail, so that a test sees a refused read.
        func failNextReadback() {
            lock.lock()
            failsNextReadback = true
            lock.unlock()
        }

        /// Whether the next readback fails: the backend delivers no pixels.
        private var failsNextReadback = false

        /// Called when a texture is released, after the fake recorded it. A test sees the
        /// slot's contents at that moment.
        var onRelease: ((UInt32) -> Void)?

        var capsets: [GPUCapset] { [] }

        func capsetData(id: UInt32, version: UInt32) -> [UInt8]? { nil }

        func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32 { 0 }
        func destroyContext(id: UInt32) {}
        func attachResource(context: UInt32, resource: UInt32) {}
        func detachResource(context: UInt32, resource: UInt32) {}

        func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32 { 0 }
        func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 { 0 }
        func unrefResource(_ resourceID: UInt32) {}
        func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32 { 0 }
        func detachBacking(resourceID: UInt32) {}
        func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32 { 0 }
        func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32 { 0 }
        func submit3D(context: UInt32, commands: UnsafeRawBufferPointer) -> Int32 { 0 }

        func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32 { 0 }
        func unmapBlob(resourceID: UInt32) -> Int32 { 0 }

        func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32 { 0 }
        func fenceDescriptor(context: UInt32?) -> Int32 { -1 }
        func poll() {}
        var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)?

        /// The pixel `readPixels` writes: blue, green, red, alpha.
        static let pixel: [UInt8] = [0x10, 0x20, 0x30, 0xFF]

        /// The pointer `mapBlob` returns for a blob.
        var blobPointer: UnsafeMutableRawPointer?

        func setBlobPointer(_ pointer: UnsafeMutableRawPointer?) {
            lock.lock()
            blobPointer = pointer
            lock.unlock()
        }

        func mapBlob(resourceID: UInt32) -> GPUBlobMapping? {
            lock.lock()
            defer { lock.unlock() }
            guard let blobPointer else { return nil }
            return GPUBlobMapping(pointer: blobPointer, size: 0x1_0000, mapInfo: 0x01)
        }

        func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                        stride: Int, destination: UnsafeMutableRawPointer) -> Bool {
            lock.lock()
            recorded.append(.readPixels(resourceID: resourceID, width: width, height: height, stride: stride))
            let fails = failsNextReadback
            failsNextReadback = false
            lock.unlock()
            if fails {
                return false
            }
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

        func scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?) -> AnyObject? {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(.scanoutTexture(resourceID: resourceID, layout: layout))
            guard sharesTextures else { return nil }
            if let existing = textures[resourceID] { return existing }
            nextTextureID += 1
            let texture = NSObject()
            textures[resourceID] = texture
            return texture
        }

        func releaseScanoutTexture(resourceID: UInt32) {
            lock.lock()
            recorded.append(.releaseScanoutTexture(resourceID))
            released.append(resourceID)
            textures.removeValue(forKey: resourceID)
            let observer = onRelease
            lock.unlock()
            observer?(resourceID)
        }

        var calls: [Call] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        var releasedResources: [UInt32] {
            lock.lock()
            defer { lock.unlock() }
            return released
        }

        func readPixelsCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return recorded.filter { if case .readPixels = $0 { return true } else { return false } }.count
        }
    }

    // MARK: - Request builders (little endian, virtio 1.2 section 5.7.6)

    private func w32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private func w64(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private func header(_ type: UInt32) -> [UInt8] {
        w32(type) + w32(0) + w64(0) + w32(0) + [0, 0, 0, 0]
    }

    private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }

    private func rectangle(_ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32) -> [UInt8] {
        w32(x) + w32(y) + w32(width) + w32(height)
    }

    private func createResource2D(_ id: UInt32, format: UInt32, width: UInt32, height: UInt32) -> [UInt8] {
        header(0x0101) + w32(id) + w32(format) + w32(width) + w32(height)
    }

    private func flush(_ id: UInt32, _ area: [UInt8]) -> [UInt8] {
        header(0x0104) + area + w32(id) + w32(0)
    }

    private func setScanout(_ scanout: UInt32, _ area: [UInt8], resource: UInt32) -> [UInt8] {
        header(0x0103) + area + w32(scanout) + w32(resource)
    }

    /// `SET_SCANOUT_BLOB` (96 bytes): the shown area is the whole frame, plane 0 has `stride`
    /// and `offset`, and the frame is `width` × `height`.
    private func setScanoutBlob(resource: UInt32, width: UInt32, height: UInt32, format: UInt32 = 1,
                                stride: UInt32, offset: UInt32 = 0) -> [UInt8] {
        header(0x010d) + rectangle(0, 0, width, height) + w32(0) + w32(resource) + w32(width) + w32(height)
            + w32(format) + w32(0) + w32(stride) + [UInt8](repeating: 0, count: 12)
            + w32(offset) + [UInt8](repeating: 0, count: 12)
    }

    private func blobCreate(resource: UInt32, memory: UInt32, size: UInt64) -> [UInt8] {
        header(0x010c) + w32(resource) + w32(memory) + w32(0) + w32(0) + w64(0) + w64(size)
    }

    /// A frame of `count` pixels in BGRA order.
    private func pixelRow(_ count: Int) -> [UInt8] {
        Array(repeating: [0x40, 0x20, 0x10, 0xFF], count: count).flatMap { $0 }
    }

    // MARK: - Tests

    @Test("SET_SCANOUT_BLOB publishes the renderer's texture with the size of the shown frame")
    func blobPublishesTexture() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))

        #expect(harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16)) == 0x1100)

        let snapshot = harness.gpu.scanoutTextureSlot.snapshot()
        #expect(snapshot.texture != nil)
        #expect(snapshot.width == 4)
        #expect(snapshot.height == 2)
        let expected = GPUScanoutLayout(width: 4, height: 2, format: 1, stride: 16, offset: 0)
        #expect(harness.backend.calls.contains(.scanoutTexture(resourceID: 11, layout: expected)))
    }

    @Test("SET_SCANOUT of a 3D resource publishes the renderer's texture")
    func resourcePublishesTexture() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        #expect(harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3)) == 0x1100)

        let snapshot = harness.gpu.scanoutTextureSlot.snapshot()
        #expect(snapshot.texture != nil)
        #expect(snapshot.width == 4)
        #expect(snapshot.height == 2)
        #expect(harness.backend.calls.contains(.scanoutTexture(resourceID: 3, layout: nil)))
    }

    @Test("a flush of the shown resource counts a frame and copies no pixels while a texture is published")
    func flushBumpsSerialWithoutCopying() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        let before = harness.gpu.scanoutTextureSlot.snapshot().serial

        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)

        #expect(harness.gpu.scanoutTextureSlot.snapshot().serial == before + 1)
        #expect(harness.backend.readPixelsCount() == 0, "the texture holds the frame: no copy on the flush")
    }

    @Test("switching to another resource releases the old texture exactly once")
    func switchingReleasesOldTexture() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        _ = harness.send(createResource2D(5, format: 1, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 5)) == 0x1100)

        #expect(harness.backend.releasedResources == [3])
        let snapshot = harness.gpu.scanoutTextureSlot.snapshot()
        #expect(snapshot.texture != nil)
        #expect(snapshot.width == 4)
    }

    @Test("disabling the scanout releases the texture and publishes nil")
    func disableReleasesTexture() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 0)) == 0x1100)

        #expect(harness.backend.releasedResources == [3])
        #expect(harness.gpu.scanoutTextureSlot.snapshot().texture == nil)
    }

    @Test("a device reset releases the texture and publishes nil")
    func resetReleasesTexture() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        harness.gpu.reset()
        harness.gpu.drainGPUThread()

        #expect(harness.backend.releasedResources == [3])
        #expect(harness.gpu.scanoutTextureSlot.snapshot().texture == nil)
    }

    @Test("a device reset publishes nil at once: the slot holds no texture before the GPU thread runs")
    func resetPublishesNilAtOnce() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.gpu.scanoutTextureSlot.snapshot().texture != nil)

        harness.gpu.reset()

        #expect(harness.gpu.scanoutTextureSlot.snapshot().texture == nil,
                "the reset publishes nil before the GPU thread runs the release")
        harness.gpu.drainGPUThread()
        #expect(harness.backend.releasedResources == [3],
                "the old texture is released exactly once")
    }

    @Test("a device reset releases the old texture exactly once")
    func resetReleasesOldTextureOnce() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 1, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        harness.gpu.reset()
        harness.gpu.drainGPUThread()

        #expect(harness.backend.releasedResources.filter { $0 == 3 }.count == 1)
    }

    @Test("the host copy is made on demand: captureScanout reads the pixels after the flushes")
    func captureCopiesLazily() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)
        #expect(harness.backend.readPixelsCount() == 0)

        let frame = BGRXFrame()
        #expect(harness.gpu.captureScanout(into: frame) != nil)
        #expect(harness.backend.readPixelsCount() == 1, "the copy is made when the frame is asked for")

        // The second capture needs no new copy: the frame is current.
        _ = harness.gpu.captureScanout(into: frame)
        #expect(harness.backend.readPixelsCount() == 1)

        // A later flush makes the frame stale again, and the next capture copies it.
        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)
        _ = harness.gpu.captureScanout(into: frame)
        #expect(harness.backend.readPixelsCount() == 2)
    }

    @Test("the lazy copy gives the same pixels as a copy at the flush")
    func lazyCopyGivesTheSamePixels() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.height == 2)
        #expect(snapshot?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255])
    }

    @Test("a refused lazy copy leaves the frame stale: the next capture copies it again")
    func refusedLazyCopyIsRetried() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)
        harness.backend.failNextReadback()

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        #expect(harness.backend.readPixelsCount() == 1, "the refused copy was tried")
        #expect(harness.gpu.needsLazyScanoutCopy(), "the refused copy leaves the frame stale")

        // The frame is still stale: the next capture tries again, and this time it succeeds.
        _ = harness.gpu.captureScanout(into: frame)
        #expect(harness.backend.readPixelsCount() == 2, "the stale frame is copied again")
        #expect(harness.gpu.snapshotRGBA()?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255],
                "the second copy holds the pixels")
    }

    @Test("without a texture the frame is copied at the flush, as before")
    func withoutTextureCopiesAtFlush() {
        let backend = ScanoutFakeBackend()
        backend.sharesTextures = false
        let harness = Harness(backend: backend)
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.gpu.scanoutTextureSlot.snapshot().texture == nil)

        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)
        #expect(harness.backend.readPixelsCount() == 1, "without a texture the flush copies the frame")

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        #expect(harness.backend.readPixelsCount() == 1, "the frame is current: no second copy")
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255])
    }

    @Test("a blob scanout is copied on demand too, and the copy holds the frame")
    func blobCopyIsLazy() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16))
        #expect(harness.send(flush(11, rectangle(0, 0, 4, 2))) == 0x1100)

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.height == 2)
        #expect(snapshot?.pixels.prefix(4) == [0x10, 0x20, 0x40, 255])
    }

    @Test("SET_SCANOUT_BLOB with a published texture copies no frame: the copy waits for a capture")
    func blobSetCopiesLazilyWithTexture() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        #expect(harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16)) == 0x1100)

        #expect(harness.gpu.needsLazyScanoutCopy(), "the texture holds the frame: the set copies nothing")
        // Change the blob after the set: a copy made at the set would show the old pixels.
        harness.ram.write(Array(repeating: [0x00, 0x00, 0xFF, 0xFF], count: 8).flatMap { $0 }, at: buffer)

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.pixels.prefix(4) == [0xFF, 0x00, 0x00, 255], "the capture copies the blob as it is then")
        #expect(!harness.gpu.needsLazyScanoutCopy(), "the frame is current after the capture")
    }

    @Test("SET_SCANOUT_BLOB without a texture copies the frame at once, as before")
    func blobSetCopiesAtOnceWithoutTexture() {
        let backend = ScanoutFakeBackend()
        backend.sharesTextures = false
        let harness = Harness(backend: backend)
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        #expect(harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16)) == 0x1100)

        #expect(!harness.gpu.needsLazyScanoutCopy())
        harness.ram.write(Array(repeating: [0x00, 0x00, 0xFF, 0xFF], count: 8).flatMap { $0 }, at: buffer)

        let frame = BGRXFrame()
        _ = harness.gpu.captureScanout(into: frame)
        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.pixels.prefix(4) == [0x10, 0x20, 0x40, 255], "the frame was copied at the set")
    }

    // The screenshot path reads the frame with `snapshotRGBA()` and no capture before it.
    // With a published texture the host copy is lazy, so the snapshot must make it itself.

    @Test("snapshotRGBA copies a blob frame that a flush left stale, without a capture first")
    func snapshotCopiesBlobFrameLazily() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16))
        #expect(harness.send(flush(11, rectangle(0, 0, 4, 2))) == 0x1100)

        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.height == 2)
        #expect(snapshot?.pixels.prefix(4) == [0x10, 0x20, 0x40, 255])
    }

    @Test("snapshotRGBA copies a 3D scanout resource that a flush left stale, without a capture first")
    func snapshotCopiesResourceFrameLazily() {
        let harness = Harness()
        _ = harness.send(createResource2D(3, format: 2, width: 4, height: 2))
        _ = harness.send(setScanout(0, rectangle(0, 0, 4, 2), resource: 3))
        #expect(harness.send(flush(3, rectangle(0, 0, 4, 2))) == 0x1100)

        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 4)
        #expect(snapshot?.height == 2)
        #expect(snapshot?.pixels.prefix(4) == [0x30, 0x20, 0x10, 255])
    }

    @Test("after a blob of another size is set, the snapshot has the new size and pixels")
    func snapshotFollowsBlobSizeChange() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        let buffer = harness.allocate(32)
        harness.ram.write(pixelRow(8), at: buffer)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: buffer))
        _ = harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16))
        #expect(harness.send(flush(11, rectangle(0, 0, 4, 2))) == 0x1100)
        _ = harness.gpu.captureScanout(into: BGRXFrame())

        // The guest switches to 6 x 3: a new blob of the new size, with its own pixels.
        let larger = harness.allocate(128)
        harness.ram.write(pixelRow(18), at: larger)
        harness.backend.setBlobPointer(harness.ram.pointer.advanced(by: larger))
        _ = harness.send(setScanoutBlob(resource: 11, width: 6, height: 3, stride: 24))
        #expect(harness.send(flush(11, rectangle(0, 0, 6, 3))) == 0x1100)

        let snapshot = harness.gpu.snapshotRGBA()
        #expect(snapshot?.width == 6)
        #expect(snapshot?.height == 3)
        #expect(snapshot?.pixels.count == 6 * 3 * 4)
        #expect(snapshot?.pixels.prefix(4) == [0x10, 0x20, 0x40, 255])
    }

    private func unref(_ id: UInt32) -> [UInt8] {
        header(0x0102) + w32(id) + w32(0)
    }

    @Test("repeated SET_SCANOUT_BLOB for the same resource and layout reuses the cached handle")
    func repeatedSetScanoutBlobReusesHandle() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        for _ in 0..<10 {
            #expect(harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16)) == 0x1100)
        }
        let scanoutCalls = harness.backend.calls.filter {
            if case .scanoutTexture = $0 { return true } else { return false }
        }
        #expect(scanoutCalls.count == 1, "same blob and layout must reuse the handle without recreating it")
        #expect(harness.backend.releasedResources.isEmpty)
    }

    @Test("3-buffer swapchain SET_SCANOUT_BLOB caches all three handles and releases them on unref and reset")
    func swapchainBlobsCacheHandles() {
        let harness = Harness()
        for id: UInt32 in [10, 11, 12] {
            _ = harness.send(blobCreate(resource: id, memory: 2, size: 4096))
        }
        for round in 0..<30 {
            let id = UInt32(10 + (round % 3))
            #expect(harness.send(setScanoutBlob(resource: id, width: 4, height: 2, stride: 16)) == 0x1100)
        }
        let scanoutCalls = harness.backend.calls.filter {
            if case .scanoutTexture = $0 { return true } else { return false }
        }
        #expect(scanoutCalls.count == 3, "each swapchain buffer acquires its handle once")
        #expect(harness.backend.releasedResources.isEmpty, "switching between cached swapchain buffers does not release handles")

        // Unreferencing one cached blob releases its handle.
        #expect(harness.send(unref(10)) == 0x1100)
        #expect(harness.backend.releasedResources.contains(10))

        // Reset releases the remaining cached handles.
        harness.gpu.reset()
        harness.gpu.drainGPUThread()
        #expect(harness.backend.releasedResources.contains(11))
        #expect(harness.backend.releasedResources.contains(12))
    }

    @Test("SET_SCANOUT_BLOB with a changed layout replaces the cached handle for that resource")
    func changedLayoutReplacesCachedBlobHandle() {
        let harness = Harness()
        _ = harness.send(blobCreate(resource: 11, memory: 2, size: 4096))
        #expect(harness.send(setScanoutBlob(resource: 11, width: 4, height: 2, stride: 16)) == 0x1100)
        #expect(harness.send(setScanoutBlob(resource: 11, width: 6, height: 3, stride: 24)) == 0x1100)

        let scanoutCalls = harness.backend.calls.filter {
            if case .scanoutTexture = $0 { return true } else { return false }
        }
        #expect(scanoutCalls.count == 2)
        #expect(harness.backend.releasedResources == [11])
    }
}
