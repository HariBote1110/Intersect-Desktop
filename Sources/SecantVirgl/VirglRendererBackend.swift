import CVirglShim
import Foundation
import Metal
import SecantCore

/// One capset as virglrenderer reports it through `virgl_renderer_get_cap_set`.
struct CapsetQuery: Equatable {
    var id: UInt32
    var maxVersion: UInt32
    var size: UInt32
}

/// Keeps the capsets with a non-zero size, in query order. The query order is
/// QEMU's: VIRGL (1), VIRGL2 (2), then NEPTUNE (7).
func selectCapsets(_ queries: [CapsetQuery]) -> [CapsetQuery] {
    queries.filter { $0.size > 0 }
}

/// virglrenderer behind `GPU3DBackend`, loaded at run time from a prefix directory
/// (`scripts/build-gpu-deps.sh` fills it). Nothing links against the gpu-deps libraries.
///
/// Not thread safe by design: every method, and the `fenceRetired` handler, must run on
/// the one GPU thread. virglrenderer and the EGL context are only touched from there.
public final class VirglRendererBackend: GPU3DBackend {
    /// VIRGL_RENDERER_RENDER_SERVER (1 << 9) and VIRGL_RENDERER_NEPTUNE (1 << 15), from the vendored header.
    private static let renderServerFlag: UInt32 = 1 << 9
    private static let neptuneFlag: UInt32 = 1 << 15
    /// VIRGL_RENDERER_NATIVE_SHARE_TEXTURE (1 << 12), set only when ANGLE exposes the Metal device.
    private static let nativeShareTextureFlag: UInt32 = 1 << 12
    /// VIRGL_RENDERER_THREAD_SYNC: gives a render-server context its fence channel (a pipe on macOS,
    /// which the render server writes when a timeline advances). vrend's own threaded sync needs an
    /// eventfd and stays off here, since macOS has none.
    private static let threadSyncFlag: UInt32 = 1 << 1

    /// Libraries that must exist under the prefix, in the order they are reported when missing.
    private static let requiredLibraries = [
        "lib/libvirglrenderer.dylib",
        "lib/libEGL.dylib",
        "lib/libGLESv2.dylib",
    ]

    /// PIPE_TEXTURE_2D, and the binds QEMU's `virgl_cmd_create_resource_2d` uses
    /// (RENDER_TARGET | SAMPLER_VIEW | SCANOUT).
    private static let texture2D: UInt32 = 2
    private static let bind2D: UInt32 = (1 << 1) | (1 << 3) | (1 << 18)

    /// VIRGL_RENDERER_VENUS (1 << 6): serves the Venus capset (4) through the render server.
    private static let venusFlag: UInt32 = 1 << 6

    /// The capsets asked of the renderer, in the order they are offered to the guest. Venus (4)
    /// reports size 0 unless the renderer was started with Venus, and `selectCapsets` then drops it.
    static let capsetQueryIDs: [UInt32] = [1, 2, 4, 7]

    /// The Vulkan ICD manifest that `scripts/build-gpu-deps.sh` writes when it builds Venus.
    static let venusManifestPath = "share/vulkan/icd.d/kosmickrisp_mesa_icd.json"

    /// Whether `prefix` was built with Venus, judged by its KosmicKrisp ICD manifest.
    static func isVenusCapable(prefix: URL) -> Bool {
        FileManager.default.fileExists(atPath: prefix.appendingPathComponent(venusManifestPath).path)
    }

    /// The renderer's init flags for Secant: RENDER_SERVER | NEPTUNE, plus NATIVE_SHARE_TEXTURE when
    /// ANGLE exposes the Metal device, plus VENUS when it is requested.
    static func initFlags(nativeShareTexture: Bool, venus: Bool = false) -> UInt32 {
        renderServerFlag | neptuneFlag | threadSyncFlag
            | (nativeShareTexture ? nativeShareTextureFlag : 0)
            | (venus ? venusFlag : 0)
    }

