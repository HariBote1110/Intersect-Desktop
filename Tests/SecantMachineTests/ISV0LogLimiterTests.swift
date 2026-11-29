import Testing

@testable import SecantMachine

@Suite("ISV=0 log limiter")
struct ISV0LogLimiterTests {
    @Test("Twenty aborts at one PC log eight lines, one suppression notice, and count the rest silently")
    func limitsOnePC() {
        var limiter = ISV0LogLimiter(limit: 8)
        let decisions = (0..<20).map { _ in limiter.note(pc: 0xFFFF_F800_4733_3694) }

        #expect(decisions.filter { $0 == .log }.count == 8)
        #expect(decisions.filter { $0 == .suppressionNotice }.count == 1)
        #expect(decisions.filter { $0 == .silent }.count == 11)
        #expect(limiter.suppressedByPC[0xFFFF_F800_4733_3694] == 12)
    }

    @Test("A different PC logs its own first lines regardless of another PC's suppression")
    func separatePCs() {
        var limiter = ISV0LogLimiter(limit: 8)
        for _ in 0..<20 { _ = limiter.note(pc: 0x1000) }

        #expect(limiter.note(pc: 0x2000) == .log)
        #expect(limiter.suppressedByPC[0x2000] == nil)
    }
}
