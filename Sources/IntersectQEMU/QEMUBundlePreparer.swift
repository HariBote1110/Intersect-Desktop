// Prepares the files inside `<bundle>/qemu/` that QEMU needs before it can start.

import Foundation
import IntersectCore

/// Fills in the per-bundle QEMU files: the folder itself, the UUID, the UEFI
/// variables store and the swtpm state directory.
///
/// The work is idempotent: anything that already exists is left as it is.
public enum QEMUBundlePreparer {

    /// The largest `qemu/uuid` file the backend accepts.
    private static let maximumUUIDByteCount = 1024

    /// Reads the UUID stored at `url`, under the rules the planner and the preparer share.
    ///
    /// - Throws: `QEMUBackendError.corruptUUID` when the item is missing, is not a
    ///   regular file, holds more than 1024 bytes, is not UTF-8, or does not parse as a
    ///   UUID once surrounding whitespace is removed.
    static func readStoredUUID(at url: URL) throws -> UUID {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else {
            throw QEMUBackendError.corruptUUID
        }

        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maximumUUIDByteCount else {
            throw QEMUBackendError.corruptUUID
        }

        guard let data = try? Data(contentsOf: url),
              data.count <= maximumUUIDByteCount,
              let stored = String(data: data, encoding: .utf8) else {
            throw QEMUBackendError.corruptUUID
        }

        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else {
            throw QEMUBackendError.corruptUUID
        }
        return uuid
    }

    /// Creates the missing parts of `qemu/` inside `bundle`.
    ///
    /// - Throws: `QEMUBackendError.corruptUUID` when `qemu/uuid` exists but does
    ///   not hold a UUID; `QEMUBackendError.invalidBundleItem` when an existing item
    ///   has the wrong kind; any file-system error encountered on the way.
    public static func prepare(bundle: VMBundle, tools: QEMUToolPaths) throws {
        let fileManager = FileManager.default

        // 1. qemu/ itself.
        let qemuDirectory = bundle.url.appendingPathComponent("qemu", isDirectory: true)
        if let kind = itemKind(at: qemuDirectory) {
            guard kind == .typeDirectory else {
                throw QEMUBackendError.invalidBundleItem("qemu")
            }
        } else {
            try fileManager.createDirectory(at: qemuDirectory, withIntermediateDirectories: true)
        }

        // 2. qemu/uuid.
        try prepareUUID(in: qemuDirectory)

        // 3. UEFI variable store.
        let firmwareVariables = qemuDirectory.appendingPathComponent("efi-vars.fd")
        if let kind = itemKind(at: firmwareVariables) {
            guard kind == .typeRegular else {
                throw QEMUBackendError.invalidBundleItem("qemu/efi-vars.fd")
            }
        } else {
            try fileManager.copyItem(at: tools.firmwareVarsTemplate, to: firmwareVariables)
        }

        // 4. swtpm state directory.
        let tpmDirectory = qemuDirectory.appendingPathComponent("tpm", isDirectory: true)
        if let kind = itemKind(at: tpmDirectory) {
            guard kind == .typeDirectory else {
                throw QEMUBackendError.invalidBundleItem("qemu/tpm")
            }
        } else {
            try fileManager.createDirectory(at: tpmDirectory, withIntermediateDirectories: true)
        }
    }

    /// The kind of the item at `url`, without following symbolic links.
    ///
    /// - Returns: `nil` when nothing exists at the path; a broken symbolic link reports
    ///   `.typeSymbolicLink`.
    private static func itemKind(at url: URL) -> FileAttributeType? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[.type] as? FileAttributeType
    }

    /// Writes a fresh UUID when none is stored, otherwise validates the stored one.
    private static func prepareUUID(in qemuDirectory: URL) throws {
        let uuidURL = qemuDirectory.appendingPathComponent("uuid")

        guard itemKind(at: uuidURL) != nil else {
            let contents = UUID().uuidString.lowercased() + "\n"
            try Data(contents.utf8).write(to: uuidURL, options: .atomic)
            return
        }

        _ = try readStoredUUID(at: uuidURL)
    }
}
