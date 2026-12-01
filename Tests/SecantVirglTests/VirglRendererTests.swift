import Foundation
import Testing
@testable import SecantVirgl
import SecantCore
import Metal

/// The prefix that `scripts/build-gpu-deps.sh` fills (gitignored). Located from this file, so it
/// works from any checkout that has the libraries built. This is the prefix whose libEGL loads
/// GLESv2 next to itself (the patched ANGLE loader), which the chdir-free shim needs.
/// The gpu-deps prefix the integration tests load. `SECANT_TEST_GPU_DEPS` (a directory path)
/// overrides it, for example to run against a second prefix. The default is the checkout's
/// `vmm_research/external/gpu-deps/prefix`, located from this file.
func secantTestGPUDepsPrefix() -> URL {
    if let override = ProcessInfo.processInfo.environment["SECANT_TEST_GPU_DEPS"], !override.isEmpty {
        return URL(fileURLWithPath: override, isDirectory: true)
    }
    return URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // SecantVirglTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // package root
        .appendingPathComponent("vmm_research/external/gpu-deps/prefix", isDirectory: true)
}

private let gpuDepsPrefix: URL = secantTestGPUDepsPrefix()

private let integrationLibrariesPresent: Bool = FileManager.default.fileExists(
    atPath: gpuDepsPrefix.appendingPathComponent("lib/libvirglrenderer.dylib").path)

/// The Venus tests run only when the prefix was built with Venus (KosmicKrisp ICD present).
private let venusLibrariesPresent: Bool = integrationLibrariesPresent
    && VirglRendererBackend.isVenusCapable(prefix: gpuDepsPrefix)

// MARK: - Unit tests (no libraries needed)

@Suite("VirglRendererBackend without libraries")
struct VirglRendererUnitTests {

    @Test("opening a prefix without libraries throws missingLibrary with the first missing path")
    func missingPrefix() throws {
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-virgl-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        #expect(throws: VirglBackendError.missingLibrary(path: empty.appendingPathComponent("lib/libvirglrenderer.dylib").path)) {
            _ = try VirglRendererBackend.open(prefix: empty)
        }
    }

    @Test("capsets 1, 2 and 7 with sizes are all kept, in query order")
    func capsetsAllPresent() {
        let selected = selectCapsets([
            CapsetQuery(id: 1, maxVersion: 1, size: 308),
            CapsetQuery(id: 2, maxVersion: 2, size: 1408),
            CapsetQuery(id: 7, maxVersion: 0, size: 60),
        ])
        #expect(selected.map(\.id) == [1, 2, 7])
        #expect(selected.map(\.size) == [308, 1408, 60])
    }

    @Test("a capset with size 0 is left out")
    func capsetsWithoutVirgl2() {
        let selected = selectCapsets([
            CapsetQuery(id: 1, maxVersion: 1, size: 308),
            CapsetQuery(id: 2, maxVersion: 0, size: 0),
            CapsetQuery(id: 7, maxVersion: 0, size: 60),
        ])
        #expect(selected.map(\.id) == [1, 7])
    }

    @Test("no capsets with size reports an empty list")
    func capsetsNone() {
        let selected = selectCapsets([
            CapsetQuery(id: 1, maxVersion: 0, size: 0),
            CapsetQuery(id: 2, maxVersion: 0, size: 0),
            CapsetQuery(id: 7, maxVersion: 0, size: 0),
        ])
        #expect(selected.isEmpty)
    }

    @Test("init flags are RENDER_SERVER | NEPTUNE, plus NATIVE_SHARE_TEXTURE when the Metal device exists")
    func initFlags() {
        #expect(VirglRendererBackend.initFlags(nativeShareTexture: false) == 0x8202)
        #expect(VirglRendererBackend.initFlags(nativeShareTexture: true) == 0x9202)
    }

    @Test("with Venus requested, VENUS (1 << 6) is added and nothing else changes")
    func initFlagsWithVenus() {
        #expect(VirglRendererBackend.initFlags(nativeShareTexture: false, venus: true) == 0x8242)
        #expect(VirglRendererBackend.initFlags(nativeShareTexture: true, venus: true) == 0x9242)
        #expect(VirglRendererBackend.initFlags(nativeShareTexture: true, venus: false) == 0x9202)
    }

    @Test("a prefix is Venus-capable when it holds the KosmicKrisp ICD manifest")
    func venusCapablePrefix() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-virgl-venus-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let icdDirectory = prefix.appendingPathComponent("share/vulkan/icd.d", isDirectory: true)
        try FileManager.default.createDirectory(at: icdDirectory, withIntermediateDirectories: true)

        #expect(VirglRendererBackend.isVenusCapable(prefix: prefix) == false)

        let manifest = icdDirectory.appendingPathComponent("kosmickrisp_mesa_icd.json")
        try Data("{}".utf8).write(to: manifest)
        #expect(VirglRendererBackend.isVenusCapable(prefix: prefix) == true)
    }

    @Test("capsets are queried in the order 1, 2, 4 (Venus), 7")
    func capsetQueryOrder() {
        #expect(VirglRendererBackend.capsetQueryIDs == [1, 2, 4, 7])
    }

    @Test("a Venus capset with a size is kept between VIRGL2 and NEPTUNE")
    func venusCapsetKept() {
        let selected = selectCapsets([
            CapsetQuery(id: 1, maxVersion: 1, size: 308),
            CapsetQuery(id: 2, maxVersion: 2, size: 1408),
            CapsetQuery(id: 4, maxVersion: 0, size: 24),
            CapsetQuery(id: 7, maxVersion: 0, size: 60),
        ])
        #expect(selected.map(\.id) == [1, 2, 4, 7])
    }
}

