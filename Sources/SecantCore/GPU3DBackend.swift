import Foundation

/// A host memory range backing part of a guest resource: guest RAM translated to
/// host addresses by the device before it calls the backend.
public struct GPUHostIOVec: @unchecked Sendable, Equatable {
    public var base: UnsafeMutableRawPointer
    public var length: Int

    public init(base: UnsafeMutableRawPointer, length: Int) {
        self.base = base
        self.length = length
    }
}

/// `RESOURCE_CREATE_3D` arguments (virtio 1.2, 5.7.6.8, `virtio_gpu_resource_create_3d`).
public struct GPUResourceCreate3D: Sendable, Equatable {
    public var resourceID: UInt32
    public var target: UInt32
    public var format: UInt32
    public var bind: UInt32
    public var width: UInt32
    public var height: UInt32
    public var depth: UInt32
    public var arraySize: UInt32
    public var lastLevel: UInt32
    public var samples: UInt32
    public var flags: UInt32

    public init(resourceID: UInt32, target: UInt32, format: UInt32, bind: UInt32,
                width: UInt32, height: UInt32, depth: UInt32, arraySize: UInt32,
                lastLevel: UInt32, samples: UInt32, flags: UInt32) {
        self.resourceID = resourceID
        self.target = target
        self.format = format
        self.bind = bind
        self.width = width
        self.height = height
        self.depth = depth
        self.arraySize = arraySize
        self.lastLevel = lastLevel
        self.samples = samples
        self.flags = flags
    }
}

/// A 3D box: `virtio_gpu_box`.
public struct GPUBox: Sendable, Equatable {
    public var x: UInt32, y: UInt32, z: UInt32
    public var width: UInt32, height: UInt32, depth: UInt32

    public init(x: UInt32, y: UInt32, z: UInt32, width: UInt32, height: UInt32, depth: UInt32) {
        self.x = x
        self.y = y
        self.z = z
        self.width = width
        self.height = height
        self.depth = depth
    }
}

/// `TRANSFER_TO_HOST_3D` / `TRANSFER_FROM_HOST_3D` arguments.
public struct GPUTransfer3D: Sendable, Equatable {
    public var context: UInt32
    public var resourceID: UInt32
    public var box: GPUBox
    public var offset: UInt64
    public var level: UInt32
    public var stride: UInt32
    public var layerStride: UInt32

    public init(context: UInt32, resourceID: UInt32, box: GPUBox, offset: UInt64,
                level: UInt32, stride: UInt32, layerStride: UInt32) {
        self.context = context
        self.resourceID = resourceID
        self.box = box
        self.offset = offset
        self.level = level
        self.stride = stride
        self.layerStride = layerStride
    }
}

/// `RESOURCE_CREATE_BLOB` arguments (`virtio_gpu_resource_create_blob`).
public struct GPUBlobCreate: Sendable, Equatable {
    public var context: UInt32
    public var resourceID: UInt32
    /// VIRTIO_GPU_BLOB_MEM_GUEST (1), HOST3D (2), HOST3D_GUEST (3).
    public var blobMemory: UInt32
    /// VIRTIO_GPU_BLOB_FLAG_USE_MAPPABLE (1), USE_SHAREABLE (2), USE_CROSS_DEVICE (4).
    public var blobFlags: UInt32
    public var blobID: UInt64
    public var size: UInt64

    public init(context: UInt32, resourceID: UInt32, blobMemory: UInt32, blobFlags: UInt32,
                blobID: UInt64, size: UInt64) {
        self.context = context
        self.resourceID = resourceID
        self.blobMemory = blobMemory
        self.blobFlags = blobFlags
        self.blobID = blobID
        self.size = size
    }
}

/// A blob mapped into the host address space by the renderer.
public struct GPUBlobMapping: @unchecked Sendable {
    /// Host address of the mapping, page aligned.
    public var pointer: UnsafeMutableRawPointer
    public var size: UInt64
    /// VIRTIO_GPU_MAP_CACHE_* value for `RESP_OK_MAP_INFO`.
    public var mapInfo: UInt32

    public init(pointer: UnsafeMutableRawPointer, size: UInt64, mapInfo: UInt32) {
        self.pointer = pointer
        self.size = size
        self.mapInfo = mapInfo
    }
}

/// The layout of a resource the display shows: its size, its pixel format, and the
/// stride and offset of plane 0 inside the blob (from `SET_SCANOUT_BLOB`).
///
/// A 3D resource shown with `SET_SCANOUT` has no plane of its own: the layout is nil.
public struct GPUScanoutLayout: Sendable, Equatable {
    /// The width of the shown area, in pixels.
    public var width: UInt32
    /// The height of the shown area, in pixels.
    public var height: UInt32
    /// The virtio pixel format (see `VirtioGPU.Format`).
    public var format: UInt32
    /// The stride of one row of plane 0, in bytes.
    public var stride: UInt32
    /// The byte offset of the first pixel of plane 0.
    public var offset: UInt32

