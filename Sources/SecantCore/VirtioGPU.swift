import Foundation
import Synchronization

/// The hardware cursor as the guest last set it.
public struct GPUCursorSnapshot: Sendable {
    /// The resource the image was copied from; 0 when the cursor is hidden.
    public var resourceID: UInt32
    /// Position in scanout pixels: the point the pointer is at, not the image's corner.
    public var x: Int
    public var y: Int
    public var hotX: Int
    public var hotY: Int
    /// False after `UPDATE_CURSOR` with resource 0, or while the resource is missing.
    public var visible: Bool
    public var width: Int
    public var height: Int
    /// Changes whenever the image changes: an `UPDATE_CURSOR`, or a transfer to the cursor resource.
    public var generation: UInt64
    /// `width × height × 4` bytes, BGRA, top row first, stride `width × 4`. Alpha is the
    /// resource's own, or 255 when the resource's format has none.
    public var pixels: [UInt8]
}

/// Backend for a virtio GPU device (virtio 1.2 specification, section 5.7): one
/// scanout and no EDID. In its 2D form it offers no 3D and no capsets. With a
/// `GPU3DConfiguration` it offers the 3D feature bits and serves the capsets of that
/// configuration. With a `GPU3DConfiguration.backend` the 3D commands go to that backend on
/// one GPU thread (see VirtioGPU3D.swift); without one they are refused.
///
/// In 2D form the device offers no feature bits beyond those the transport adds. Two queues
/// are served: the control queue (0), which carries the 2D commands, and the cursor
/// queue (1), whose commands keep the cursor's image and position for the display,
/// which draws the cursor over the frame.
///
/// Each resource keeps a host copy of its pixels in the format the driver created
/// it with. `TRANSFER_TO_HOST_2D` copies the rectangle from the guest pages named by
/// the resource's backing entries, and `snapshotRGBA()` converts the scanout area
/// to RGBA8 for the operator-facing frame and the screenshots.
///
/// The model is thread safe: the vCPU thread serves the queues while the screenshot
/// path reads the frame from another thread. Every piece of state is guarded by a
/// lock.
public final class VirtioGPU: VirtioDeviceBackend, @unchecked Sendable {
    /// Queue indices (virtio 1.2, 5.7.2).
    enum Queue {
        static let control = 0
        static let cursor = 1
    }

    /// Control queue command types (virtio 1.2, 5.7.6.8).
    enum Command {
        static let getDisplayInfo: UInt32 = 0x0100
        static let getCapsetInfo: UInt32 = 0x0108
        static let getCapset: UInt32 = 0x0109
        static let resourceCreate2D: UInt32 = 0x0101
        static let resourceUnref: UInt32 = 0x0102
        static let setScanout: UInt32 = 0x0103
        static let resourceFlush: UInt32 = 0x0104
        static let transferToHost2D: UInt32 = 0x0105
        static let resourceAttachBacking: UInt32 = 0x0106
        static let resourceDetachBacking: UInt32 = 0x0107
        static let updateCursor: UInt32 = 0x0300
        static let moveCursor: UInt32 = 0x0301
        static let ctxCreate: UInt32 = 0x0200
        static let ctxDestroy: UInt32 = 0x0201
        static let ctxAttachResource: UInt32 = 0x0202
        static let ctxDetachResource: UInt32 = 0x0203
        static let resourceCreate3D: UInt32 = 0x0204
        static let transferToHost3D: UInt32 = 0x0205
        static let transferFromHost3D: UInt32 = 0x0206
        static let submit3D: UInt32 = 0x0207
        static let resourceMapBlob: UInt32 = 0x0208
        static let resourceUnmapBlob: UInt32 = 0x0209
        static let resourceCreateBlob: UInt32 = 0x010c
        static let setScanoutBlob: UInt32 = 0x010d
    }

    /// Response types (virtio 1.2, 5.7.6.7).
    enum Response {
        static let okNoData: UInt32 = 0x1100
        static let okDisplayInfo: UInt32 = 0x1101
        static let okCapsetInfo: UInt32 = 0x1102
        static let okCapset: UInt32 = 0x1103
        static let okMapInfo: UInt32 = 0x1105
        static let errorUnspecified: UInt32 = 0x1200
        static let errorOutOfMemory: UInt32 = 0x1201
        static let errorInvalidScanout: UInt32 = 0x1202
        static let errorInvalidResource: UInt32 = 0x1203
        static let errorInvalidParameter: UInt32 = 0x1205
    }

    /// Pixel formats (virtio 1.2, 5.7.6.8). Only the 32 bit formats are accepted.
    enum Format {
        static let b8g8r8a8: UInt32 = 1
        static let b8g8r8x8: UInt32 = 2
        static let a8r8g8b8: UInt32 = 3
        static let x8r8g8b8: UInt32 = 4
        static let r8g8b8a8: UInt32 = 67
        static let x8b8g8r8: UInt32 = 68
        static let a8b8g8r8: UInt32 = 121
        static let r8g8b8x8: UInt32 = 134
    }

    /// `VIRTIO_GPU_FLAG_FENCE`: the reply has to echo the fence.
    static let flagFence: UInt32 = 1

    /// `VIRTIO_GPU_FLAG_INFO_RING_IDX`: the fence is on the ring named by `ring_idx`.
    static let flagInfoRingIndex: UInt32 = 2

    /// `VIRTIO_GPU_BLOB_MEM_GUEST`: the blob is guest memory named by its entries.
    static let blobMemGuest: UInt32 = 1

    /// `VIRTIO_GPU_EVENT_DISPLAY`: the display configuration has changed.
    static let eventDisplay: UInt32 = 1

    /// Size of `virtio_gpu_ctrl_hdr`.
    static let headerSize = 24

    /// Size of `struct virtio_gpu_display_one`, one per scanout in the reply.
    static let displayOneSize = 24

    /// Number of scanouts the device reports in `GET_DISPLAY_INFO`.
    static let scanoutLimit = 16

    /// Largest request the device will copy out of guest memory. Every command is
    /// far smaller; anything bigger is answered with an error.
    static let maximumRequestBytes = 1 << 20

    /// Largest frame the device will allocate for one resource.
    static let maximumResourceBytes: UInt64 = 256 << 20

    /// Feature bits offered in 3D mode: VIRTIO_GPU_F_VIRGL (0),
    /// VIRTIO_GPU_F_RESOURCE_BLOB (3) and VIRTIO_GPU_F_CONTEXT_INIT (4).
    static let threeDFeatures: UInt64 = (1 << 0) | (1 << 3) | (1 << 4)

    /// Largest number of backing entries accepted by one attach request.
    static let maximumBackingEntries: UInt32 = 16_384

    /// One guest-physical range of a resource's backing store.
    struct BackingRange {
        var address: UInt64
        var length: Int
    }

    /// A 2D resource: its format, size, backing store and host pixel copy. It is a
    /// class so that a transfer writes `pixels` in place; a struct copy would make
    /// every transfer copy the whole resource first.
    final class Resource {
        let format: UInt32
        let width: Int
        let height: Int
        var backing: [BackingRange] = []
        /// `width × height × 4` bytes in the resource's own format, stride `width × 4`.
        var pixels: [UInt8]
        /// Set once the pixels came from the backend's `readPixels`: they are BGRA whatever the format.
        var bgraPixels = false

        init(format: UInt32, width: Int, height: Int, pixels: [UInt8]) {
            self.format = format
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }

    /// The area of a resource that scanout 0 shows.
    struct Scanout {
        var resourceID: UInt32
        var x: Int
        var y: Int
        var width: Int
        var height: Int
    }

    /// A rectangle as the commands carry it: x, y, width, height (virtio 1.2, 5.7.6.8).
    struct Rect {
        var x: UInt32
        var y: UInt32
        var width: UInt32
        var height: UInt32
    }

    let memory: GuestMemory
    /// The size scanout 0 reports; changed by `requestDisplaySize`. Guarded by `lock`.
    var preferredWidth: UInt32
    /// See `preferredWidth`. Guarded by `lock`.
    var preferredHeight: UInt32
    /// The capsets served in 3D mode; nil in 2D mode.
    let threeD: GPU3DConfiguration?

