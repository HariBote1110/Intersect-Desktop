import CryptoKit
import Foundation
import Testing

@testable import SecantTPM

// The engine is global C state (one TPM per process), so every test that touches it
// runs in one serialised suite.
@Suite("SecantTPM engine", .serialized)
struct TPMEngineTests {
    private let nvIndex: UInt32 = 0x0100_0100

    // Manufactures a TPM, writes an NV index, and returns the saved image. The engine
    // is released before returning, so the next engine can start.
    private func writeNVAndSave(_ payload: [UInt8]) throws -> Data {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))
        try expectSuccess(tpm.execute(TPMCommand.nvDefineSpace(index: nvIndex, size: UInt16(payload.count))))
        try expectSuccess(tpm.execute(TPMCommand.nvWrite(index: nvIndex, offset: 0, data: payload)))
        return tpm.stateImage()
    }

    private func expectSuccess(_ bytes: [UInt8]) throws {
        let response = TPMResponse(bytes)
        guard response.responseCode == 0 else {
            throw TPMTestFailure.responseCode(response.responseCode)
        }
    }

    @Test func startupSucceedsOnFreshEngine() throws {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        let response = TPMResponse(tpm.execute(TPMCommand.startupClear()))
        #expect(response.responseCode == 0)
    }

    @Test func getRandomReturnsRequestedBytesAndVaries() throws {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))

        let first = TPMResponse(tpm.execute(TPMCommand.getRandom(count: 16)))
        let second = TPMResponse(tpm.execute(TPMCommand.getRandom(count: 16)))
        #expect(first.responseCode == 0)
        #expect(second.responseCode == 0)

        // TPM2B_DIGEST: a 16-bit size, then the bytes.
        let firstBytes = Array(first.parameters.dropFirst(2))
        let secondBytes = Array(second.parameters.dropFirst(2))
        #expect(firstBytes.count == 16)
        #expect(secondBytes.count == 16)
        #expect(firstBytes != secondBytes)
    }

    @Test func getCapabilityListsSHA256PCRBank() throws {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))

        let response = TPMResponse(tpm.execute(TPMCommand.getCapabilityPCRs()))
        #expect(response.responseCode == 0)
        let hashes = response.pcrSelectionHashes
        #expect(hashes.contains(TPMCommand.sha256))
    }

    @Test func pcrExtendThenReadMatchesSHA256Chain() throws {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))

        let event = Array(SHA256.hash(data: Data("secant".utf8)))
        try expectSuccess(tpm.execute(TPMCommand.pcrExtend(pcr: 16, hashAlg: TPMCommand.sha256, digest: event)))

        // PCR 16 starts at zero after Startup(CLEAR); the new value is H(old || digest).
        let oldValue = [UInt8](repeating: 0, count: 32)
        let expected = Array(SHA256.hash(data: Data(oldValue + event)))

        let read = TPMResponse(tpm.execute(TPMCommand.pcrRead(pcr: 16, hashAlg: TPMCommand.sha256)))
        #expect(read.responseCode == 0)
        // TPML_DIGEST holds one TPM2B_DIGEST at the end of the parameters.
        #expect(Array(read.parameters.suffix(32)) == expected)
    }

    @Test func nvDataSurvivesSaveAndLoad() throws {
        let payload: [UInt8] = Array("secant-tpm-persistence".utf8)
        let image = try writeNVAndSave(payload)
        #expect(image.count == TPMEngine.nvImageSize)

        let tpm = try TPMEngine(state: image)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))
        let read = TPMResponse(tpm.execute(TPMCommand.nvRead(index: nvIndex, offset: 0, size: UInt16(payload.count))))
        #expect(read.responseCode == 0)
        // TPM2B_MaxNvBuffer: a 16-bit size, then the bytes.
        #expect(Array(read.parameters.dropFirst(2)) == payload)
    }

    @Test func stateGenerationRisesWhenNVChanges() throws {
        let tpm = try TPMEngine(state: nil)
        try tpm.powerOn()
        try expectSuccess(tpm.execute(TPMCommand.startupClear()))
        let before = tpm.stateGeneration

        try expectSuccess(tpm.execute(TPMCommand.nvDefineSpace(index: nvIndex, size: 8)))
        #expect(tpm.stateGeneration > before)
    }

    @Test func secondEngineIsRejectedWhileFirstIsAlive() throws {
        let first = try TPMEngine(state: nil)
        withExtendedLifetime(first) {
            #expect(throws: TPMEngineError.alreadyInUse) {
                _ = try TPMEngine(state: nil)
            }
        }
    }

    @Test func wrongSizeImageIsRejected() {
        let short = Data(count: 10)
        #expect(throws: TPMEngineError.stateSizeMismatch(expected: TPMEngine.nvImageSize, actual: 10)) {
            _ = try TPMEngine(state: short)
        }
    }
}

enum TPMTestFailure: Error {
    case responseCode(UInt32)
}
