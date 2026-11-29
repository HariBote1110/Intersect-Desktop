import Foundation
import SecantCore

/// Maps the blobs that the renderer mapped into the guest's host visible region with
/// hv_vm_map, so that guest accesses to `BAR4 + offset` reach the renderer's memory (stage
/// E3e; see progress/secant-virtio-gpu-3d.md). `VirtioGPU` reports each map and unmap through
/// `blobMapped`; this class does the hypervisor calls and keeps the table of what it installed.
///
/// The table records the guest address each mapping was installed at, so an unmap removes
/// the right range even after the region moved. Maps and unmaps take the mapper's lock, and
/// the hypervisor calls run under it; the device calls the hook outside its own lock.
final class GuestBlobMapper: @unchecked Sendable {
    private struct Installed {
        var ipa: UInt64
        var size: UInt64
    }

    private let lock = NSLock()
    /// Installed mappings by region offset. Guarded by `lock`.
    private var installed: [UInt64: Installed] = [:]
    private let hostVisibleBase: @Sendable () -> UInt64?
    private let map: @Sendable (UnsafeMutableRawPointer, UInt64, UInt64) -> Int32
    private let unmap: @Sendable (UInt64, UInt64) -> Int32
    private let log: @Sendable (String) -> Void
    /// The VM's IPA granule: the offset, the guest address, the host pointer and the size
    /// of a mapping are multiples of it.
    private let granule: UInt64

    /// - Parameters:
    ///   - hostVisibleBase: The region's guest-physical base now, nil when it is not mapped.
    ///   - map: `hv_vm_map` for (host pointer, guest address, size); 0 on success.
    ///   - unmap: `hv_vm_unmap` for (guest address, size); 0 on success.
    ///   - log: Receives the refusals and failures.
    ///   - granule: The VM's IPA granule (`BlobMapGranule`).
    init(hostVisibleBase: @escaping @Sendable () -> UInt64?,
         map: @escaping @Sendable (UnsafeMutableRawPointer, UInt64, UInt64) -> Int32,
         unmap: @escaping @Sendable (UInt64, UInt64) -> Int32,
         log: @escaping @Sendable (String) -> Void,
         granule: UInt64 = BlobMapGranule.sixteenKiB) {
        self.hostVisibleBase = hostVisibleBase
        self.map = map
        self.unmap = unmap
        self.log = log
        self.granule = granule
    }

    /// How many mappings are installed in the guest address space.
    var installedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return installed.count
    }

    /// The hook for `VirtioGPU.blobMapped`: a mapping is installed at base + offset, and a
    /// nil mapping removes what was installed for the offset. A mapping that arrives while
    /// the region has no base waits for the base; the device reports it again then.
    func blobMapped(offset: UInt64, mapping: GPUBlobMapping?) {
        lock.lock()
        defer { lock.unlock() }

        guard let mapping else {
            guard let old = installed.removeValue(forKey: offset) else { return }
            if unmap(old.ipa, old.size) != 0 {
                log("ERROR: hv_vm_unmap of the blob at offset \(hex(offset)) failed")
            }
            return
        }
        guard let base = hostVisibleBase() else { return }

        let ipa = base + offset
        // Whole granules only: the rest of a blob whose size is not a multiple stays unmapped.
        let size = mapping.size / granule * granule
        let pointer = UInt64(UInt(bitPattern: mapping.pointer))
        guard size > 0, ipa % granule == 0, pointer % granule == 0 else {
            log("[v2] blob at offset \(hex(offset)) not mapped: pointer \(hex(pointer)), guest address \(hex(ipa)),"
                + " size \(mapping.size) is not granule aligned or too small")
            return
        }
        if let stale = installed.removeValue(forKey: offset) {
            _ = unmap(stale.ipa, stale.size)
        }
        guard map(mapping.pointer, ipa, size) == 0 else {
            log("ERROR: hv_vm_map of the blob at offset \(hex(offset)) (guest address \(hex(ipa)), size \(size)) failed")
            return
        }
        installed[offset] = Installed(ipa: ipa, size: size)
    }

    private func hex(_ value: UInt64) -> String {
        "0x" + String(value, radix: 16)
    }
}