    /// Guards every mutable property below.
    let lock = NSLock()
    /// The shared memory region id the 3D device declares: `VIRTIO_GPU_SHM_ID_HOST_VISIBLE`.
    public static let hostVisibleRegionID: UInt8 = 1
    /// Guest-physical base of the host visible region, or nil while BAR 4 is not
    /// decoded. Guarded by `lock`.
    var hostVisibleBase: UInt64?
    var resources: [UInt32: Resource] = [:]
    var scanout: Scanout?
    /// Whether the current scanout has received a transfer to its resource since it
    /// was set. Until then the scanout holds nothing the guest drew, so a frame of it
    /// would be blank.
    var scanoutHasContent = false
    /// Number of `RESOURCE_FLUSH` commands that touched the scanout resource.
    var flushes = 0
    /// Set by a `RESOURCE_FLUSH` of the scanout resource; taken once the lock is released.
    var scanoutFlushPending = false
    /// See `onScanoutFlush`. Guarded by `lock`.
    var scanoutFlushHandler: (@Sendable () -> Void)?
    /// The hardware cursor; nil until the guest first sends one.
    var cursor: GPUCursorSnapshot?
    /// Set when the cursor changed; taken once the lock is released.
    var cursorChangePending = false
    /// See `onCursorChange`. Guarded by `lock`.
    var cursorChangeHandler: (@Sendable () -> Void)?
    /// Commands seen, by type, since the device was last reset.
    var commandCounts: [UInt32: Int] = [:]
    /// Commands and scanout frames since the device was created: not cleared by a reset,
    /// so the console summary still shows them when the guest resets the device at shutdown.
    var totalCommandCounts: [UInt32: Int] = [:]
    var totalFlushes = 0
    /// Device resets since creation, and the size of the last scanout set.
    var resetCount = 0
    var lastScanoutSize: String?
    /// Fences the device created and the ones it completed, since creation.
    var fencesCreated = 0
    var fencesRetired = 0
    /// Create-to-retire times of the fences retired since creation. Guarded by `lock`.
    var fenceLatency = FenceLatency()
    /// See `commandTrace`. Guarded by `lock`.
    var tracer: GPUCommandTrace?
    /// Lock-free mirror of `tracer != nil` so the GPU hot path skips taking `lock` when tracing is off.
    let hasCommandTrace = Atomic<Bool>(false)
    /// `events_read`: bits raised by the device and cleared by the driver. Guarded by `lock`.
    var eventsRead: UInt32 = 0
    /// Raises the configuration interrupt; set by the transport. Called with `lock` released.
    /// Guarded by `lock`.
    var configurationSignal: (() -> Void)?
    /// The 3D control request being served, kept for reuse so that each request needs no new
    /// array. Only the GPU thread touches it.
    var requestScratch: [UInt8] = []

    /// The capacity of the request scratch, in bytes; it stays the same once the largest request
    /// has been served.
    var requestScratchCapacity: Int {
        requestScratch.capacity
    }

    // MARK: 3D with a backend (see VirtioGPU3D.swift)

    /// The renderer that serves the 3D commands; nil without one. Set once, while the device
    /// is created, and read on the GPU thread after that.
    var backend: GPU3DBackend?
    /// The capsets served: the backend's list when there is a backend, else the configuration's.
    /// Set once, while the device is created.
    var capsetList: [GPUCapset]
    /// The GPU thread; nil without a backend.
    var worker: GPU3DWorker?
    /// The safety-timeout polls and the fences they retired (see `MissedWakeLog`). Written on the
    /// GPU thread under `lock`, read by `summary()`.
    var missedWakes = MissedWakeLog()
    /// The capset of each context, from `CTX_CREATE`, for the missed-wake log. GPU thread only.
    var contextCapsets: [UInt32: UInt32] = [:]
    /// The context and descriptor of each entry the last `pendingFenceDescriptors` returned, in
    /// the same order. GPU thread only.
    var watchedDescriptors: [(context: UInt32?, descriptor: Int32)] = []
    /// Scratch buffers reused on the GPU thread to avoid per-wait and per-retirement allocations.
    var pendingFenceContextsScratch: [UInt32?] = []
    var pendingFenceDescriptorsScratch: [Int32] = []
    var retiredDurationsScratch: [UInt64] = []
    var retiredFencesScratch: [PendingFence] = []
    /// Guards `controlQueue` and `usedRingSignal`, which the vCPU and the GPU thread share.
    let threadLock = NSLock()
    /// The control queue as the transport last handed it over. Guarded by `threadLock`.
    var controlQueue: VirtQueue?
    /// Tells the transport that the used ring of a queue was filled. Guarded by `threadLock`.
    var usedRingSignal: ((Int) -> Void)?
    /// Fenced control chains waiting for their fence. Only the GPU thread touches it.
    var pendingFences: [PendingFence] = []
    /// Fence retirements from the backend, waiting for the GPU thread. Guarded by `retirementLock`.
    var retirements: [FenceRetirement] = []
    let retirementLock = NSLock()
    /// Contexts created on the backend, for the release after a reset. Guarded by `lock`.
    var contextIDs: Set<UInt32> = []
    /// Blob resources, and the blobs mapped into the host visible region. Guarded by `lock`.
    var blobs: [UInt32: BlobResource] = [:]
    var blobMappings: [UInt32: BlobMapping] = [:]
    /// Host-only mappings of blobs that a blob scanout reads and the guest has not mapped.
    /// At most one live backend mapping exists per blob: a guest map takes over the host one.
    /// Guarded by `lock`.
    var blobHostMappings: [UInt32: GPUBlobMapping] = [:]
    /// The scanout of `SET_SCANOUT_BLOB`, if one is set. Guarded by `lock`.
    var blobScanout: BlobScanout?
    /// The last `BLOB_SCANOUT` trace line, so that a line is written when the source changes.
    /// Guarded by `lock`.
    var blobScanoutTraceKey: String?
    /// Blobs whose first mapping bytes were traced. Guarded by `lock`.
    var blobHeadLogged: Set<UInt32> = []
    /// See `blobMapped`. Guarded by `lock`.
    var blobMappedHandler: ((_ offset: UInt64, _ mapping: GPUBlobMapping?) -> Void)?
    /// Set by a map or unmap; taken once the lock is released. Guarded by `lock`.
    var blobMappedPending: (offset: UInt64, mapping: GPUBlobMapping?)?

    /// The texture of the shown resource, published for the display to read from any thread.
    let scanoutSlot = GPUScanoutTextureSlot()
    /// A cached Metal scanout texture handle for a blob resource, keyed by resource ID so that
    /// swapchain flips reuse handles instead of recreating them on every frame.
    struct CachedBlobScanoutTexture {
        var layout: GPUScanoutLayout
        var texture: AnyObject
        var lastUsedOrder: UInt64
    }
    /// Maximum number of blob scanout handles cached at once (fits well inside vshim's 16 slots).
    static let blobScanoutTextureCacheLimit = 8
    /// Cached blob scanout handles by resource ID. Guarded by `lock`.
    var blobScanoutTextureCache: [UInt32: CachedBlobScanoutTexture] = [:]
    /// Monotonic counter for LRU eviction of `blobScanoutTextureCache`. Guarded by `lock`.
    var blobScanoutTextureUseOrder: UInt64 = 0
    /// The resource the slot shows, and the layout it was made for: a different resource or
    /// layout needs a new texture. Guarded by `lock`.
    var scanoutTextureResource: UInt32?
    var scanoutTextureLayout: GPUScanoutLayout?
    /// Whether a texture of the shown resource is published: the host copy of the frame is then
    /// made on demand, when someone asks for it. Guarded by `lock`.
    var scanoutTexturePublished = false
    /// Whether the host copy of the shown frame is stale: a flush changed the frame that the
    /// texture holds, so a capture has to copy it again. Guarded by `lock`.
    var scanoutFrameStale = false

