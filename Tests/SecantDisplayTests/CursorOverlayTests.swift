import CoreGraphics
import Foundation
import Testing

@testable import SecantCore
@testable import SecantDisplay

// The overlay's pure parts: the rule that keeps one main-thread update pending at a
// time, and the conversion of a cursor snapshot into a CGImage.

@Suite("Cursor overlay")
struct CursorOverlayTests {
    @Test("The coalescer asks for one main-thread hop until the hop takes the pending change")
    func coalescesHops() {
        let coalescer = CursorChangeCoalescer()
        #expect(coalescer.request() == true)     // schedule the hop
        #expect(coalescer.request() == false)    // one is already pending
        #expect(coalescer.request() == false)
        coalescer.take()                         // the hop runs
        #expect(coalescer.request() == true)     // a later change schedules again
    }

    @Test("A snapshot becomes a CGImage of its size, with alpha")
    func imageFromSnapshot() throws {
        let snapshot = GPUCursorSnapshot(
            resourceID: 5, x: 0, y: 0, hotX: 0, hotY: 0, visible: true,
            width: 2, height: 1, generation: 1,
            pixels: [10, 20, 30, 40, 50, 60, 70, 80])
        let image = try #require(CursorOverlayImage.make(snapshot))
        #expect(image.width == 2)
        #expect(image.height == 1)
        #expect([CGImageAlphaInfo.first, .premultipliedFirst].contains(image.alphaInfo))
    }

    @Test("An empty snapshot makes no image")
    func emptySnapshot() {
        let snapshot = GPUCursorSnapshot(
            resourceID: 0, x: 0, y: 0, hotX: 0, hotY: 0, visible: false,
            width: 0, height: 0, generation: 0, pixels: [])
        #expect(CursorOverlayImage.make(snapshot) == nil)
    }
}