// MARK: - Integration (runs only when the gpu-deps prefix is built)

// virglrenderer is process-wide: a second renderer opened while one is live fails with EBUSY,
// so these run one at a time.
@Suite("VirglRendererBackend against the built prefix", .serialized, .enabled(if: integrationLibrariesPresent))
struct VirglRendererIntegrationTests {

    /// Fence notifications recorded from the renderer.
    final class FenceLog {
        var retired: [(context: UInt32?, ring: UInt8, fence: UInt64)] = []
    }

    @Test("capsets, contexts, a 2D round trip and a fence all work through the real renderer")
    func roundTrip() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // Capsets: 1 (VIRGL), 2 (VIRGL2), 7 (NEPTUNE) are offered; 7 is 60 bytes with wire version 2.
        let ids = backend.capsets.map(\.id)
        #expect(ids.contains(1))
        #expect(ids.contains(2))
        #expect(ids.contains(7))
        let neptune = try #require(backend.capsetData(id: 7, version: 0))
        #expect(neptune.count == 60)
        #expect(Array(neptune.prefix(4)) == [2, 0, 0, 0])

        // Contexts: Neptune (capset 7) and the default VIRGL2 context (capset 0).
        #expect(backend.createContext(id: 1, capsetID: 7, name: "secant-test-neptune") == 0)
        #expect(backend.createContext(id: 2, capsetID: 0, name: "secant-test-virgl2") == 0)
        backend.destroyContext(id: 1)
        backend.destroyContext(id: 2)

