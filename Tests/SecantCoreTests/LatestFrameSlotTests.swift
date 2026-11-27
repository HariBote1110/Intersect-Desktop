import Testing

@testable import SecantCore

@Suite("A latest-frame slot keeps one pending frame and drops stale ones")
struct LatestFrameSlotTests {
    @Test("The first post asks for a delivery, a second post while pending does not")
    func onlyFirstPostSchedules() {
        let slot = LatestFrameSlot<Int>()
        #expect(slot.post(1) == true)
        #expect(slot.post(2) == false)
    }

    @Test("Taking returns the newest value and clears the slot")
    func takeReturnsNewestAndClears() {
        let slot = LatestFrameSlot<Int>()
        _ = slot.post(1)
        _ = slot.post(2)
        _ = slot.post(3)
        #expect(slot.take() == 3)
        #expect(slot.take() == nil)
    }

    @Test("After a take, the next post asks for a delivery again")
    func postAfterTakeSchedules() {
        let slot = LatestFrameSlot<Int>()
        _ = slot.post(1)
        _ = slot.take()
        #expect(slot.post(4) == true)
        #expect(slot.take() == 4)
    }
}