    /// Creates the device. `width` and `height` are the preferred size reported by
    /// `GET_DISPLAY_INFO` for scanout 0. A non-nil `threeD` makes it a 3D device with
    /// those capsets; nil keeps the 2D device. With `threeD.makeBackend` (and no `backend`)
    /// the renderer is made on the GPU thread, and this returns only after it is made: a
    /// throw from the factory is thrown from here.
    public init(width: UInt32, height: UInt32, memory: GuestMemory, threeD: GPU3DConfiguration? = nil) throws {
        self.preferredWidth = width
        self.preferredHeight = height
        self.memory = memory
        self.threeD = threeD
        self.backend = threeD?.backend
        self.capsetList = threeD?.backend?.capsets ?? threeD?.capsets ?? []
        if let backend {
            let worker = makeWorker()
            self.worker = worker
            connectRetirements(to: backend)
            worker.start()
        } else if let makeBackend = threeD?.makeBackend {
            let worker = makeWorker()
            self.worker = worker
            worker.start()
            do {
                try worker.runAndWait { [self] in try self.openRenderer(makeBackend) }
            } catch {
                worker.stop()
                self.worker = nil
                throw error
            }
        }
    }

    /// Runs on the GPU thread, from `init`, before the device serves anything. The state is
    /// published here, on that thread, so the thread's own later calls see it in order.
    private func openRenderer(_ makeBackend: @Sendable () throws -> any GPU3DBackend) throws {
        let made = try makeBackend()
        backend = made
        capsetList = made.capsets
        connectRetirements(to: made)
    }

    /// The GPU thread's worker: it serves the control queue and waits on the pending fences'
    /// descriptors (see `GPU3DWorker`).
    private func makeWorker() -> GPU3DWorker {
        GPU3DWorker(descriptors: { [weak self] in self?.pendingFenceDescriptors() ?? [] },
                    serve: { [weak self] in self?.serveGPUThread() ?? false })
    }

    /// Routes the backend's fence retirements to the GPU thread's queue.
    private func connectRetirements(to backend: GPU3DBackend) {
        backend.fenceRetired = { [weak self] context, ringIndex, fenceID in
            self?.recordRetirement(context: context, ringIndex: ringIndex, fenceID: fenceID)
        }
    }

    deinit {
        worker?.stop()
    }

    // MARK: - VirtioDeviceBackend

    public var deviceType: UInt16 { 16 } // VIRTIO_ID_GPU

    public var deviceFeatures: UInt64 { threeD == nil ? 0 : Self.threeDFeatures }

    /// A 3D device declares the host visible region; a 2D device has none.
    public var sharedMemoryRegions: [VirtioSharedMemoryRegion] {
        guard let threeD else { return [] }
        return [VirtioSharedMemoryRegion(id: Self.hostVisibleRegionID, size: threeD.hostVisibleSize)]
    }

    /// Records the new base, then tells `blobMapped` about every mapping: unmapped from the
    /// old base (if it had one) and mapped at the new base (if it has one). Runs on the
    /// thread that moved the BAR; the hook runs outside the device lock.
    public func sharedMemoryBaseChanged(id: UInt8, base: UInt64?) {
        guard id == Self.hostVisibleRegionID else { return }
        lock.lock()
        let previous = hostVisibleBase
        guard previous != base else {
            lock.unlock()
            return
        }
        hostVisibleBase = base
        let moved = blobMappings.values.map { ($0.offset, $0.mapping) }
        let handler = blobMappedHandler
        lock.unlock()

        guard let handler else { return }
        for (offset, mapping) in moved {
            if previous != nil { handler(offset, nil) }
            if base != nil { handler(offset, mapping) }
        }
    }

    /// The guest-physical base of the host visible region, or nil when it is not mapped.
    public var hostVisibleBaseAddress: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return hostVisibleBase
    }

    /// Display controller, subclass 0x80 (other). Windows and edk2 match the device by
    /// its vendor and device IDs, so the subclass only tells the bus what the function is.
    public var pciClassCode: UInt32 { 0x03_80_00 }

    // The subsystem ID is left at the transport's 0x1100: edk2 binds the GPU only with
    // that value (a run with 0x0010 got no commands at all).

    public var queueCount: Int { 2 }

    public var maxQueueSize: UInt16 { 256 }

    /// Reads `struct virtio_gpu_config` (virtio 1.2, 5.7.4): `events_read`,
    /// `events_clear`, `num_scanouts` and `num_capsets`. `events_clear` reads as zero.
    public func readConfig(offset: Int, size: Int) -> UInt64 {
        guard offset >= 0, size > 0, size <= 8 else { return 0 }
        lock.lock()
        let words: [UInt32] = [eventsRead, 0, 1, UInt32(capsetList.count)]
        lock.unlock()

        var value: UInt64 = 0
        for index in 0..<size {
            let byteOffset = offset + index
            guard byteOffset < 16 else { break }
            let shift = UInt32(byteOffset % 4) * 8
            let byte = UInt8(truncatingIfNeeded: words[byteOffset / 4] >> shift)
            value |= UInt64(byte) << (UInt64(index) * 8)
        }
        return value
    }

    /// Only `events_clear` is writable: each bit written as one clears that bit in
    /// `events_read`. Writes elsewhere are ignored.
    public func writeConfig(offset: Int, size: Int, value: UInt64) {
        guard offset >= 0, size > 0, size <= 8 else { return }
        lock.lock()
        defer { lock.unlock() }
        for index in 0..<size {
            let byteOffset = offset + index
            guard byteOffset >= 4, byteOffset < 8 else { continue }
            let clearByte = UInt32(truncatingIfNeeded: value >> (UInt64(index) * 8)) & 0xFF
            eventsRead &= ~(clearByte << (UInt32(byteOffset - 4) * 8))
        }
    }

