import Foundation
import SecantTPM

/// The TPM engine of one machine, with the file that keeps its state.
///
/// The engine holds the NV state in memory. After each command that changed it, this
/// class writes the state to the file (atomically, through `TPMStateFile`). The
/// machine also calls `persistIfChanged()` when it is released. Only one engine may
/// exist per process, so releasing this object is what lets a restart build a new one.
package final class TPMHost: @unchecked Sendable {
    private let engine: TPMEngine
    private let stateFile: TPMStateFile
    private let onWarning: (String) -> Void
    private let lock = NSLock()
    /// The NV generation last written to the file, or nil while nothing has been written.
    private var savedGeneration: UInt64?

    /// True when the state came from an existing file; false for a fresh manufacture.
    package let loadedFromFile: Bool

    /// Loads the state at `stateURL` (or manufactures a TPM when there is no file), powers
    /// the engine on, and writes a new file at once so that a fresh TPM keeps its identity.
    package init(stateURL: URL, onWarning: @escaping (String) -> Void) throws {
        stateFile = TPMStateFile(url: stateURL)
        self.onWarning = onWarning
        let image = try stateFile.load()
        loadedFromFile = image != nil
        engine = try TPMEngine(state: image)
        try engine.powerOn()
        if image != nil {
            savedGeneration = engine.stateGeneration
        } else {
            try stateFile.save(engine.stateImage())
            savedGeneration = engine.stateGeneration
        }
    }

    /// Runs one command, then saves the state if the command changed it.
    package func execute(_ command: [UInt8]) -> [UInt8] {
        lock.withLock {
            let response = engine.execute(command)
            persistLocked()
            return response
        }
    }

    /// Saves the state if it has changed since the last save. Failures are reported
    /// through `onWarning` and retried at the next change.
    package func persistIfChanged() {
        lock.withLock {
            persistLocked()
        }
    }

    private func persistLocked() {
        let generation = engine.stateGeneration
        guard savedGeneration != generation else { return }
        do {
            try stateFile.save(engine.stateImage())
            savedGeneration = generation
        } catch {
            onWarning("TPM state not saved to \(stateFile.url.path): \(error)")
        }
    }
}
