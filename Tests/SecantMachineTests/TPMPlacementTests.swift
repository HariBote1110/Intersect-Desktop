import Testing

@testable import SecantMachine

@Suite("TPM placement")
struct TPMPlacementTests {
    @Test("The TPM window at 0x0C00_0000 is clear of a redistributor region that ends at or below it")
    func redistributorEndingAtTPMIsAccepted() {
        #expect(tpmPlacementProblem(redistributorEnd: 0x0C00_0000) == nil)
        #expect(tpmPlacementProblem(redistributorEnd: 0x0A00_0000) == nil)
    }

    @Test("A redistributor region that reaches into the TPM window is refused with a message")
    func overlapRejected() throws {
        let problem = try #require(tpmPlacementProblem(redistributorEnd: 0x0C00_0001))
        #expect(problem.contains("0xc000000"))
    }
}
