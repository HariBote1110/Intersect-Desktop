// Prepares the files inside `<bundle>/qemu/` that QEMU needs before it can start.

import Foundation
import IntersectCore

/// Fills in the per-bundle QEMU files: the folder itself, the UUID, the UEFI
/// variables store and the swtpm state directory.
///
/// The work is idempotent: anything that already exists is left as it is.
public enum QEMUBundlePreparer {

    /// Creates the missing parts of `qemu/` inside `bundle`.
    ///
    /// - Throws: `QEMUBackendError.corruptUUID` when `qemu/uuid` exists but does
    ///   not hold a UUID; any file-system error encountered on the way.
    public static func prepare(bundle: VMBundle, tools: QEMUToolPaths) throws {
        let fileManager = FileManager.default

        let qemuDirectory = bundle.url.appendingPathComponent("qemu", isDirectory: true)
        try fileManager.createDirectory(at: qemuDirectory, withIntermediateDirectories: true)

        try prepareUUID(in: qemuDirectory, fileManager: fileManager)

        let firmwareVariables = qemuDirectory.appendingPathComponent("efi-vars.fd")
        if !fileManager.fileExists(atPath: firmwareVariables.path) {
            try fileManager.copyItem(at: tools.firmwareVarsTemplate, to: firmwareVariables)
        }

        let tpmDirectory = qemuDirectory.appendingPathComponent("tpm", isDirectory: true)
        try fileManager.createDirectory(at: tpmDirectory, withIntermediateDirectories: true)
    }

    /// Writes a fresh UUID when none is stored, otherwise validates the stored one.
    private static func prepareUUID(in qemuDirectory: URL, fileManager: FileManager) throws {
        let uuidURL = qemuDirectory.appendingPathComponent("uuid")

        guard fileManager.fileExists(atPath: uuidURL.path) else {
            let contents = UUID().uuidString.lowercased() + "\n"
            try Data(contents.utf8).write(to: uuidURL, options: .atomic)
            return
        }

        let stored = try String(contentsOf: uuidURL, encoding: .utf8)
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: trimmed) != nil else {
            throw QEMUBackendError.corruptUUID
        }
    }
}
