import Foundation
import SecantCore
import Testing

@testable import SecantTPM

// Drives the CRB device with the real engine, the way edk2 does: request locality 0,
// cmdReady, write TPM2_Startup(CLEAR) into the data buffer, START, read the response.
extension TPMEngineTests {
    @Test("TPM2_Startup(CLEAR) through the CRB device returns TPM_RC_SUCCESS")
    func startupThroughCRB() throws {
        let engine = try TPMEngine(state: nil)
        try engine.powerOn()
        let base: UInt64 = 0x0C00_0000
        let device = TPMCRBDevice(base: base, executor: { engine.execute($0) })

        device.write(offset: 0x08, width: 4, value: 0x1)                    // requestAccess
        #expect(device.read(offset: 0x0C, width: 4) == 0x1)
        device.write(offset: 0x40, width: 4, value: 0x1)                    // cmdReady
        let command = TPMCommand.startupClear()
        for (index, byte) in command.enumerated() {
            device.write(offset: 0x80 + UInt64(index), width: 1, value: UInt64(byte))
        }
        device.write(offset: 0x58, width: 4, value: 0xF80)                  // CMD_SIZE
        device.write(offset: 0x4C, width: 4, value: 0x1)                    // START

        #expect(device.read(offset: 0x4C, width: 4) == 0)
        let responseCode = device.read(offset: 0x86, width: 4)
        #expect(responseCode == 0)                                          // TPM_RC_SUCCESS
        #expect(device.read(offset: 0x82, width: 4) == 0x0A00_0000)         // response size 10, big endian
    }
}
