import Hypervisor
import SecantCore

/// Chooses the blob map granule of a VM, which is the IPA granule the VM is created with
/// (stage E3f; see progress/secant-virtio-gpu-3d.md). Only a 3D VM asks for 4 KiB, because
/// the guest packs its HOST3D blobs at 4 KiB granularity. Any other VM, or a VM whose
/// request fails or is unavailable, keeps the 16 KiB default, and the log says why.
///
/// - Parameters:
///   - threeD: Whether the VM has the virtio-gpu 3D device.
///   - setGranule: `hv_vm_config_set_ipa_granule` on the VM's configuration, returning its
///     result. Nil when the API is not available (macOS before 26).
///   - log: Receives one `[v2]` line about the granule.
/// - Returns: The granule in bytes, which the blob mapper and the device align to.
@available(macOS 26.0, *)
func chooseBlobMapGranule(threeD: Bool,
                          setGranule: ((hv_ipa_granule_t) -> hv_return_t)?,
                          log: (String) -> Void) -> UInt64 {
    guard threeD else { return BlobMapGranule.sixteenKiB }
    guard let setGranule else {
        log("[v2] 3D: IPA granule 16 KiB (hv_vm_config_set_ipa_granule is not available here)")
        return BlobMapGranule.sixteenKiB
    }
    let result = setGranule(HV_IPA_GRANULE_4KB)
    guard result == hv_return_t(HV_SUCCESS) else {
        log("[v2] 3D: setting the 4 KiB IPA granule failed (rc \(result)); IPA granule 16 KiB")
        return BlobMapGranule.sixteenKiB
    }
    log("[v2] 3D: IPA granule 4 KiB")
    return BlobMapGranule.fourKiB
}
