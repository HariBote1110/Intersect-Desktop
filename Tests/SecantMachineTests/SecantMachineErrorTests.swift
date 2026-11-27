import Foundation
import Testing

@testable import SecantMachine

@Suite("SecantMachineError")
struct SecantMachineErrorTests {

    // MARK: - Descriptions

    @Test("failed case prints its message unchanged")
    func failedDescription() {
        #expect(SecantMachineError.failed("cannot read /nonexistent").description
            == "cannot read /nonexistent")
    }

    @Test("hypervisor case prints the call and the status as 32-bit hex")
    func hypervisorDescription() {
        let error = SecantMachineError.hypervisor(call: "hv_vm_create",
                                                  status: Int32(bitPattern: 0xFAE9_4003))
        #expect(error.description == "hv_vm_create failed with 0xfae94003")
    }

    @Test("a zero status is printed as 0x00000000")
    func hypervisorZeroStatus() {
        let error = SecantMachineError.hypervisor(call: "hv_gic_reset", status: 0)
        #expect(error.description == "hv_gic_reset failed with 0x00000000")
    }

    // MARK: - File reading

    @Test("readFile throws the CLI text for a missing file")
    func readFileMissing() {
        #expect(throws: SecantMachineError.failed("cannot read /nonexistent")) {
            _ = try readFile("/nonexistent")
        }
    }

    @Test("inspectImageHeader refuses data shorter than the 64-byte header")
    func imageHeaderTooShort() {
        #expect(throws: SecantMachineError.failed(
            "kernel image is only 10 bytes; an arm64 Image header needs 64")
        ) {
            _ = try inspectImageHeader(Data(repeating: 0, count: 10))
        }
    }

    @Test("inspectImageHeader refuses a wrong magic at offset 56")
    func imageHeaderBadMagic() {
        #expect(throws: SecantMachineError.failed(
            "bad arm64 Image magic 0x00000000 at offset 56 (expected 0x644d5241 \"ARMd\")")
        ) {
            _ = try inspectImageHeader(Data(repeating: 0, count: 64))
        }
    }
}