    /// Serves every available chain on the queue and reports it in the used ring.
    /// Returns true when at least one chain was placed in the used ring.
    public func processQueue(index: Int, queue: VirtQueue) -> Bool {
        guard index == Queue.control || index == Queue.cursor else { return false }
        if index == Queue.control, let worker {
            // The GPU thread serves the chains and signals the transport when it places them.
            threadLock.lock()
            controlQueue = queue
            threadLock.unlock()
            worker.request()
            return false
        }
        var served = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                // A broken chain stops the queue until the driver resets it.
                break
            }
            let writtenLength = index == Queue.control ? handleControl(chain) : handleCursor(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: writtenLength)
            } catch {
                break
            }
            served = true
        }
        return served
    }

    /// Drops every resource, disables the scanout and clears the counters and the
    /// events, as a device reset does.
    public func reset() {
        lock.lock()
        let resourceIDs = Array(resources.keys) + Array(blobs.keys)
        let mappedIDs = Array(blobMappings.keys) + Array(blobHostMappings.keys)
        let removedMappings = blobMappings.values.map { ($0.offset, nil as GPUBlobMapping?) }
        let contexts = Array(contextIDs)
        resources.removeAll()
        blobs.removeAll()
        blobMappings.removeAll()
        blobHostMappings.removeAll()
        contextIDs.removeAll()
        blobScanout = nil
        blobScanoutTraceKey = nil
        blobHeadLogged.removeAll()
        scanout = nil
        scanoutHasContent = false
        // The shown texture is dropped at once: the slot publishes nil before the GPU thread
        // runs, so no reader sees the texture of a resource the reset has already dropped.
        var scanoutResourcesToRelease = Array(blobScanoutTextureCache.keys)
        if scanoutTexturePublished,
           let previousScanoutResource = scanoutTextureResource,
           blobScanoutTextureCache[previousScanoutResource] == nil {
            scanoutResourcesToRelease.append(previousScanoutResource)
        }
        blobScanoutTextureCache.removeAll()
        blobScanoutTextureUseOrder = 0
        scanoutTextureResource = nil
        scanoutTextureLayout = nil
        scanoutTexturePublished = false
        scanoutFrameStale = false
        scanoutSlot.publish(texture: nil, width: 0, height: 0)
        flushes = 0
        resetCount += 1
        cursor = nil
        cursorChangePending = false
        commandCounts.removeAll()
        eventsRead = 0
        let handler = blobMappedHandler
        lock.unlock()

        if let worker {
            threadLock.lock()
            controlQueue = nil
            threadLock.unlock()
            worker.post { [weak self] in
                // The backend is only used on the GPU thread, so the release waits for it.
                for resourceID in scanoutResourcesToRelease {
                    self?.backend?.releaseScanoutTexture(resourceID: resourceID)
                }
                self?.releaseBackend(resourceIDs: resourceIDs, mappedIDs: mappedIDs, contexts: contexts)
            }
        } else {
            for resourceID in scanoutResourcesToRelease {
                backend?.releaseScanoutTexture(resourceID: resourceID)
            }
        }
        for (offset, mapping) in removedMappings {
            handler?(offset, mapping)
        }
    }

    /// Stops the GPU thread and waits for it. Called when the device is destroyed; the
    /// device serves nothing afterwards.
    public func stop() {
        worker?.stop()
    }

    /// Blocks until the GPU thread has served every request made before the call and has
    /// polled the backend once after them. Does nothing without a backend.
    public func drainGPUThread() {
        worker?.drain()
    }

    /// Lets the transport learn that the backend filled a used ring outside a notification.
    /// The transport calls it once, when it is created.
    public func connectUsedRingSignal(_ signal: @escaping (Int) -> Void) {
        threadLock.lock()
        usedRingSignal = signal
        threadLock.unlock()
    }

    /// Sets the handler for `RESOURCE_MAP_BLOB` and `RESOURCE_UNMAP_BLOB`. It receives the
    /// offset in the host visible region and the mapping, or nil when it is unmapped. The
    /// handler runs on the thread that served the command, after the device lock is released.
    /// Set it before the guest runs.
    public var blobMapped: ((_ offset: UInt64, _ mapping: GPUBlobMapping?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return blobMappedHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            blobMappedHandler = newValue
        }
    }

    // MARK: - Frame access

    /// The texture the display shows, published for any thread to read. Without a backend
    /// the slot stays empty, and the display falls back to the CPU copy.
    public var scanoutTextureSlot: GPUScanoutTextureSlot { scanoutSlot }

    /// Whether scanout 0 is set to a resource. `captureScanout(into:)` answers `nil`
    /// both when this is false and when no row changed, so a caller that must tell
    /// them apart asks this first.
    public var hasScanout: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanout != nil || blobScanout != nil
    }

    /// Whether the scanout has been given pixels by a transfer to its resource since
    /// it was set. `snapshotRGBA()` answers with the scanout whether or not this holds.
    public var hasScanoutContent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanoutHasContent
    }

    /// The area scanout 0 shows, as RGBA8 with the top row first. Alpha is always 255.
    ///
    /// Returns `nil` while no scanout is set.
    ///
    /// Like ``captureScanout(into:)``, it makes the host copy first when a texture is published and
    /// the copy is stale: the screenshot path reads the frame with no capture before it.
    public func snapshotRGBA() -> (width: Int, height: Int, pixels: [UInt8])? {
        if needsLazyScanoutCopy() {
            copyScanoutOnGPUThread()
        }
        lock.lock()
        defer { lock.unlock() }
        guard let source = displaySource(), let order = Self.displayOrder(of: source.resource) else {
            return nil
        }
        let resource = source.resource
        let area = source.area

        let stride = resource.width * 4
        var pixels: [UInt8] = []
        pixels.reserveCapacity(area.width * area.height * 4)
        for row in 0..<area.height {
            let rowStart = (area.y + row) * stride + area.x * 4
            for column in 0..<area.width {
                let source = rowStart + column * 4
                pixels.append(resource.pixels[source + order.red])
                pixels.append(resource.pixels[source + order.green])
                pixels.append(resource.pixels[source + order.blue])
                pixels.append(255)
            }
        }
        return (width: area.width, height: area.height, pixels: pixels)
    }

    /// Copies the area scanout 0 shows into `frame` as BGRX and returns the rows that
    /// changed, as ``FrameCapture/copyChangedRows(from:width:height:stride:into:)``.
    ///
    /// The copy runs under the lock with `memcpy` only when the resource is stored in
    /// BGR byte order, which is what the guest drivers create. A resource in RGB byte
    /// order is swapped pixel by pixel under the lock; the swap is not on the common
    /// path. Returns `nil` while no scanout is set or when no row changed.
    ///
    /// When a texture is published for the shown resource, the host copy is made on
    /// demand instead: the flushes only marked it stale. The copy then runs on the GPU
    /// thread, because it reads through the backend.
    public func captureScanout(into frame: BGRXFrame) -> ClosedRange<Int>? {
        if needsLazyScanoutCopy() {
            copyScanoutOnGPUThread()
        }
        lock.lock()
        defer { lock.unlock() }
        guard let source = displaySource(), let order = Self.displayOrder(of: source.resource) else {
            return nil
        }
        let resource = source.resource
        let area = source.area

        let stride = resource.width * 4
        let offset = area.y * stride + area.x * 4
        if order.red == 2 {
            return resource.pixels.withUnsafeBytes { raw in
                frame.update(from: raw.baseAddress! + offset, width: area.width,
                             height: area.height, stride: stride)
            }
        }
        var bgrx = [UInt8](repeating: 255, count: area.width * area.height * 4)
        for row in 0..<area.height {
            for column in 0..<area.width {
                let source = offset + row * stride + column * 4
                let destination = (row * area.width + column) * 4
                bgrx[destination] = resource.pixels[source + order.blue]
                bgrx[destination + 1] = resource.pixels[source + order.green]
                bgrx[destination + 2] = resource.pixels[source + order.red]
            }
        }
        return bgrx.withUnsafeBytes { raw in
            frame.update(from: raw.baseAddress!, width: area.width,
                         height: area.height, stride: area.width * 4)
        }
    }

    /// What scanout 0 shows: a 2D or 3D resource, or the frame of a blob scanout, and the
    /// area of it. Nil while no scanout is set or its pixels are not there yet. Caller holds the lock.
    func displaySource() -> (resource: Resource, area: Scanout)? {
        if let scanout, let resource = resources[scanout.resourceID] {
            guard resource.pixels.count >= resource.width * resource.height * 4 else { return nil }
            return (resource: resource, area: scanout)
        }
        guard let blob = blobScanout else { return nil }
        let frame = blob.frame
        guard frame.pixels.count >= frame.width * frame.height * 4 else { return nil }
        let area = Scanout(resourceID: blob.resourceID, x: blob.x, y: blob.y, width: blob.width, height: blob.height)
        return (resource: frame, area: area)
    }

    /// The byte order of a resource's pixels: BGRA after a backend read, else by its format.
    static func displayOrder(of resource: Resource) -> (red: Int, green: Int, blue: Int)? {
        resource.bgraPixels ? (red: 2, green: 1, blue: 0) : channelOrder(of: resource.format)
    }

    /// Called once after each `RESOURCE_FLUSH` that touches the scanout resource. It runs on
    /// the thread that served the command: the vCPU that wrote the queue notify register, or the
    /// GPU thread of a device with a backend, after the device lock is released. Set it before
    /// the guest runs.
    public var onScanoutFlush: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return scanoutFlushHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            scanoutFlushHandler = newValue
        }
    }

    /// Called once after each control or cursor command that changed the hardware cursor:
    /// an `UPDATE_CURSOR` or `MOVE_CURSOR` that changed it, or a transfer to its resource.
    /// It runs on the thread that served the command (the GPU thread with a backend), after the
    /// device lock is released, so
    /// the callback may call `cursorSnapshot()`. Set it before the guest runs.
    public var onCursorChange: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cursorChangeHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            cursorChangeHandler = newValue
        }
    }

    /// The `SECANT_GPU3D_TRACE` log of the commands served, or nil when it is off. Set it
    /// before the guest runs.
    public var commandTrace: GPUCommandTrace? {
        get {
            guard hasCommandTrace.load(ordering: .relaxed) else { return nil }
            lock.lock()
            defer { lock.unlock() }
            return tracer
        }
        set {
            lock.lock()
            tracer = newValue
            hasCommandTrace.store(newValue != nil, ordering: .relaxed)
            lock.unlock()
        }
    }

    /// The hardware cursor as the guest last set it, or nil before the first
    /// `UPDATE_CURSOR`. The image is copied out, so the snapshot stays valid after later commands.
    public func cursorSnapshot() -> GPUCursorSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return cursor
    }

    /// Number of `RESOURCE_FLUSH` commands that touched the scanout resource since the
    /// device was last reset.
    public var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return flushes
    }

    /// Raises bits in `events_read`, as the device does when the display changes.
    func raiseEvent(_ bits: UInt32) {
        lock.lock()
        eventsRead |= bits
        lock.unlock()
    }

    /// Lets the transport raise the configuration interrupt when the configuration changes.
    /// The transport calls it once, when it is created.
    public func connectConfigurationSignal(_ signal: @escaping () -> Void) {
        lock.lock()
        configurationSignal = signal
        lock.unlock()
    }

    /// Sets the size scanout 0 reports, as the window asks for it. The width is clamped to
    /// 640...8192 and rounded down to a multiple of 8, the height to 480...8192 and rounded
    /// down to a multiple of 2. A size equal to the one reported is ignored. Otherwise the
    /// device sets `VIRTIO_GPU_EVENT_DISPLAY` in `events_read` and raises the configuration
    /// interrupt, and the guest switches to the new size. The scanout is left as it is: the
    /// guest re-creates it. Safe to call from any thread, in 2D and 3D mode alike.
    public func requestDisplaySize(width: Int, height: Int) {
        let newWidth = Self.roundedDisplayDimension(width, range: 640...8192, multiple: 8)
        let newHeight = Self.roundedDisplayDimension(height, range: 480...8192, multiple: 2)
        lock.lock()
        guard newWidth != preferredWidth || newHeight != preferredHeight else {
            lock.unlock()
            return
        }
        preferredWidth = newWidth
        preferredHeight = newHeight
        eventsRead |= Self.eventDisplay
        let signal = configurationSignal
        lock.unlock()
        signal?()
    }

    /// Clamps `value` to `range`, then rounds it down to a multiple of `multiple`. The bounds
    /// of `range` are multiples of `multiple`, so the result stays inside `range`.
    static func roundedDisplayDimension(_ value: Int, range: ClosedRange<Int>, multiple: Int) -> UInt32 {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return UInt32(clamped / multiple * multiple)
    }

    /// One line for the console: the command counts by type, the scanout size and
    /// the number of frames flushed to it.
    public func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        let commands = totalCommandCounts.sorted { $0.key < $1.key }
            .map { "\(Self.commandName($0.key))=\($0.value)" }
            .joined(separator: " ")
        let current = scanout.map { "\($0.width)x\($0.height)" }
            ?? blobScanout.map { "\($0.frame.width)x\($0.frame.height)" }
        let size = current
            ?? lastScanoutSize.map { "none (last \($0))" } ?? "none"
        let latency = fenceLatency.summaryText.map { ", \($0)" } ?? ""
        let missed = missedWakes.summaryText.map { ", \($0)" } ?? ""
        return "virtio-gpu: commands [\(commands.isEmpty ? "none" : commands)],"
            + " scanout \(size), \(totalFlushes) frame(s) flushed, \(resetCount) reset(s),"
            + " fences \(fencesCreated) created, \(fencesRetired) retired\(latency)\(missed)"
    }

    // MARK: - Control queue

    /// Serves one control chain: reads the request from the device-readable buffers,
    /// executes it and writes the reply into the device-writable buffers. Returns the
    /// number of bytes written.
    func handleControl(_ chain: DescriptorChain) -> UInt32 {
        var request: [UInt8] = []
        guard readReadableBytes(from: chain.buffers, into: &request), request.count >= Self.headerSize,
              let header = parseHeader(request) else {
            // Without a readable header there is no fence to echo.
            return copyOut(reply(type: Response.errorUnspecified, payload: [], to: nil),
                           toWritableIn: chain.buffers)
        }

        let (type, payload) = execute(&request, header: header)
        commandTrace?.command(request, header: header, reply: type)
        notifyScanoutFlushIfPending()
        notifyCursorChangeIfPending()
        return copyOut(reply(type: type, payload: payload, to: header), toWritableIn: chain.buffers)
    }

    /// Calls `onScanoutFlush` when the command just executed was a scanout flush.
    /// Runs outside the device lock, so the callback may read the device.
    func notifyScanoutFlushIfPending() {
        lock.lock()
        let handler = scanoutFlushPending ? scanoutFlushHandler : nil
        scanoutFlushPending = false
        lock.unlock()
        handler?()
    }

    /// Calls the `blobMapped` handler when the command just executed mapped or unmapped a blob.
    /// Runs outside the device lock.
    func notifyBlobMappedIfPending() {
        lock.lock()
        let pending = blobMappedPending
        blobMappedPending = nil
        let handler = blobMappedHandler
        lock.unlock()
        if let pending {
            handler?(pending.offset, pending.mapping)
        }
    }

    /// Reads a scanout resource's pixels through the backend into its host copy, in BGRA.
    /// Returns whether the backend delivered them. Caller holds the lock.
    func readScanoutPixels(_ backend: GPU3DBackend, resourceID: UInt32, into resource: Resource) -> Bool {
        let count = resource.width * resource.height * 4
        if resource.pixels.count != count {
            resource.pixels = [UInt8](repeating: 0, count: count)
        }
        let stride = resource.width * 4
        let delivered = resource.pixels.withUnsafeMutableBytes { raw in
            backend.readPixels(resourceID: resourceID, width: UInt32(resource.width),
                               height: UInt32(resource.height), stride: stride,
                               destination: raw.baseAddress!)
        }
        if delivered {
            resource.bgraPixels = true
        } else {
            tracer?.readFailed(resourceID: resourceID, width: UInt32(resource.width),
                               height: UInt32(resource.height), stride: stride)
        }
        return delivered
    }

    /// Calls `onCursorChange` when the command just executed changed the cursor.
    /// Runs outside the device lock, like `notifyScanoutFlushIfPending`.
    func notifyCursorChangeIfPending() {
        lock.lock()
        let handler = cursorChangePending ? cursorChangeHandler : nil
        cursorChangePending = false
        lock.unlock()
        handler?()
    }

    /// Serves one cursor chain. `UPDATE_CURSOR` and `MOVE_CURSOR` keep the cursor's
    /// image and position; every cursor command is answered with `OK_NODATA`.
    func handleCursor(_ chain: DescriptorChain) -> UInt32 {
        var request: [UInt8] = []
        guard readReadableBytes(from: chain.buffers, into: &request), request.count >= Self.headerSize,
              let header = parseHeader(request) else {
            return copyOut(reply(type: Response.errorUnspecified, payload: [], to: nil),
                           toWritableIn: chain.buffers)
        }

        if header.type == Command.updateCursor || header.type == Command.moveCursor {
            LatencyTrace.shared?.record(.gpuCursor, Int(header.type))
        }
        let type = executeCursor(request, header: header)
        notifyCursorChangeIfPending()
        return copyOut(reply(type: type, payload: [], to: header), toWritableIn: chain.buffers)
    }

    /// Applies one cursor command under the lock, counting it first. Returns the response type.
    func executeCursor(_ request: [UInt8], header: ControlHeader) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        commandCounts[header.type, default: 0] += 1
        totalCommandCounts[header.type, default: 0] += 1

        switch header.type {
        case Command.updateCursor:
            updateCursor(request)
            return Response.okNoData
        case Command.moveCursor:
            moveCursor(request)
            return Response.okNoData
        default:
            return Response.errorUnspecified
        }
    }

    /// `UPDATE_CURSOR`: `x` at offset 28, `y` at 32, `resource_id` at 40, `hot_x` at 44
    /// and `hot_y` at 48. Resource 0 hides the cursor and keeps the last image. Any other
    /// resource is copied now; the driver may send the update before its pixels arrive,
    /// so a later transfer to the resource copies them again.
    func updateCursor(_ request: [UInt8]) {
        guard request.count >= 56 else { return }
        let id = littleEndian32(request, at: 40)
        var state = cursor ?? Self.emptyCursor
        state.x = Int(littleEndian32(request, at: 28))
        state.y = Int(littleEndian32(request, at: 32))
        state.hotX = Int(littleEndian32(request, at: 44))
        state.hotY = Int(littleEndian32(request, at: 48))
        state.resourceID = id
        if id == 0 {
            state.visible = false
        } else {
            let resource = resources[id]
            let image = Self.cursorImage(from: resource)
            state.visible = resource != nil
            state.width = image.width
            state.height = image.height
            state.pixels = image.pixels
            state.generation &+= 1
        }
        cursor = state
        cursorChangePending = true
    }

    /// `MOVE_CURSOR`: `x` at offset 28 and `y` at 32. Nothing else changes, and a move to
    /// the place the cursor already is changes nothing.
    func moveCursor(_ request: [UInt8]) {
        guard request.count >= 40 else { return }
        let x = Int(littleEndian32(request, at: 28))
        let y = Int(littleEndian32(request, at: 32))
        var state = cursor ?? Self.emptyCursor
        guard state.x != x || state.y != y else { return }
        state.x = x
        state.y = y
        cursor = state
        cursorChangePending = true
    }

    /// The cursor before the guest has sent one: hidden, with no image.
    static let emptyCursor = GPUCursorSnapshot(
        resourceID: 0, x: 0, y: 0, hotX: 0, hotY: 0, visible: false,
        width: 0, height: 0, generation: 0, pixels: []
    )

    /// Formats whose fourth byte is alpha. The other formats in `channelOrder` are opaque.
    static let alphaFormats: Set<UInt32> = [
        Format.b8g8r8a8, Format.a8r8g8b8, Format.r8g8b8a8, Format.a8b8g8r8,
    ]

    /// The resource's pixels as a cursor image: BGRA, with alpha 255 for an X format.
    /// A missing resource gives an empty image.
    static func cursorImage(from resource: Resource?) -> (width: Int, height: Int, pixels: [UInt8]) {
        guard let resource, let order = displayOrder(of: resource) else {
            return (width: 0, height: 0, pixels: [])
        }
        let hasAlpha = alphaFormats.contains(resource.format)
        var pixels = [UInt8](repeating: 255, count: resource.pixels.count)
        for start in stride(from: 0, to: resource.pixels.count, by: 4) {
            pixels[start] = resource.pixels[start + order.blue]
            pixels[start + 1] = resource.pixels[start + order.green]
            pixels[start + 2] = resource.pixels[start + order.red]
            pixels[start + 3] = hasAlpha ? resource.pixels[start + 3] : 255
        }
        return (width: resource.width, height: resource.height, pixels: pixels)
    }

    /// The control header of a request, reduced to the fields the reply echoes.
    struct ControlHeader {
        var type: UInt32
        var flags: UInt32
        var fence: UInt64
        var context: UInt32
        var ringIndex: UInt8
    }

    func parseHeader(_ request: [UInt8]) -> ControlHeader? {
        guard request.count >= Self.headerSize else { return nil }
        return ControlHeader(
            type: littleEndian32(request, at: 0),
            flags: littleEndian32(request, at: 4),
            fence: littleEndian64(request, at: 8),
            context: littleEndian32(request, at: 16),
            ringIndex: request[20]
        )
    }

    /// Executes one command, counting it first. Returns the response type and the payload
    /// that follows the reply header.
    ///
    /// Every command runs under `lock`, except `SUBMIT_3D` and `TRANSFER_TO_HOST_3D` /
    /// `TRANSFER_FROM_HOST_3D` in 3D mode with a backend: those call the renderer with the
    /// lock released (see `executeBackendCommand`), so a cursor command on a vCPU does not
    /// wait for a long renderer call on the GPU thread.
    func execute(_ request: inout [UInt8], header: ControlHeader) -> (UInt32, [UInt8]) {
        lock.lock()
        commandCounts[header.type, default: 0] += 1
        totalCommandCounts[header.type, default: 0] += 1

        switch header.type {
        case Command.submit3D, Command.transferToHost3D, Command.transferFromHost3D:
            if let backend {
                lock.unlock()
                return executeBackendCommand(&request, header: header, backend: backend)
            }
        default:
            break
        }
        defer { lock.unlock() }

        switch header.type {
        case Command.getDisplayInfo:
            return (Response.okDisplayInfo, displayInfoPayload())

        case Command.resourceCreate2D:
            return (createResource(request), [])

        case Command.resourceUnref:
            return (unrefResource(request), [])

        case Command.setScanout:
            return (setScanout(request), [])

        case Command.resourceFlush:
            return (flushResource(request), [])

        case Command.transferToHost2D:
            return (transferToHost(request), [])

        case Command.resourceAttachBacking:
            return (attachBacking(request), [])

        case Command.resourceDetachBacking:
            return (detachBacking(request), [])

        case Command.getCapsetInfo:
            return capsetInfo(request)

        case Command.getCapset:
            return capset(request)

        default:
            // EDID is not offered; the 3D commands are served by `execute3D`.
            return execute3D(request, header: header)
        }
    }

    /// The payload of `GET_DISPLAY_INFO`: `VIRTIO_GPU_MAX_SCANOUTS` entries, of which
    /// only scanout 0 is enabled, at the preferred size.
    func displayInfoPayload() -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(Self.scanoutLimit * Self.displayOneSize)
        for index in 0..<Self.scanoutLimit {
            let enabled = index == 0
            let width = enabled ? preferredWidth : 0
            let height = enabled ? preferredHeight : 0
            payload += littleEndianBytes(UInt32(0)) + littleEndianBytes(UInt32(0))
            payload += littleEndianBytes(width) + littleEndianBytes(height)
            payload += littleEndianBytes(enabled ? UInt32(1) : UInt32(0))
            payload += littleEndianBytes(UInt32(0))
        }
        return payload
    }

    // MARK: - Capsets

    /// `GET_CAPSET_INFO`: `capset_index` at offset 24. The reply carries the id, the
    /// max version and the max size of that capset. Only 3D mode has capsets.
    func capsetInfo(_ request: [UInt8]) -> (UInt32, [UInt8]) {
        guard threeD != nil else { return (Response.errorUnspecified, []) }
        guard request.count >= 32 else { return (Response.errorUnspecified, []) }
        let index = Int(littleEndian32(request, at: 24))
        guard index < capsetList.count else { return (Response.errorInvalidParameter, []) }
        let capset = capsetList[index]
        let payload = littleEndianBytes(capset.id)
            + littleEndianBytes(capset.maxVersion)
            + littleEndianBytes(UInt32(capset.data.count))
            + littleEndianBytes(UInt32(0))
        return (Response.okCapsetInfo, payload)
    }

    /// `GET_CAPSET`: `capset_id` at offset 24 and `capset_version` at 28. The reply
    /// carries the capset's data. An unknown id or a version above the max is refused.
    func capset(_ request: [UInt8]) -> (UInt32, [UInt8]) {
        guard threeD != nil else { return (Response.errorUnspecified, []) }
        guard request.count >= 32 else { return (Response.errorUnspecified, []) }
        let id = littleEndian32(request, at: 24)
        let version = littleEndian32(request, at: 28)
        if let backend {
            guard let data = backend.capsetData(id: id, version: version) else {
                return (Response.errorInvalidParameter, [])
            }
            return (Response.okCapset, data)
        }
        guard let capset = capsetList.first(where: { $0.id == id }),
              version <= capset.maxVersion else {
            return (Response.errorInvalidParameter, [])
        }
        return (Response.okCapset, capset.data)
    }

    // MARK: - Commands

    /// `RESOURCE_CREATE_2D`: `resource_id`, `format`, `width`, `height` at offset 24.
    func createResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 40 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        let format = littleEndian32(request, at: 28)
        let width = littleEndian32(request, at: 32)
        let height = littleEndian32(request, at: 36)

        guard id != 0 else { return Response.errorInvalidResource }
        guard resources[id] == nil else { return Response.errorUnspecified }
        guard Self.channelOrder(of: format) != nil else { return Response.errorInvalidParameter }
        guard width > 0, height > 0 else { return Response.errorInvalidParameter }

        let byteCount = UInt64(width) * UInt64(height) * 4
        guard byteCount <= Self.maximumResourceBytes else { return Response.errorOutOfMemory }
        if let backend, backend.createResource2D(resourceID: id, format: format, width: width, height: height) != 0 {
            return Response.errorUnspecified
        }

        resources[id] = Resource(
            format: format,
            width: Int(width),
            height: Int(height),
            pixels: [UInt8](repeating: 0, count: Int(byteCount))
        )
        return Response.okNoData
    }

    /// `RESOURCE_UNREF`: `resource_id` at offset 24. A scanout showing the resource is
    /// disabled with it.
    func unrefResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        let was2D = resources.removeValue(forKey: id) != nil
        let wasBlob = blobs.removeValue(forKey: id) != nil
        guard was2D || wasBlob else { return Response.errorInvalidResource }
        // A host-only mapping is unmapped before the resource goes; the guest's mapping is not
        // unmapped here, as before.
        if blobHostMappings.removeValue(forKey: id) != nil {
            _ = backend?.unmapBlob(resourceID: id)
        }
        let hadCachedScanout = blobScanoutTextureCache.removeValue(forKey: id) != nil
        if hadCachedScanout || (scanoutTexturePublished && scanoutTextureResource == id) {
            backend?.releaseScanoutTexture(resourceID: id)
        }
        if scanoutTextureResource == id {
            scanoutTextureResource = nil
            scanoutTextureLayout = nil
            scanoutTexturePublished = false
            scanoutFrameStale = false
            scanoutSlot.publish(texture: nil, width: 0, height: 0)
        }
        backend?.unrefResource(id)
        if let mapping = blobMappings.removeValue(forKey: id) {
            blobMappedPending = (offset: mapping.offset, mapping: nil)
        }
        if scanout?.resourceID == id {
            scanout = nil
        }
        if blobScanout?.resourceID == id {
            blobScanout = nil
        }
        return Response.okNoData
    }

    /// `SET_SCANOUT`: rectangle at offset 24, `scanout_id` at 40, `resource_id` at 44.
    /// Resource 0 disables the scanout.
    func setScanout(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 48 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let scanoutID = littleEndian32(request, at: 40)
        let id = littleEndian32(request, at: 44)

        guard scanoutID == 0 else { return Response.errorInvalidScanout }
        guard id != 0 else {
            scanout = nil
            blobScanout = nil
            scanoutHasContent = false
            releaseScanoutTexture()
            return Response.okNoData
        }
        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }

        blobScanout = nil
        lastScanoutSize = "\(area.width)x\(area.height)"
        scanout = Scanout(
            resourceID: id,
            x: Int(area.x),
            y: Int(area.y),
            width: Int(area.width),
            height: Int(area.height)
        )
        scanoutHasContent = false
        publishScanoutTexture(resourceID: id, layout: nil, width: Int(area.width), height: Int(area.height))
        return Response.okNoData
    }

    /// `RESOURCE_FLUSH`: rectangle at offset 24, `resource_id` at 40. A flush of the
    /// scanout resource counts as one frame.
    func flushResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 48 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let id = littleEndian32(request, at: 40)

        if let blob = blobScanout, blob.resourceID == id {
            guard fits(area, width: blob.frame.width, height: blob.frame.height) else {
                return Response.errorInvalidParameter
            }
            flushes += 1
            totalFlushes += 1
            scanoutFlushPending = true
            LatencyTrace.shared?.record(.gpuFlush, Int(area.width) * Int(area.height))
            // The slot's serial counts the frames of the shown resource, so the display knows
            // when the texture holds new content.
            scanoutSlot.bumpSerial()
            if scanoutTexturePublished {
                // The texture holds the frame: the host copy is made when someone asks for it.
                scanoutHasContent = true
                scanoutFrameStale = true
            } else if readBlobScanout(blob, area: blob.needsFullCopy ? nil : area) {
                scanoutHasContent = true
                blobScanout?.needsFullCopy = false
            }
            return Response.okNoData
        }

        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }
        if scanout?.resourceID == id {
            flushes += 1
            totalFlushes += 1
            scanoutFlushPending = true
            LatencyTrace.shared?.record(.gpuFlush, Int(area.width) * Int(area.height))
            scanoutSlot.bumpSerial()
            if scanoutTexturePublished {
                // The texture holds the frame: the host copy is made when someone asks for it.
                scanoutHasContent = true
                scanoutFrameStale = true
            } else if let backend, readScanoutPixels(backend, resourceID: id, into: resource) {
                scanoutHasContent = true
            }
        }
        return Response.okNoData
    }

    /// `TRANSFER_TO_HOST_2D`: rectangle at offset 24, backing `offset` (u64) at 40,
    /// `resource_id` at 48. `offset` is the byte position of the rectangle's first
    /// pixel in the backing store (the driver computes `y × stride + x × 4`), and each
    /// following row is read `stride` bytes further on.
    func transferToHost(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 56 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let offset = littleEndian64(request, at: 40)
        let id = littleEndian32(request, at: 48)

        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }

        if let backend {
            // The renderer reads the guest rectangle itself, as QEMU's 2D path does.
            let stride = UInt32(resource.width * 4)
            let arguments = GPUTransfer3D(
                context: 0,
                resourceID: id,
                box: GPUBox(x: area.x, y: area.y, z: 0, width: area.width, height: area.height, depth: 1),
                offset: offset,
                level: 0,
                stride: stride,
                layerStride: 0
            )
            guard backend.transferToHost3D(arguments) == 0 else { return Response.errorUnspecified }
            if scanout?.resourceID == id {
                scanoutHasContent = true
            }
            return Response.okNoData
        }

        let stride = resource.width * 4
        let rowBytes = Int(area.width) * 4
        let backing = resource.backing
        // Read every row before writing any, so a transfer that fails part way leaves
        // the host copy as it was.
        var rows: [[UInt8]] = []
        rows.reserveCapacity(Int(area.height))
        for row in 0..<Int(area.height) {
            // The offset already names the rectangle's origin, so only the rows that
            // follow it are stepped by the stride.
            let source = offset + UInt64(row * stride)
            guard let bytes = gather(backing, from: source, count: rowBytes) else {
                return Response.errorUnspecified
            }
            rows.append(bytes)
        }
        for (row, bytes) in rows.enumerated() {
            let destination = (Int(area.y) + row) * stride + Int(area.x) * 4
            resource.pixels.replaceSubrange(destination..<(destination + rowBytes), with: bytes)
        }
        if scanout?.resourceID == id {
            scanoutHasContent = true
            LatencyTrace.shared?.record(.gpuTransfer, Int(area.width) * Int(area.height))
        }
        if var state = cursor, state.resourceID == id {
            // The cursor shows the resource, so its image follows the new pixels.
            let image = Self.cursorImage(from: resource)
            state.width = image.width
            state.height = image.height
            state.pixels = image.pixels
            state.generation &+= 1
            cursor = state
            cursorChangePending = true
        }
        return Response.okNoData
    }

    /// `RESOURCE_ATTACH_BACKING`: `resource_id` at 24, `nr_entries` at 28, then the
    /// entries (`addr` u64, `length` u32, padding) from offset 32. Every entry must lie
    /// in guest RAM. A new attach replaces the backing store.
    func attachBacking(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        let count = littleEndian32(request, at: 28)

        guard resources[id] != nil else { return Response.errorInvalidResource }
        guard count <= Self.maximumBackingEntries,
              request.count >= 32 + Int(count) * 16 else {
            return Response.errorUnspecified
        }

        var backing: [BackingRange] = []
        backing.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let base = 32 + index * 16
            let address = littleEndian64(request, at: base)
            let length = Int(littleEndian32(request, at: base + 8))
            guard memory.contains(address, length: length) else { return Response.errorUnspecified }
            backing.append(BackingRange(address: address, length: length))
        }
        if let backend {
            var iovecs: [GPUHostIOVec] = []
            for entry in backing {
                guard let pointer = memory.pointer(at: entry.address, length: entry.length) else {
                    return Response.errorUnspecified
                }
                iovecs.append(GPUHostIOVec(base: pointer, length: entry.length))
            }
            guard backend.attachBacking(resourceID: id, iovecs: iovecs) == 0 else {
                return Response.errorUnspecified
            }
        }
        resources[id]?.backing = backing
        return Response.okNoData
    }

    /// `RESOURCE_DETACH_BACKING`: `resource_id` at offset 24.
    func detachBacking(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        guard resources[id] != nil else { return Response.errorInvalidResource }
        backend?.detachBacking(resourceID: id)
        resources[id]?.backing = []
        return Response.okNoData
    }

    // MARK: - Backing store access

    /// Copies `count` bytes starting `offset` bytes into the backing store, reading
    /// them through guest memory. Returns `nil` when the backing store is too short
    /// or a range does not resolve.
    func gather(_ backing: [BackingRange], from offset: UInt64, count: Int) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(count)
        var position = offset
        var remaining = count
        var entryStart: UInt64 = 0

        for entry in backing where remaining > 0 {
            let entryLength = UInt64(entry.length)
            let entryEnd = entryStart + entryLength
            if position < entryEnd {
                let within = position - entryStart
                let take = min(UInt64(remaining), entryLength - within)
                guard let pointer = memory.pointer(at: entry.address + within, length: Int(take)) else {
                    return nil
                }
                result.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: Int(take)))
                position += take
                remaining -= Int(take)
            }
            entryStart = entryEnd
        }
        return remaining == 0 ? result : nil
    }

    // MARK: - Helpers

    /// Whether a rectangle is non-empty and lies inside the resource.
    func fits(_ area: Rect, in resource: Resource) -> Bool {
        fits(area, width: resource.width, height: resource.height)
    }

    func fits(_ area: Rect, width: Int, height: Int) -> Bool {
        guard area.width > 0, area.height > 0 else { return false }
        return UInt64(area.x) + UInt64(area.width) <= UInt64(width)
            && UInt64(area.y) + UInt64(area.height) <= UInt64(height)
    }

    func readRect(_ request: [UInt8], at offset: Int) -> Rect {
        Rect(
            x: littleEndian32(request, at: offset),
            y: littleEndian32(request, at: offset + 4),
            width: littleEndian32(request, at: offset + 8),
            height: littleEndian32(request, at: offset + 12)
        )
    }

    /// Builds a reply: the control header (with the fence echoed when the request carried one)
    /// and the payload, kept apart so that the header is never concatenated with it.
    func reply(type: UInt32, payload: [UInt8], to request: ControlHeader?) -> ControlReply {
        ControlReply(header: ReplyHeader(type: type, request: request), payload: payload)
    }

    /// Writes the reply into the device-writable buffers in order: the header, then the payload.
    /// Returns the number of bytes written, which is what the used ring reports.
    func copyOut(_ reply: ControlReply, toWritableIn buffers: [VirtQueueBuffer]) -> UInt32 {
        let headerSize = ReplyHeader.size
        let total = headerSize + reply.payload.count
        var written = 0
        reply.header.withUnsafeBytes { header in
            reply.payload.withUnsafeBytes { body in
                for buffer in buffers where buffer.deviceWritable && written < total {
                    let count = min(Int(buffer.length), total - written)
                    guard count > 0, let destination = memory.pointer(at: buffer.address, length: count) else {
                        continue
                    }
                    var copied = 0
                    while copied < count {
                        let index = written + copied
                        if index < headerSize {
                            let chunk = min(count - copied, headerSize - index)
                            destination.advanced(by: copied).copyMemory(from: header.baseAddress! + index,
                                                                        byteCount: chunk)
                            copied += chunk
                        } else {
                            let chunk = count - copied
                            destination.advanced(by: copied).copyMemory(from: body.baseAddress! + (index - headerSize),
                                                                        byteCount: chunk)
                            copied += chunk
                        }
                    }
                    written += count
                }
            }
        }
        return UInt32(written)
    }

    /// Reads the device-readable buffers of a descriptor chain directly into `bytes` without
    /// allocating an intermediate filtered buffer array.
    func readReadableBytes(from buffers: [VirtQueueBuffer], into bytes: inout [UInt8]) -> Bool {
        var total = 0
        for buffer in buffers where !buffer.deviceWritable {
            total += Int(buffer.length)
        }
        guard total <= Self.maximumRequestBytes else { return false }
        bytes.removeAll(keepingCapacity: true)
        bytes.reserveCapacity(total)
        for buffer in buffers where !buffer.deviceWritable && buffer.length > 0 {
            guard let pointer = memory.pointer(at: buffer.address, length: Int(buffer.length)) else {
                return false
            }
            bytes.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: Int(buffer.length)))
        }
        return true
    }

    /// Byte index of red, green and blue within one pixel of an accepted format. The
    /// alpha or padding byte is ignored: the frame is opaque.
    static func channelOrder(of format: UInt32) -> (red: Int, green: Int, blue: Int)? {
        switch format {
        case Format.b8g8r8a8, Format.b8g8r8x8, Format.a8r8g8b8, Format.x8r8g8b8:
            return (red: 2, green: 1, blue: 0)
        case Format.r8g8b8a8, Format.x8b8g8r8, Format.a8b8g8r8, Format.r8g8b8x8:
            return (red: 0, green: 1, blue: 2)
        default:
            return nil
        }
    }

    static func commandName(_ type: UInt32) -> String {
        switch type {
        case Command.getDisplayInfo: return "GET_DISPLAY_INFO"
        case Command.resourceCreate2D: return "RESOURCE_CREATE_2D"
        case Command.resourceUnref: return "RESOURCE_UNREF"
        case Command.setScanout: return "SET_SCANOUT"
        case Command.resourceFlush: return "RESOURCE_FLUSH"
        case Command.transferToHost2D: return "TRANSFER_TO_HOST_2D"
        case Command.resourceAttachBacking: return "RESOURCE_ATTACH_BACKING"
        case Command.resourceDetachBacking: return "RESOURCE_DETACH_BACKING"
        case Command.updateCursor: return "UPDATE_CURSOR"
        case Command.moveCursor: return "MOVE_CURSOR"
        case Command.ctxCreate: return "CTX_CREATE"
        case Command.ctxDestroy: return "CTX_DESTROY"
        case Command.ctxAttachResource: return "CTX_ATTACH_RESOURCE"
        case Command.ctxDetachResource: return "CTX_DETACH_RESOURCE"
        case Command.resourceCreate3D: return "RESOURCE_CREATE_3D"
        case Command.transferToHost3D: return "TRANSFER_TO_HOST_3D"
        case Command.transferFromHost3D: return "TRANSFER_FROM_HOST_3D"
        case Command.submit3D: return "SUBMIT_3D"
        case Command.resourceMapBlob: return "RESOURCE_MAP_BLOB"
        case Command.resourceUnmapBlob: return "RESOURCE_UNMAP_BLOB"
        case Command.resourceCreateBlob: return "RESOURCE_CREATE_BLOB"
        case Command.setScanoutBlob: return "SET_SCANOUT_BLOB"
        default: return "0x" + String(type, radix: 16)
        }
    }
}

