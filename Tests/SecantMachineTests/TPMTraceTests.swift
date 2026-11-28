import Testing

@testable import SecantMachine

@Suite("TPM command trace")
struct TPMTraceTests {
    @Test("The trace line takes the command code from bytes 6..9 and the response code from the same offset")
    func decodesCommandAndResponseCodes() {
        // TPM2_Startup (0x144) command: tag 0x8001, size 12, code 0x00000144, startup type 0x0000.
        let command: [UInt8] = [0x80, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x01, 0x44, 0x00, 0x00]
        // Success response: tag 0x8001, size 10, response code 0x00000000.
        let response: [UInt8] = [0x80, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00]
        #expect(tpmTraceLine(command: command, response: response) == "[v2] tpm: cc=0x00000144 rc=0x000")
    }

    @Test("A TPM_RC_INITIALIZE style response code is printed in full")
    func printsNonZeroResponseCode() {
        // GetCapability (0x17A) command; response code 0x00000100 (TPM_RC_INITIALIZE).
        let command: [UInt8] = [0x80, 0x01, 0x00, 0x00, 0x00, 0x16, 0x00, 0x00, 0x01, 0x7A]
        let response: [UInt8] = [0x80, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x01, 0x00]
        #expect(tpmTraceLine(command: command, response: response) == "[v2] tpm: cc=0x0000017a rc=0x100")
    }

    @Test("A short buffer yields no trace line instead of trapping")
    func shortBufferGivesNil() {
        #expect(tpmTraceLine(command: [0x80, 0x01], response: []) == nil)
    }
}
