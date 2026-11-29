import Foundation

/// The capset id of Neptune, the host side of the virtio-gpu 3D path (virglrenderer
/// with Neptune, see progress/secant-virtio-gpu-3d.md).
public let neptuneCapsetID: UInt32 = 7

/// The granule sizes a blob mapping may be aligned to. The hypervisor maps guest memory in
/// the VM's IPA granule: 16 KiB by default on Apple silicon, 4 KiB where the VM asks for it
/// (macOS 26, `hv_vm_config_set_ipa_granule`).
public enum BlobMapGranule {
    public static let fourKiB: UInt64 = 4 * 1024
    public static let sixteenKiB: UInt64 = 16 * 1024
}

/// One capability set the device serves through `GET_CAPSET_INFO` and `GET_CAPSET`
/// (virtio-gpu, `struct virtio_gpu_get_capset_info`). `data.count` is the
/// `capset_max_size` the device reports.
public struct GPUCapset: Sendable, Equatable {
    public var id: UInt32
    public var maxVersion: UInt32
    public var data: [UInt8]

    public init(id: UInt32, maxVersion: UInt32, data: [UInt8]) {
        self.id = id
        self.maxVersion = maxVersion
        self.data = data
    }
}

/// The 3D side of a virtio-gpu device: the capsets it offers. A device with a 3D
/// configuration offers the VIRGL, RESOURCE_BLOB and CONTEXT_INIT feature bits and
/// reports one `num_capsets` per entry.
public struct GPU3DConfiguration: @unchecked Sendable {
    public var capsets: [GPUCapset]
    /// Length of the host visible shared memory region (blob resources are mapped
    /// into it). Defaults to 8 GiB, as UTM configures `hostmem`.
    public var hostVisibleSize: UInt64
    /// The renderer that serves the 3D commands and the capsets. Nil keeps the 3D
    /// device without a renderer: static capsets and every 3D command refused.
    public var backend: (any GPU3DBackend)?
    /// Makes the renderer on the device's GPU thread. The device runs it once, while it is
    /// created, and waits for it: the capsets must be known before the guest boots. A throw
    /// fails the device's creation. Used when `backend` is nil; Secant opens virglrenderer
    /// here, since its EGL context is current only on the thread that made it.
    public var makeBackend: (@Sendable () throws -> any GPU3DBackend)?
    /// The alignment of a blob mapping: its offset in the host visible region, its
    /// length and its host pointer are multiples of it. It is the VM's IPA granule (see
    /// `BlobMapGranule`), so the device refuses a map at any other offset.
    public var blobMapGranule: UInt64

    public init(capsets: [GPUCapset],
                hostVisibleSize: UInt64 = 8 << 30,
                backend: (any GPU3DBackend)? = nil,
                makeBackend: (@Sendable () throws -> any GPU3DBackend)? = nil,
                blobMapGranule: UInt64 = BlobMapGranule.sixteenKiB) {
        self.capsets = capsets
        self.hostVisibleSize = hostVisibleSize
        self.backend = backend
        self.makeBackend = makeBackend
        self.blobMapGranule = blobMapGranule
    }

    /// Neptune only: capset 7, max version 0, 60 bytes. The first word is the wire
    /// format version (2); caps_flags and the rest are zero.
    public static let neptuneOnly = GPU3DConfiguration(capsets: [
        GPUCapset(
            id: neptuneCapsetID,
            maxVersion: 0,
            data: littleEndianWord(2) + [UInt8](repeating: 0, count: 56)
        ),
    ])
}

private func littleEndianWord(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}