    /// Guest iovecs attached to a resource, copied to memory the renderer may keep a pointer to.
    private struct Backing {
        let iovecs: UnsafeMutablePointer<iovec>
        let count: Int

        func free() {
            iovecs.deallocate()
        }
    }

    private var shim: OpaquePointer?
    private var backings: [UInt32: Backing] = [:]
    /// The context each resource is attached to (CTX_ATTACH_RESOURCE). A resource's GL objects
    /// live in that context, so a readback has to go through it, not through context 0.
    private var attachedContexts: [UInt32: UInt32] = [:]

    public private(set) var capsets: [GPUCapset] = []
    /// True when virglrenderer was started with NATIVE_SHARE_TEXTURE, so scanout resources are MTLTextures.
    public private(set) var sharesScanoutTextures = false
    /// The Metal command queue for readbacks, made on first use from the renderer's MTLDevice.
    private var commandQueue: MTLCommandQueue?
    /// The shared buffer that the Metal readback copies into. It is kept between reads and replaced
    /// only by a larger one, when a read needs more bytes. Only the GPU thread uses it.
    private(set) var readBuffer: MTLBuffer?
    /// The command bytes of the last `submit3D`, kept for reuse. Only the GPU thread uses it.
    private var submitScratch: [UInt8] = []
    /// Whether the last `readPixels` went through the resource's Metal texture.
    public private(set) var lastReadUsedMetal = false
    /// With SECANT_GPU3D_TRACE set, the read path last reported for each resource (reported on change).
    private var reportedReadPaths: [UInt32: Bool] = [:]
    private static let traceEnabled: Bool = {
        let value = ProcessInfo.processInfo.environment["SECANT_GPU3D_TRACE"] ?? ""
        return !value.isEmpty && value != "0"
    }()
    public var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)?

    /// The alignment a blob's host pointer must have: the VM's IPA granule (see `BlobMapGranule`).
    private let blobMapGranule: UInt64

    /// The scanout handles made for blobs, per resource: the pointer the shim made. The shim
    /// keeps the type virglrenderer gave it. Only the GPU thread uses it.
    private var blobScanoutHandles: [UInt32: UnsafeMutableRawPointer] = [:]

    private init(shim: OpaquePointer, blobMapGranule: UInt64) {
        self.shim = shim
        self.blobMapGranule = blobMapGranule
    }

    deinit {
        close()
    }

    /// Opens the renderer from `prefix` (a directory with `lib/` and `libexec/`) and starts it.
    /// - Parameter blobMapGranule: The granule a blob's host pointer must be aligned to, which
    ///   the VM maps it with (`BlobMapGranule`).
    public static func open(prefix: URL, blobMapGranule: UInt64 = BlobMapGranule.sixteenKiB) throws -> VirglRendererBackend {
        // The render server is a child process and inherits these DXMT switches from this environment.
        DXMTTuningDefaults.apply()
        for name in requiredLibraries {
            let path = prefix.appendingPathComponent(name).path
            if !FileManager.default.fileExists(atPath: path) {
                throw VirglBackendError.missingLibrary(path: path)
            }
        }

        guard isVenusCapable(prefix: prefix) else {
            return try start(prefix: prefix, blobMapGranule: blobMapGranule, venus: false)
        }
        do {
            return try start(prefix: prefix, blobMapGranule: blobMapGranule, venus: true)
        } catch VirglBackendError.initFailure(let rc) {
            // virglrenderer cleans up after a failed init, so the second start is a clean one.
            FileHandle.standardError.write(Data("gpu3d: Venus init failed (rc \(rc)); continuing with capsets 1, 2 and 7\n".utf8))
            return try start(prefix: prefix, blobMapGranule: blobMapGranule, venus: false)
        }
    }

    /// Loads the libraries from `prefix` and starts the renderer with or without Venus.
    private static func start(prefix: URL, blobMapGranule: UInt64, venus: Bool) throws -> VirglRendererBackend {
        var handle: OpaquePointer?
        var message = [CChar](repeating: 0, count: 512)
        let rc = vshim_open(prefix.path, &handle, &message, message.count)
        let text = String(decoding: message.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard rc == 0, let handle else {
            if rc == -2 {
                throw VirglBackendError.eglFailure(text)
            }
            throw VirglBackendError.libraryLoadFailed(text)
        }

        let backend = VirglRendererBackend(shim: handle, blobMapGranule: blobMapGranule)
        let nativeShare = vshim_has_native_device(handle) != 0
        let flags = initFlags(nativeShareTexture: nativeShare, venus: venus)
        let userPointer = Unmanaged.passUnretained(backend).toOpaque()
        let initRC = vshim_init(handle, flags, { user, contextID, ringIndex, fenceID, isContextFence in
            guard let user else { return }
            let renderer = Unmanaged<VirglRendererBackend>.fromOpaque(user).takeUnretainedValue()
            renderer.fenceRetired?(isContextFence != 0 ? contextID : nil,
                                   UInt8(truncatingIfNeeded: ringIndex), fenceID)
        }, userPointer)
        guard initRC == 0 else {
            backend.close()
            throw VirglBackendError.initFailure(rc: initRC)
        }
        backend.capsets = backend.queryCapsets()
        backend.sharesScanoutTextures = nativeShare
        return backend
    }

    /// Releases the renderer, EGL and the libraries. Safe to call more than once.
    public func close() {
        guard let shim else { return }
        // The scanout handles go before the renderer is closed.
        for resourceID in blobScanoutHandles.keys {
            releaseScanoutTexture(resourceID: resourceID)
        }
        self.shim = nil
        vshim_close(shim)
        for backing in backings.values {
            backing.free()
        }
        backings.removeAll()
    }

    // MARK: - Capsets

    private func queryCapsets() -> [GPUCapset] {
        guard let shim else { return [] }
        let queries = Self.capsetQueryIDs.map { id -> CapsetQuery in
            var maxVersion: UInt32 = 0
            var size: UInt32 = 0
            vshim_get_cap_set(shim, id, &maxVersion, &size)
            return CapsetQuery(id: id, maxVersion: maxVersion, size: size)
        }
        return selectCapsets(queries).map { query in
            GPUCapset(id: query.id, maxVersion: query.maxVersion,
                      data: fillCaps(id: query.id, version: query.maxVersion, size: Int(query.size)))
        }
    }

    private func fillCaps(id: UInt32, version: UInt32, size: Int) -> [UInt8] {
        guard let shim else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.withUnsafeMutableBytes { raw in
            vshim_fill_caps(shim, id, version, raw.baseAddress)
        }
        return bytes
    }

    public func capsetData(id: UInt32, version: UInt32) -> [UInt8]? {
        guard let capset = capsets.first(where: { $0.id == id }), capset.maxVersion == version else {
            return nil
        }
        return fillCaps(id: id, version: version, size: capset.data.count)
    }

    // MARK: - Contexts and resources

    public func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32 {
        guard let shim else { return -ENODEV }
        return name.withCString { vshim_context_create(shim, id, capsetID, $0) }
    }

    public func destroyContext(id: UInt32) {
        guard let shim else { return }
        vshim_context_destroy(shim, id)
    }

    public func attachResource(context: UInt32, resource: UInt32) {
        guard let shim else { return }
        vshim_ctx_attach_resource(shim, Int32(bitPattern: context), Int32(bitPattern: resource))
        attachedContexts[resource] = context
    }

    public func detachResource(context: UInt32, resource: UInt32) {
        guard let shim else { return }
        vshim_ctx_detach_resource(shim, Int32(bitPattern: context), Int32(bitPattern: resource))
        if attachedContexts[resource] == context {
            attachedContexts.removeValue(forKey: resource)
        }
    }

    public func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32 {
        guard let shim else { return -ENODEV }
        return vshim_resource_create(shim, arguments.resourceID, arguments.target, arguments.format,
                                     arguments.bind, arguments.width, arguments.height, arguments.depth,
                                     arguments.arraySize, arguments.lastLevel, arguments.samples,
                                     arguments.flags)
    }

    public func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 {
        guard let shim else { return -ENODEV }
        return vshim_resource_create(shim, resourceID, Self.texture2D, format, Self.bind2D,
                                     width, height, 1, 1, 0, 0, 0)
    }

    public func unrefResource(_ resourceID: UInt32) {
        guard let shim else { return }
        // A scanout handle of the resource goes with it.
        releaseScanoutTexture(resourceID: resourceID)
        vshim_resource_unref(shim, resourceID)
        attachedContexts.removeValue(forKey: resourceID)
        // The renderer no longer uses the resource, so its copy of the iovecs can go.
        backings.removeValue(forKey: resourceID)?.free()
    }

    public func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32 {
        guard let shim else { return -ENODEV }
        backings.removeValue(forKey: resourceID)?.free()
        let backing = makeBacking(iovecs)
        let rc = vshim_resource_attach_iov(shim, Int32(bitPattern: resourceID), backing.iovecs,
                                           Int32(backing.count))
        if rc != 0 {
            backing.free()
            return rc
        }
        backings[resourceID] = backing
        return 0
    }

    public func detachBacking(resourceID: UInt32) {
        guard let shim, let backing = backings.removeValue(forKey: resourceID) else { return }
        var returned: UnsafeMutablePointer<iovec>?
        var count: Int32 = 0
        vshim_resource_detach_iov(shim, Int32(bitPattern: resourceID), &returned, &count)
        backing.free()
    }

    private func makeBacking(_ iovecs: [GPUHostIOVec]) -> Backing {
        let storage = UnsafeMutablePointer<iovec>.allocate(capacity: max(iovecs.count, 1))
        for (index, iovec) in iovecs.enumerated() {
            storage[index] = Darwin.iovec(iov_base: iovec.base, iov_len: iovec.length)
        }
        return Backing(iovecs: storage, count: iovecs.count)
    }

    /// Calls `body` with the resource's attached backing, or with no iovecs when it has none.
    private func withBacking<T>(_ resourceID: UInt32, _ body: (UnsafeMutablePointer<iovec>?, UInt32) -> T) -> T {
        guard let backing = backings[resourceID] else {
            return body(nil, 0)
        }
        return body(backing.iovecs, UInt32(backing.count))
    }

    // MARK: - Transfers and commands

    public func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32 {
        guard let shim else { return -ENODEV }
        var box = Self.box(arguments.box)
        return withBacking(arguments.resourceID) { iov, count in
            vshim_transfer_write_iov(shim, arguments.resourceID, arguments.context, arguments.level,
                                     arguments.stride, arguments.layerStride, &box, arguments.offset,
                                     iov, count)
        }
    }

    public func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32 {
        guard let shim else { return -ENODEV }
        var box = Self.box(arguments.box)
        return withBacking(arguments.resourceID) { iov, count in
            vshim_transfer_read_iov(shim, arguments.resourceID, arguments.context, arguments.level,
                                    arguments.stride, arguments.layerStride, &box, arguments.offset,
                                    iov, count)
        }
    }

    public func submit3D(context: UInt32, commands: UnsafeRawBufferPointer) -> Int32 {
        guard let shim else { return -ENODEV }
        guard commands.count % 4 == 0 else { return -EINVAL }
        // virgl_renderer_submit_cmd takes a non-const buffer, so the command bytes are copied once
        // into a scratch that is kept between calls (the copy is not a new allocation per call).
        submitScratch.removeAll(keepingCapacity: true)
        submitScratch.append(contentsOf: commands)
        return submitScratch.withUnsafeMutableBytes { raw in
            vshim_submit_cmd(shim, raw.baseAddress, Int32(bitPattern: context), Int32(commands.count / 4))
        }
    }

    public func submit3D(context: UInt32, commands: UnsafeMutableRawBufferPointer) -> Int32 {
        guard let shim else { return -ENODEV }
        guard commands.count % 4 == 0 else { return -EINVAL }
        return vshim_submit_cmd(shim, commands.baseAddress, Int32(bitPattern: context), Int32(commands.count / 4))
    }

    private static func box(_ box: GPUBox) -> vshim_box_t {
        vshim_box_t(x: box.x, y: box.y, z: box.z, width: box.width, height: box.height, depth: box.depth)
    }

    // MARK: - Blobs

    public func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32 {
        guard let shim else { return -ENODEV }
        backings.removeValue(forKey: arguments.resourceID)?.free()
        let backing: Backing? = iovecs.isEmpty ? nil : makeBacking(iovecs)
        let rc = vshim_resource_create_blob(shim, arguments.resourceID, arguments.context,
                                            arguments.blobMemory, arguments.blobFlags, arguments.blobID,
                                            arguments.size, backing?.iovecs,
                                            UInt32(backing?.count ?? 0))
        if rc != 0 {
            backing?.free()
            return rc
        }
        if let backing {
            backings[arguments.resourceID] = backing
        }
        return 0
    }

    public func mapBlob(resourceID: UInt32) -> GPUBlobMapping? {
        guard let shim else { return nil }
        var pointer: UnsafeMutableRawPointer?
        var size: UInt64 = 0
        guard vshim_resource_map(shim, resourceID, &pointer, &size) == 0, let pointer else { return nil }
        // The hypervisor maps the pointer in granules. Refusing here turns the guest's
        // MAP_BLOB into an error instead of an OK_MAP_INFO for memory that cannot be mapped.
        guard UInt64(UInt(bitPattern: pointer)) % blobMapGranule == 0 else {
            _ = vshim_resource_unmap(shim, resourceID)
            return nil
        }
        // A blob with no cache mode has no map info (virglrenderer answers EINVAL), but its
        // pointer is valid for host reads, so the mapping is returned with map info 0 and the
        // device decides. Returning nil here would leave the resource mapped in virglrenderer,
        // and every later map of it would then fail.
        var mapInfo: UInt32 = 0
        if vshim_resource_get_map_info(shim, resourceID, &mapInfo) != 0 {
            mapInfo = 0
        }
        return GPUBlobMapping(pointer: pointer, size: size, mapInfo: mapInfo)
    }

    public func unmapBlob(resourceID: UInt32) -> Int32 {
        guard let shim else { return -ENODEV }
        return vshim_resource_unmap(shim, resourceID)
    }

    // MARK: - Fences and display

    public func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32 {
        guard let shim else { return -ENODEV }
        if let context {
            return vshim_context_create_fence(shim, context, UInt32(ringIndex), fenceID)
        }
        return vshim_create_fence(shim, fenceID)
    }

    public func fenceDescriptor(context: UInt32?) -> Int32 {
        guard let shim, let context else { return -1 }
        return vshim_context_poll_fd(shim, context)
    }

    public func poll() {
        guard let shim else { return }
        vshim_poll(shim)
    }

    /// True when the resource has a Metal texture, which is what a scanout with NATIVE_SHARE_TEXTURE gets.
    public func hasMetalTexture(resourceID: UInt32) -> Bool {
        guard let shim else { return false }
        return vshim_resource_metal_texture(shim, resourceID) != nil
    }

    public func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                           stride: Int, destination: UnsafeMutableRawPointer) -> Bool {
        guard let shim else { return false }
        if let texturePointer = vshim_resource_metal_texture(shim, resourceID),
           let device = vshim_metal_device(shim) {
            let texture = Unmanaged<MTLTexture>.fromOpaque(texturePointer).takeUnretainedValue()
            let metalDevice = Unmanaged<MTLDevice>.fromOpaque(device).takeUnretainedValue()
            if readPixelsThroughMetal(texture: texture, device: metalDevice, width: width, height: height,
                                      stride: stride, destination: destination) {
                noteReadPath(resourceID: resourceID, metal: true)
                return true
            }
        }
        noteReadPath(resourceID: resourceID, metal: false)
        var iov = Darwin.iovec(iov_base: destination, iov_len: stride * Int(height))
        var box = vshim_box_t(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
        let context = attachedContexts[resourceID] ?? 0
        let rc = withUnsafeMutablePointer(to: &iov) { iovPointer in
            vshim_transfer_read_iov(shim, resourceID, context, 0, UInt32(stride), 0, &box, 0, iovPointer, 1)
        }
        return rc == 0
    }

    /// The Metal texture of the scanout, or nil when the renderer cannot share it.
    ///
    /// A 3D resource (layout nil): the Metal texture of the resource itself, which belongs to
    /// the resource and is not released here.
    ///
    /// A blob (layout given): a handle made for the scanout. It is remembered per resource and
    /// released by `releaseScanoutTexture`.
    public func scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?) -> AnyObject? {
        guard let shim else { return nil }
        if let layout {
            // A handle per resource: the old one is released, so the renderer holds one at a time.
            if let previous = blobScanoutHandles.removeValue(forKey: resourceID) {
                vshim_release_scanout_texture(shim, previous)
            }
            let pointer = vshim_scanout_texture(shim, resourceID, 1, layout.width, layout.height,
                                                layout.format, layout.stride, layout.offset)
            guard let pointer else { return nil }
            blobScanoutHandles[resourceID] = pointer
            return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
        }
        let pointer = vshim_scanout_texture(shim, resourceID, 0, 0, 0, 0, 0, 0)
        guard let pointer else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    }

    /// Releases the scanout handle the backend made for the resource, if it made one.
    public func releaseScanoutTexture(resourceID: UInt32) {
        guard let shim, let handle = blobScanoutHandles.removeValue(forKey: resourceID) else { return }
        vshim_release_scanout_texture(shim, handle)
    }

    private func noteReadPath(resourceID: UInt32, metal: Bool) {
        lastReadUsedMetal = metal
        guard Self.traceEnabled, reportedReadPaths[resourceID] != metal else { return }
        reportedReadPaths[resourceID] = metal
        FileHandle.standardError.write(Data("gpu3d: READ path=\(metal ? "metal" : "gl") res=\(resourceID)\n".utf8))
    }

    /// The readback buffer, of at least `length` bytes: the kept one when it is large enough.
    private func sharedReadBuffer(device: MTLDevice, length: Int) -> MTLBuffer? {
        if let readBuffer, readBuffer.length >= length {
            return readBuffer
        }
        readBuffer = device.makeBuffer(length: length, options: .storageModeShared)
        return readBuffer
    }

    /// Copies the texture into a shared buffer with a blit, then copies the rows out. GL work on
    /// the texture is finished first (glFinish on the current context), since ANGLE's own queue
    /// writes it.
    private func readPixelsThroughMetal(texture: MTLTexture, device: MTLDevice, width: UInt32, height: UInt32,
                                        stride: Int, destination: UnsafeMutableRawPointer) -> Bool {
        guard let shim else { return false }
        let length = stride * Int(height)
        if commandQueue == nil {
            commandQueue = device.makeCommandQueue()
        }
        guard let queue = commandQueue,
              let buffer = sharedReadBuffer(device: device, length: length),
              let commands = queue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else {
            return false
        }
        vshim_gl_finish(shim)
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: Int(width), height: Int(height), depth: 1),
                  to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: length)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return false }
        memcpy(destination, buffer.contents(), length)
        return true
    }
}
