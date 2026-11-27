import Testing

@testable import SecantCore

/// Tests for `ViewportMapping`, which maps a point in the display window to a
/// pixel of the guest frame, with the frame scaled to fit and letterboxed.
@Suite("ViewportMapping")
struct ViewportMappingTests {
    @Test func sameAspectGivesExactMapping() {
        let mapping = ViewportMapping(viewWidth: 1024, viewHeight: 768,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.imageRect == ViewportMapping.ImageRect(x: 0, y: 0, width: 1024, height: 768))
        #expect(mapping.framePixel(x: 0, y: 0) == PointerPosition(x: 0, y: 0))
        #expect(mapping.framePixel(x: 512, y: 384) == PointerPosition(x: 512, y: 384))
    }

    @Test func cornersMapToFirstAndLastPixel() {
        let mapping = ViewportMapping(viewWidth: 1024, viewHeight: 768,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.framePixel(x: 0, y: 0) == PointerPosition(x: 0, y: 0))
        #expect(mapping.framePixel(x: 1023.5, y: 767.5) == PointerPosition(x: 1023, y: 767))
    }

    @Test func pointJustOutsideTheImageIsNil() {
        let mapping = ViewportMapping(viewWidth: 1024, viewHeight: 768,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.framePixel(x: 1024, y: 0) == nil)
        #expect(mapping.framePixel(x: 0, y: 768) == nil)
        #expect(mapping.framePixel(x: -0.5, y: 0) == nil)
    }

    @Test func widerViewGivesSideBars() {
        let mapping = ViewportMapping(viewWidth: 1200, viewHeight: 768,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.imageRect == ViewportMapping.ImageRect(x: 88, y: 0, width: 1024, height: 768))
        #expect(mapping.framePixel(x: 10, y: 10) == nil)
        #expect(mapping.framePixel(x: 1190, y: 10) == nil)
        #expect(mapping.framePixel(x: 88, y: 0) == PointerPosition(x: 0, y: 0))
        #expect(mapping.framePixel(x: 1111.5, y: 767.5) == PointerPosition(x: 1023, y: 767))
    }

    @Test func tallerViewGivesTopAndBottomBars() {
        let mapping = ViewportMapping(viewWidth: 1024, viewHeight: 1000,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.imageRect == ViewportMapping.ImageRect(x: 0, y: 116, width: 1024, height: 768))
        #expect(mapping.framePixel(x: 500, y: 100) == nil)
        #expect(mapping.framePixel(x: 0, y: 116) == PointerPosition(x: 0, y: 0))
    }

    @Test func scaledViewMapsToFramePixels() {
        // A 512 by 384 view shows a 1024 by 768 frame at half size.
        let mapping = ViewportMapping(viewWidth: 512, viewHeight: 384,
                                      frameWidth: 1024, frameHeight: 768)
        #expect(mapping.framePixel(x: 256, y: 192) == PointerPosition(x: 512, y: 384))
    }

    @Test func emptyFrameOrViewGivesNil() {
        let noFrame = ViewportMapping(viewWidth: 800, viewHeight: 600,
                                      frameWidth: 0, frameHeight: 0)
        #expect(noFrame.framePixel(x: 1, y: 1) == nil)
        let noView = ViewportMapping(viewWidth: 0, viewHeight: 0,
                                     frameWidth: 1024, frameHeight: 768)
        #expect(noView.framePixel(x: 0, y: 0) == nil)
    }
}
