// Prepares the files inside `<bundle>/secant/` that Secant needs before it can start.

import Foundation
import IntersectCore

/// Host files Secant needs, copied into a bundle.
public struct SecantToolPaths: Sendable, Equatable {
    /// The firmware image, `SECANT_EFI.fd`.
    public var firmware: URL

    public init(firmware: URL) {
        self.firmware = firmware
    }
}

/// Fills in the per-bundle Secant files: the `secant/` folder and the firmware image.
///
/// The UEFI variable store (`secant/efi-vars.fd`) is not created here; Secant creates it on
/// first boot. The work is idempotent: anything that already exists is left as it is.
/// The firmware copy is never refreshed, so a VM keeps the firmware it was installed with
/// even when the source image changes later.
public enum SecantBundlePreparer {

    /// Creates the missing parts of `secant/` inside `bundle`.
    ///
    /// - Throws: `SecantBackendError.invalidBundleItem` when an existing item has the wrong kind;
    ///   any file-system error encountered on the way.
    public static func prepare(bundle: VMBundle, tools: SecantToolPaths) throws {
        let fileManager = FileManager.default

        // 1. secant/ itself.
        let secantDirectory = bundle.url.appendingPathComponent("secant", isDirectory: true)
        if let kind = itemKind(at: secantDirectory) {
            guard kind == .typeDirectory else {
                throw SecantBackendError.invalidBundleItem("secant")
            }
        } else {
            try fileManager.createDirectory(at: secantDirectory, withIntermediateDirectories: true)
        }

        // 2. Firmware image.
        let firmware = secantDirectory.appendingPathComponent("SECANT_EFI.fd")
        if let kind = itemKind(at: firmware) {
            guard kind == .typeRegular else {
                throw SecantBackendError.invalidBundleItem("secant/SECANT_EFI.fd")
            }
        } else {
            try fileManager.copyItem(at: tools.firmware, to: firmware)
        }

        // 3. UEFI variable store: left to Secant, but must not be a directory or a link.
        let variables = secantDirectory.appendingPathComponent("efi-vars.fd")
        if let kind = itemKind(at: variables) {
            guard kind == .typeRegular else {
                throw SecantBackendError.invalidBundleItem("secant/efi-vars.fd")
            }
        }
    }

    /// The kind of the item at `url`, without following symbolic links.
    ///
    /// - Returns: `nil` when nothing exists at the path; a broken symbolic link reports
    ///   `.typeSymbolicLink`.
    static func itemKind(at url: URL) -> FileAttributeType? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[.type] as? FileAttributeType
    }
}
