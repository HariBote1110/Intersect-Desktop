import Foundation
import Testing

@testable import SecantCore

// The hardware cursor is drawn at its guest position, through the same aspect-fit
// mapping as the guest image, so the overlay lands on the pixel the guest drew.

private func near(_ lhs: Double, _ rhs: Double) -> Bool {
    abs(lhs - rhs) < 1e-9
}

@Suite("Cursor overlay geometry")
struct CursorOverlayGeometryTests {
    @Test("A cursor maps through the image rectangle at half scale and is offset by its hot spot")
    func halfScaleMapping() throws {
        // A 1920 by 1080 frame in a 960 by 540 view fills it at half scale.
        let mapping = ViewportMapping(viewWidth: 960, viewHeight: 540, frameWidth: 1920, frameHeight: 1080)
        let rect = try #require(mapping.cursorRect(x: 100, y: 200, hotX: 3, hotY: 5, width: 32, height: 32))
        #expect(near(rect.x, 48.5))
        #expect(near(rect.y, 97.5))
        #expect(near(rect.width, 16))
        #expect(near(rect.height, 16))
    }

    @Test("A letterboxed frame offsets the cursor by the image origin")
    func letterboxedMapping() throws {
        // The scale is set by the width (1000 / 1920); the image is centred vertically.
        let mapping = ViewportMapping(viewWidth: 1000, viewHeight: 1000, frameWidth: 1920, frameHeight: 1080)
        let scale = 1000.0 / 1920.0
        let rect = try #require(mapping.cursorRect(x: 0, y: 0, hotX: 0, hotY: 0, width: 64, height: 64))
        #expect(near(rect.x, 0))
        #expect(near(rect.y, (1000 - 1080 * scale) / 2))
        #expect(near(rect.width, 64 * scale))
        #expect(near(rect.height, 64 * scale))
    }

    @Test("The hot spot moves the rectangle up and left of the pointer position")
    func hotSpotOffset() throws {
        let mapping = ViewportMapping(viewWidth: 640, viewHeight: 480, frameWidth: 640, frameHeight: 480)
        let rect = try #require(mapping.cursorRect(x: 50, y: 60, hotX: 10, hotY: 12, width: 16, height: 16))
        #expect(near(rect.x, 40))
        #expect(near(rect.y, 48))
    }

    @Test("No rectangle is made while either size is empty")
    func emptySizes() {
        let empty = ViewportMapping(viewWidth: 0, viewHeight: 480, frameWidth: 640, frameHeight: 480)
        #expect(empty.cursorRect(x: 1, y: 1, hotX: 0, hotY: 0, width: 16, height: 16) == nil)
        let mapping = ViewportMapping(viewWidth: 640, viewHeight: 480, frameWidth: 640, frameHeight: 480)
        #expect(mapping.cursorRect(x: 1, y: 1, hotX: 0, hotY: 0, width: 0, height: 16) == nil)
    }
}