        // 2D resource round trip: 64 x 64 BGRA (VIRGL_FORMAT_B8G8R8A8_UNORM = 1).
        let width: UInt32 = 64, height: UInt32 = 64
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer {
            source.deallocate()
            readback.deallocate()
        }
        let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
        for index in 0..<byteCount {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7)
        }
        readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let resource: UInt32 = 5
        #expect(backend.createResource2D(resourceID: resource, format: 1, width: width, height: height) == 0)
        #expect(backend.attachBacking(resourceID: resource,
                                      iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
        let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        #expect(backend.transferToHost3D(GPUTransfer3D(context: 0, resourceID: resource, box: box,
                                                       offset: 0, level: 0, stride: UInt32(stride),
                                                       layerStride: 0)) == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        #expect(memcmp(source, readback, byteCount) == 0)
        backend.detachBacking(resourceID: resource)
        backend.unrefResource(resource)

        // Fence: a global fence must retire once poll() runs, within 2 seconds.
        let log = FenceLog()
        backend.fenceRetired = { context, ring, fence in
            log.retired.append((context, ring, fence))
        }
        #expect(backend.createFence(context: nil, ringIndex: 0, fenceID: 7) == 0)
        let deadline = Date().addingTimeInterval(2)
        while !log.retired.contains(where: { $0.fence == 7 }), Date() < deadline {
            backend.poll()
            Thread.sleep(forTimeInterval: 0.001)
        }
        #expect(log.retired.contains(where: { $0.fence == 7 && $0.context == nil }))
    }

    @Test("a Neptune context's fence descriptor becomes readable when a fence with no work retires, within 100 ms")
    func neptuneFenceDescriptorWakes() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let context: UInt32 = 4
        #expect(backend.createContext(id: context, capsetID: 7, name: "secant-test-fence-wake") == 0)
        defer { backend.destroyContext(id: context) }

        // THREAD_SYNC in the init flags gives the render server's fence channel to the context.
        let descriptor = backend.fenceDescriptor(context: context)
        #expect(descriptor >= 0)

        let log = FenceLog()
        backend.fenceRetired = { contextID, ring, fence in
            log.retired.append((contextID, ring, fence))
        }
        #expect(backend.createFence(context: context, ringIndex: 0, fenceID: 1) == 0)
        var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        #expect(poll(&pending, 1, 100) == 1)

        backend.poll()
        #expect(log.retired.contains { $0.fence == 1 && $0.context == context })
    }

    @Test("500 Neptune arm, fire and retire cycles create a bounded number of DXMT events, and every fence retires without a timeout")
    func armedFencesReuseDXMTEvents() throws {
        // The DXMT event counter is live only when SECANT_DXMT_STATS=1 is set before the library's
        // first event, so this test sets it for the process.
        setenv("SECANT_DXMT_STATS", "1", 1)

        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // Test hooks exported by the patched prefix: a signal for a registered token, and the
        // count of DXMT events created. Both are absent from an unpatched prefix, which fails here.
        let renderer = try #require(dlopen(gpuDepsPrefix.appendingPathComponent("lib/libvirglrenderer.dylib").path,
                                           RTLD_NOLOAD | RTLD_NOW))
        let signalSymbol = try #require(dlsym(renderer, "secant_npt_test_signal_token"))
        let signalToken = unsafeBitCast(signalSymbol, to: (@convention(c) (UInt64) -> Bool).self)
        let dxmt = try #require(dlopen(gpuDepsPrefix.appendingPathComponent("lib/libdxmt-native.dylib").path,
                                       RTLD_NOLOAD | RTLD_NOW))
        let countSymbol = try #require(dlsym(dxmt, "dxmt_stats_events_created"))
        let eventsCreated = unsafeBitCast(countSymbol, to: (@convention(c) () -> UInt64).self)

        let context: UInt32 = 6
        #expect(backend.createContext(id: context, capsetID: 7, name: "secant-test-event-pool") == 0)
        defer { backend.destroyContext(id: context) }

        let log = FenceLog()
        backend.fenceRetired = { contextID, ring, fence in
            log.retired.append((contextID, ring, fence))
        }

        // NPT_TRANSPORT_CMD_TYPE(subgroup EVENT = 5, method): REGISTER 0, ARM_FENCE 1, RELEASE 2.
        // Header (24 bytes) then the token, and for ARM the ring index and a pad word.
        func command(method: UInt32, token: UInt64, ringIndex: UInt32? = nil) -> [UInt8] {
            var bytes: [UInt8] = []
            func append<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
            }
            append((5 << 16) | method)
            append(UInt32(0))
            append(UInt64(0))
            append(UInt32(ringIndex == nil ? 32 : 40))
            append(UInt32(0))
            append(token)
            if let ringIndex {
                append(ringIndex)
                append(UInt32(0))
            }
            return bytes
        }
        func submit(_ bytes: [UInt8]) -> Int32 {
            bytes.withUnsafeBytes { backend.submit3D(context: context, commands: $0) }
        }

        let ringIndex: UInt8 = 32 // NPT_EVENT_RING_BASE: the event timelines
        let cycles = 500
        let createdBefore = eventsCreated()
        for index in 0..<cycles {
            let token = 0x5EC0_0000 + UInt64(index) + 1
            let fenceID = UInt64(index + 1)
            #expect(submit(command(method: 0, token: token)) == 0)
            #expect(submit(command(method: 1, token: token, ringIndex: UInt32(ringIndex))) == 0)
            #expect(backend.createFence(context: context, ringIndex: ringIndex, fenceID: fenceID) == 0)
            #expect(signalToken(token))

            // A fire must retire the fence well inside the 3 s poll timeout.
            let deadline = Date().addingTimeInterval(1)
            while !log.retired.contains(where: { $0.fence == fenceID && $0.context == context }), Date() < deadline {
                backend.poll()
                Thread.sleep(forTimeInterval: 0.0005)
            }
            guard log.retired.contains(where: { $0.fence == fenceID && $0.context == context }) else {
                Issue.record("fence \(index) did not retire within 1 s of its fire")
                break
            }
            #expect(submit(command(method: 2, token: token)) == 0)
        }

        #expect(log.retired.filter { $0.context == context }.count == cycles)
        let created = eventsCreated() - createdBefore
        // Counting is live (at least the first arm creates one event) and handles are reused.
        #expect(created >= 1)
        #expect(created <= 4)
    }

    @Test("a 3D scanout target with no backing reads back through readPixels")
    func readPixelsOf3DScanoutTarget() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let width: UInt32 = 64, height: UInt32 = 64
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer { readback.deallocate() }
        readback.initializeMemory(as: UInt8.self, repeating: 0xAA, count: byteCount)

        // The primary viogpu3d creates with RESOURCE_CREATE_3D: PIPE_TEXTURE_2D (2),
        // B8G8R8X8_UNORM (2), bind RENDER_TARGET | SAMPLER_VIEW | SCANOUT, no backing.
        let resource: UInt32 = 9
        let bind: UInt32 = (1 << 1) | (1 << 3) | (1 << 18)
        let created = backend.createResource3D(GPUResourceCreate3D(
            resourceID: resource, target: 2, format: 2, bind: bind,
            width: width, height: height, depth: 1, arraySize: 1,
            lastLevel: 0, samples: 0, flags: 0))
        #expect(created == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        backend.unrefResource(resource)
    }

    @Test("a HOST3D blob is created on the command's context, and context 0 is refused")
    func hostBlobNeedsItsContext() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // dwm's blobs (ctx 7 in the boot trace) are HOST3D, mappable, 2101248 bytes.
        let context: UInt32 = 3
        #expect(backend.createContext(id: context, capsetID: 7, name: "secant-test-blob") == 0)
        defer { backend.destroyContext(id: context) }

        let size: UInt64 = 2_101_248
        let refused = backend.createBlob(GPUBlobCreate(context: 0, resourceID: 21, blobMemory: 2,
                                                       blobFlags: 1, blobID: 0, size: size), iovecs: [])
        #expect(refused != 0)
        let created = backend.createBlob(GPUBlobCreate(context: context, resourceID: 22, blobMemory: 2,
                                                       blobFlags: 1, blobID: 0, size: size), iovecs: [])
        #expect(created == 0)
        if created == 0 {
            backend.unrefResource(22)
        }
    }

    @Test("a scanout target attached to a VIRGL2 context reads back what the context wrote")
    func readPixelsThroughAttachedVirgl2Context() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // The guest's scanout (res 1 in the boot trace) is BGRA, attached to a VIRGL2 context
        // (capset 0, "virgl-gdi-blt") that writes it. The read must go through that context.
        let context: UInt32 = 4
        #expect(backend.createContext(id: context, capsetID: 0, name: "secant-test-attached") == 0)
        defer { backend.destroyContext(id: context) }

        let width: UInt32 = 64, height: UInt32 = 64
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer {
            source.deallocate()
            readback.deallocate()
        }
        let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
        for index in 0..<byteCount {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 13 &+ 5)
        }
        readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let resource: UInt32 = 11
        let bind: UInt32 = (1 << 1) | (1 << 3) | (1 << 18)
        #expect(backend.createResource3D(GPUResourceCreate3D(
            resourceID: resource, target: 2, format: 1, bind: bind,
            width: width, height: height, depth: 1, arraySize: 1,
            lastLevel: 0, samples: 0, flags: 0)) == 0)
        #expect(backend.attachBacking(resourceID: resource,
                                      iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
        backend.attachResource(context: context, resource: resource)

        let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        #expect(backend.transferToHost3D(GPUTransfer3D(context: context, resourceID: resource, box: box,
                                                       offset: 0, level: 0, stride: UInt32(stride),
                                                       layerStride: 0)) == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        #expect(memcmp(source, readback, byteCount) == 0)

        backend.detachResource(context: context, resource: resource)
        backend.detachBacking(resourceID: resource)
        backend.unrefResource(resource)
    }

    @Test("the guest's primary scanout as the boot trace creates it (1024x768, bind 0x4008a) reads back on a capset 2 context")
    func readPixelsOfGuestPrimaryScanout() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // Boot trace run21: RESOURCE_CREATE_3D ctx=0 res=1 target=2 format=1 bind=0x4008a 1024x768,
        // then CTX_ATTACH_RESOURCE to the VIRGL2 context "virgl-gdi-blt" (capset 2).
        let context: UInt32 = 6
        #expect(backend.createContext(id: context, capsetID: 2, name: "virgl-gdi-blt") == 0)
        defer { backend.destroyContext(id: context) }

        let width: UInt32 = 1024, height: UInt32 = 768
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer {
            source.deallocate()
            readback.deallocate()
        }
        let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
        for index in 0..<byteCount {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 7 &+ 3)
        }
        readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let resource: UInt32 = 1
        #expect(backend.createResource3D(GPUResourceCreate3D(
            resourceID: resource, target: 2, format: 1, bind: 0x4008a,
            width: width, height: height, depth: 1, arraySize: 1,
            lastLevel: 0, samples: 0, flags: 0)) == 0)
        #expect(backend.attachBacking(resourceID: resource,
                                      iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
        backend.attachResource(context: context, resource: resource)

        let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        #expect(backend.transferToHost3D(GPUTransfer3D(context: context, resourceID: resource, box: box,
                                                       offset: 0, level: 0, stride: UInt32(stride),
                                                       layerStride: 0)) == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        #expect(memcmp(source, readback, byteCount) == 0)

        backend.detachResource(context: context, resource: resource)
        backend.detachBacking(resourceID: resource)
        backend.unrefResource(resource)
    }

    @Test("a resource created before its VIRGL2 context (the guest's order) reads back through that context")
    func readPixelsOfResourceCreatedBeforeItsContext() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        // The boot trace creates the primary (res 1) and the back buffer (res 2) in ctx 0 first,
        // and only then creates the VIRGL2 context (ctx 6) that draws into them. Their GL textures
        // must be visible to that context, so they have to share one GL object namespace.
        let width: UInt32 = 1024, height: UInt32 = 768
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer {
            source.deallocate()
            readback.deallocate()
        }
        let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
        for index in 0..<byteCount {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 11 &+ 9)
        }
        readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let resource: UInt32 = 1
        #expect(backend.createResource3D(GPUResourceCreate3D(
            resourceID: resource, target: 2, format: 1, bind: 0x4008a,
            width: width, height: height, depth: 1, arraySize: 1,
            lastLevel: 0, samples: 0, flags: 0)) == 0)
        #expect(backend.attachBacking(resourceID: resource,
                                      iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)

        let context: UInt32 = 6
        #expect(backend.createContext(id: context, capsetID: 2, name: "virgl-gdi-blt") == 0)
        defer { backend.destroyContext(id: context) }
        backend.attachResource(context: context, resource: resource)

        let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        #expect(backend.transferToHost3D(GPUTransfer3D(context: context, resourceID: resource, box: box,
                                                       offset: 0, level: 0, stride: UInt32(stride),
                                                       layerStride: 0)) == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        #expect(memcmp(source, readback, byteCount) == 0)

        backend.detachResource(context: context, resource: resource)
        backend.detachBacking(resourceID: resource)
        backend.unrefResource(resource)
    }

    @Test("ANGLE's Metal device is found through the client extension list, so scanout textures are shared")
    func nativeShareTextureIsOn() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }
        #expect(backend.sharesScanoutTextures)
    }

    @Test("a 2D scanout resource (bind includes SCANOUT) has a Metal texture; a plain 3D texture does not")
    func scanoutResourceHasMetalTexture() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let scanout: UInt32 = 21
        #expect(backend.createResource2D(resourceID: scanout, format: 1, width: 64, height: 64) == 0)
        #expect(backend.hasMetalTexture(resourceID: scanout))
        backend.unrefResource(scanout)

        // Bind RENDER_TARGET | SAMPLER_VIEW only (no SCANOUT): no Metal texture.
        let plain: UInt32 = 22
        #expect(backend.createResource3D(GPUResourceCreate3D(
            resourceID: plain, target: 2, format: 1, bind: (1 << 1) | (1 << 3),
            width: 64, height: 64, depth: 1, arraySize: 1,
            lastLevel: 0, samples: 0, flags: 0)) == 0)
        #expect(!backend.hasMetalTexture(resourceID: plain))
        backend.unrefResource(plain)
    }

    @Test("a 2D scanout resource hands out its Metal texture for the scanout, with the size of the resource")
    func scanoutTextureOf2DResource() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let width: UInt32 = 64, height: UInt32 = 32
        let resource: UInt32 = 41
        #expect(backend.createResource2D(resourceID: resource, format: 1, width: width, height: height) == 0)

        // The device asks for the texture of the shown resource with no layout (SET_SCANOUT).
        let object = try #require(backend.scanoutTexture(resourceID: resource, layout: nil))
        let texture = object as? MTLTexture
        #expect(texture != nil, "the scanout texture is a Metal texture")
        #expect(texture?.width == Int(width))
        #expect(texture?.height == Int(height))

        // The texture belongs to the resource: releasing it frees nothing but the slot.
        backend.releaseScanoutTexture(resourceID: resource)
        backend.unrefResource(resource)
    }

    @Test("a scanout with a Metal texture reads back the pattern written through transferToHost3D")
    func readPixelsOfScanoutThroughMetal() throws {        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let width: UInt32 = 256, height: UInt32 = 128
        let stride = Int(width) * 4
        let byteCount = stride * Int(height)
        let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer {
            source.deallocate()
            readback.deallocate()
        }
        let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
        for index in 0..<byteCount {
            pattern[index] = UInt8(truncatingIfNeeded: index &* 13 &+ 5)
        }
        readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

        let resource: UInt32 = 23
        #expect(backend.createResource2D(resourceID: resource, format: 1, width: width, height: height) == 0)
        #expect(backend.hasMetalTexture(resourceID: resource))
        #expect(backend.attachBacking(resourceID: resource,
                                      iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
        let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        #expect(backend.transferToHost3D(GPUTransfer3D(context: 0, resourceID: resource, box: box,
                                                       offset: 0, level: 0, stride: UInt32(stride),
                                                       layerStride: 0)) == 0)
        #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                   stride: stride, destination: readback))
        #expect(memcmp(source, readback, byteCount) == 0)
        #expect(backend.lastReadUsedMetal, "a scanout with a Metal texture is read through Metal")
        backend.detachBacking(resourceID: resource)
        backend.unrefResource(resource)
    }

    @Test("the Metal readback buffer is kept across reads and grows only when a read needs more bytes")
    func readBufferReusedAcrossReads() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        func scanout(_ id: UInt32, width: UInt32, height: UInt32) -> Int {
            let stride = Int(width) * 4
            let byteCount = stride * Int(height)
            let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
            source.initializeMemory(as: UInt8.self, repeating: 0x5A, count: byteCount)
            #expect(backend.createResource2D(resourceID: id, format: 1, width: width, height: height) == 0)
            #expect(backend.attachBacking(resourceID: id,
                                          iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
            let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
            #expect(backend.transferToHost3D(GPUTransfer3D(context: 0, resourceID: id, box: box,
                                                           offset: 0, level: 0, stride: UInt32(stride),
                                                           layerStride: 0)) == 0)
            return byteCount
        }
        func read(_ id: UInt32, width: UInt32, height: UInt32) {
            let stride = Int(width) * 4
            let readback = UnsafeMutableRawPointer.allocate(byteCount: stride * Int(height), alignment: 16)
            defer { readback.deallocate() }
            #expect(backend.readPixels(resourceID: id, width: width, height: height,
                                       stride: stride, destination: readback))
        }

        _ = scanout(31, width: 256, height: 128)
        read(31, width: 256, height: 128)
        let first = try #require(backend.readBuffer)
        read(31, width: 256, height: 128)
        #expect(backend.readBuffer === first, "the same size reuses the buffer")

        _ = scanout(32, width: 64, height: 64)
        read(32, width: 64, height: 64)
        #expect(backend.readBuffer === first, "a smaller read reuses the buffer")

        _ = scanout(33, width: 512, height: 256)
        read(33, width: 512, height: 256)
        let grown = try #require(backend.readBuffer)
        #expect(grown !== first, "a larger read allocates a buffer that fits it")
        #expect(grown.length >= 512 * 256 * 4)
        read(33, width: 512, height: 256)
        #expect(backend.readBuffer === grown)

        for id: UInt32 in [31, 32, 33] {
            backend.detachBacking(resourceID: id)
            backend.unrefResource(id)
        }
    }

    // These two need a prefix built with Venus (its KosmicKrisp ICD manifest is present).

    @Test("with Venus built, capset 4 is offered with a non-zero max version and size",
          .enabled(if: venusLibrariesPresent))
    func venusCapsetOffered() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let venus = try #require(backend.capsets.first { $0.id == 4 })
        #expect(venus.maxVersion > 0)
        #expect(venus.data.count > 0)
    }

    @Test("with Venus built, a Venus context (capset 4) can be created and destroyed",
          .enabled(if: venusLibrariesPresent))
    func venusContextCreateDestroy() throws {
        let backend = try VirglRendererBackend.open(prefix: gpuDepsPrefix)
        defer { backend.close() }

        let contextID: UInt32 = 40
        #expect(backend.createContext(id: contextID, capsetID: 4, name: "venus-test") == 0)
        backend.destroyContext(id: contextID)
    }
}