// MARK: - Little endian helpers

private func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

private func littleEndian64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
    UInt64(littleEndian32(bytes, at: offset))
        | (UInt64(littleEndian32(bytes, at: offset + 4)) << 32)
}

private func littleEndianBytes(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}

private func littleEndianBytes(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}

/// The control reply header (`virtio_gpu_ctrl_hdr`, 24 bytes) as a value: the type and flags,
/// the fence id, then the context, the ring index and zero padding. Built without allocation.
struct ReplyHeader {
    static let size = 24

    private let type: UInt32
    private let flags: UInt32
    private let fence: UInt64
    private let context: UInt32
    private let ringIndex: UInt8

    /// Like the old byte builder: a request with the fence flag gets the fence echoed back (with
    /// its ring-index flag); any other reply carries zeros in the fence fields.
    init(type: UInt32, request: VirtioGPU.ControlHeader?) {
        self.type = type
        if let request, request.flags & VirtioGPU.flagFence != 0 {
            flags = VirtioGPU.flagFence | (request.flags & VirtioGPU.flagInfoRingIndex)
            fence = request.fence
            ringIndex = request.ringIndex
        } else {
            flags = 0
            fence = 0
            ringIndex = 0
        }
        context = request?.context ?? 0
    }

    /// The 24 bytes, little endian, handed to `body` without a copy.
    func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) -> Result) -> Result {
        var words: (UInt64, UInt64, UInt64) = (
            (UInt64(flags) << 32 | UInt64(type)).littleEndian,
            fence.littleEndian,
            (UInt64(ringIndex) << 32 | UInt64(context)).littleEndian
        )
        return Swift.withUnsafeBytes(of: &words) { body($0) }
    }

    /// The 24 bytes as an array, for tests and the golden comparison.
    var bytes: [UInt8] {
        withUnsafeBytes { Array($0) }
    }
}

/// A control reply: the header value, then the payload that follows it.
struct ControlReply {
    var header: ReplyHeader
    var payload: [UInt8]
}