    public init(width: UInt32, height: UInt32, format: UInt32, stride: UInt32, offset: UInt32) {
        self.width = width
        self.height = height
        self.format = format
        self.stride = stride
        self.offset = offset
    }
}

/// The 3D renderer behind a virtio GPU device in 3D mode (stage E3; see
/// progress/secant-virtio-gpu-3d.md). `VirtioGPU` translates guest commands and
/// guest addresses, and the backend does the rendering — in Secant, virglrenderer
/// through the SecantVirgl module.
///
/// Threading: every method, and the `fenceRetired` handler, runs on the one GPU
/// thread the device owns. The backend never calls back on another thread. The
/// renderer's own threads may retire fences; they reach the device only through the
/// descriptors of `fenceDescriptor`, which the GPU thread watches.
///
/// Return codes follow virglrenderer: 0 on success, a negative errno otherwise.
public protocol GPU3DBackend: AnyObject {
    /// The capsets to report, in `GET_CAPSET_INFO` index order.
    var capsets: [GPUCapset] { get }
    /// Fills a capset's data for `GET_CAPSET`; nil when the id or version is unknown.
    func capsetData(id: UInt32, version: UInt32) -> [UInt8]?

    /// `CTX_CREATE`; `capsetID` 0 means the default (VIRGL2) context.
    func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32
    func destroyContext(id: UInt32)
    func attachResource(context: UInt32, resource: UInt32)
    func detachResource(context: UInt32, resource: UInt32)

    func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32
    /// Also used for 2D resources created while the device is in 3D mode.
    func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32
    func unrefResource(_ resourceID: UInt32)
    func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32
    func detachBacking(resourceID: UInt32)
    func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32
    func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32
    /// `SUBMIT_3D`; `commands` is the guest's command buffer (a multiple of 4 bytes), valid only
    /// for the duration of the call: a backend that keeps the bytes must copy them.
    func submit3D(context: UInt32, commands: UnsafeRawBufferPointer) -> Int32
    /// `SUBMIT_3D` with a mutable buffer so backends whose C API takes a non-const pointer
    /// (such as `virgl_renderer_submit_cmd`) can pass the buffer straight through without copying.
    func submit3D(context: UInt32, commands: UnsafeMutableRawBufferPointer) -> Int32

    func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32
    func mapBlob(resourceID: UInt32) -> GPUBlobMapping?
    func unmapBlob(resourceID: UInt32) -> Int32

    /// Creates a fence. `context` nil makes a global fence (no INFO_RING_IDX); otherwise
    /// a fence on `ringIndex` of that context.
    func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32
    /// A file descriptor that becomes readable when the renderer may have retired fences of
    /// `context` (nil: the global timeline), or -1 when the renderer has no such channel. The
    /// device waits on it while fences are pending and calls `poll()` after it wakes. Called
    /// on the GPU thread; the descriptor stays valid until the context is destroyed.
    func fenceDescriptor(context: UInt32?) -> Int32
    /// Lets the renderer retire fences. The device calls it while fences are pending: after
    /// a fence descriptor wakes it, or at the fallback interval for fences without one.
    func poll()
    /// Called from `poll()` (or any backend call) when a fence retires.
    var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)? { get set }

    /// Copies a resource's pixels for the display: `width × height` BGRA rows of
    /// `stride` bytes into `destination`. Returns false when the resource cannot be read.
    func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                    stride: Int, destination: UnsafeMutableRawPointer) -> Bool

    /// The renderer's `id<MTLTexture>` for the resource the display shows, or nil when the
    /// backend cannot share it.
    ///
    /// `layout` nil means a 3D resource shown with `SET_SCANOUT`; a layout means a blob
    /// shown with `SET_SCANOUT_BLOB`, whose plane 0 the layout describes. The returned
    /// object is the renderer's texture: the caller keeps its own reference, and the
    /// texture stays valid until `releaseScanoutTexture(resourceID:)` is called for it.
    ///
    /// Runs on the GPU thread, like every other backend call.
    func scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?) -> AnyObject?

    /// Releases the texture the backend handed out for the resource, when the device stops
    /// showing it. Runs on the GPU thread.
    func releaseScanoutTexture(resourceID: UInt32)
}

public extension GPU3DBackend {
    func submit3D(context: UInt32, commands: UnsafeMutableRawBufferPointer) -> Int32 {
        submit3D(context: context, commands: UnsafeRawBufferPointer(commands))
    }
}
