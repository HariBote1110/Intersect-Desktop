import Foundation
import Synchronization
import SecantTPMCore

public enum TPMEngineError: Error, Equatable {
    /// Another TPMEngine is alive. The reference implementation is global, so only one may exist.
    case alreadyInUse
    /// The NV image is not the size the engine uses.
    case stateSizeMismatch(expected: Int, actual: Int)
    /// secant_tpm_init returned a non-zero code.
    case initialisationFailed(code: Int32)
    /// secant_tpm_power_on returned a non-zero code.
    case powerOnFailed(code: Int32)
}

/// One TPM 2.0 engine for this process. Its state is global C state, so calls go
/// through a lock and only one engine may exist at a time.
public final class TPMEngine: @unchecked Sendable {
    /// Size in bytes of the NV image: the state that `stateImage()` returns and `init(state:)` takes.
    public static let nvImageSize: Int = Int(secant_tpm_nv_size())

    /// Largest response the TPM returns (MAX_RESPONSE_SIZE is 4096 - 0x80, so 4096 is always enough).
    private static let responseCapacity = 4096

    private static let claimed = Mutex(false)

    private let lock = NSLock()
    private var poweredOn = false

    /// Manufactures a new TPM when `state` is nil; otherwise loads the saved NV image.
    /// The engine is not powered on; call `powerOn()` before `execute`.
    public init(state: Data?) throws {
        try TPMEngine.claimProcess()
        do {
            let code: Int32
            if let state {
                guard state.count == TPMEngine.nvImageSize else {
                    throw TPMEngineError.stateSizeMismatch(expected: TPMEngine.nvImageSize, actual: state.count)
                }
                code = state.withUnsafeBytes { raw in
                    secant_tpm_init(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count)
                }
            } else {
                code = secant_tpm_init(nil, 0)
            }
            guard code == 0 else {
                throw TPMEngineError.initialisationFailed(code: code)
            }
        } catch {
            TPMEngine.releaseProcess()
            throw error
        }
    }

    deinit {
        if poweredOn {
            _ = secant_tpm_power_off()
        }
        TPMEngine.releaseProcess()
    }

    public func powerOn() throws {
        try lock.withLock {
            let code = secant_tpm_power_on()
            guard code == 0 else {
                throw TPMEngineError.powerOnFailed(code: code)
            }
            poweredOn = true
        }
    }

    public func powerOff() {
        lock.withLock {
            _ = secant_tpm_power_off()
            poweredOn = false
        }
    }

    /// Runs one command and returns its response. An empty array means the TPM is not powered on.
    public func execute(_ command: [UInt8], locality: UInt8 = 0) -> [UInt8] {
        lock.withLock {
            var response = [UInt8](repeating: 0, count: TPMEngine.responseCapacity)
            let length = command.withUnsafeBufferPointer { cmd in
                response.withUnsafeMutableBufferPointer { rsp in
                    secant_tpm_execute(
                        locality, cmd.baseAddress, UInt32(cmd.count), rsp.baseAddress, UInt32(rsp.count)
                    )
                }
            }
            return Array(response.prefix(Int(length)))
        }
    }

    /// Increases each time a commit changes the NV image.
    public var stateGeneration: UInt64 {
        lock.withLock { secant_tpm_nv_generation() }
    }

    /// A copy of the current NV image, ready to save with `TPMStateFile`.
    public func stateImage() -> Data {
        lock.withLock {
            var image = Data(count: TPMEngine.nvImageSize)
            let code = image.withUnsafeMutableBytes { raw in
                secant_tpm_nv_copy(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count)
            }
            precondition(code == 0, "secant_tpm_nv_copy: buffer is the NV image size")
            return image
        }
    }

    // MARK: - Process-wide claim

    private static func claimProcess() throws {
        try claimed.withLock { inUse in
            if inUse {
                throw TPMEngineError.alreadyInUse
            }
            inUse = true
        }
    }

    private static func releaseProcess() {
        claimed.withLock { $0 = false }
    }
}
