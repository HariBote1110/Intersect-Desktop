// Errors raised while planning a Secant launch from a VM bundle.

import Foundation

/// The first check a Secant launch request fails.
public enum SecantBackendError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The definition's backend raw value; anything other than `intersect`.
    case wrongBackend(String)
    /// The guest's raw value; anything other than `windows-arm`.
    case unsupportedGuest(String)
    /// Relative path of a file the bundle is missing, such as `secant/SECANT_EFI.fd`.
    case notPrepared(String)
    /// Relative path of a bundle item of the wrong kind, such as a directory at `secant/SECANT_EFI.fd`.
    case invalidBundleItem(String)
    /// Defensive: schema validation already rejects a definition without disks.
    case noDisk
    case tooManyDisks(Int)
    case tooManyInstallMedia(Int)
    case tooManySharedFolders(Int)
    /// `SecantMachineConfiguration.validate()` refused the mapped configuration; the text is its description.
    case invalidConfiguration(String)
    /// The definition asks for virtio-gpu 3D, but the launch uses ramfb graphics.
    case virtioGPU3DNeedsVirtioGPU
    /// No gpu-deps prefix holds the renderer library; the paths tried, in the order they were tried.
    case gpuDepsNotFound(searched: [String])

    public var description: String {
        switch self {
        case .wrongBackend(let raw):
            return "the backend \"\(raw)\" is not handled by Secant; expected \"intersect\""
        case .unsupportedGuest(let raw):
            return "the guest \"\(raw)\" cannot run on Secant yet; only windows-arm is supported"
        case .notPrepared(let path):
            return "the VM bundle is not prepared: \(path) is missing"
        case .invalidBundleItem(let path):
            return "the VM bundle has an item of the wrong kind at \(path)"
        case .noDisk:
            return "Secant needs one disk"
        case .tooManyDisks(let count):
            return "Secant supports one disk, got \(count)"
        case .tooManyInstallMedia(let count):
            return "Secant supports one install medium, got \(count)"
        case .tooManySharedFolders(let count):
            return "Secant supports one shared folder, got \(count)"
        case .invalidConfiguration(let text):
            return "invalid Secant configuration: \(text)"
        case .virtioGPU3DNeedsVirtioGPU:
            return "3D graphics needs virtio-gpu; the display is ramfb"
        case .gpuDepsNotFound(let searched):
            let tried = searched.isEmpty ? "no location was available" : searched.joined(separator: ", ")
            return "the 3D renderer libraries (lib/libvirglrenderer.dylib) were not found; "
                + "tried: \(tried). Set INTERSECT_GPU_DEPS to a gpu-deps prefix"
        }
    }
}
