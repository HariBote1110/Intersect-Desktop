import Testing

@testable import SecantCore

@Suite("Frame source log")
struct FrameSourceLogTests {
    @Test("The first source is reported, a repeat is not, and each change is reported once")
    func reportsChanges() {
        let log = FrameSourceLog()

        #expect(log.record(.none) == "[v2] frame source: none")
        #expect(log.record(.none) == nil)
        #expect(log.record(.bootFramebuffer) == "[v2] frame source: boot framebuffer")
        #expect(log.record(.bootFramebuffer) == nil)
        #expect(log.record(.virtioScanout) == "[v2] frame source: virtio-gpu scanout")
        #expect(log.record(.ramFB) == "[v2] frame source: ramfb")
        #expect(log.record(.bootFramebuffer) == "[v2] frame source: boot framebuffer")
    }
}
