import Testing

@testable import SecantCore

/// Pins the pointer path for a 1920x1080 guest frame shown in a 1024x800 pt view
/// (the user's Retina setup): the image rectangle, the frame pixel and the
/// absolute 0...32767 value sent to the tablet for the left, centre and right edges.
@Suite("Pointer mapping numbers for a 1920x1080 frame in a 1024x800 pt view")
struct ViewportMappingNumbersTests {
    private let mapping = ViewportMapping(viewWidth: 1024, viewHeight: 800,
                                          frameWidth: 1920, frameHeight: 1080)

    @Test("The aspect-fit image is 1024x576 pt, centred vertically at y = 112")
    func imageRect() {
        #expect(mapping.imageRect == ViewportMapping.ImageRect(x: 0, y: 112, width: 1024, height: 576))
    }

    @Test("Left edge: view x 0 is frame pixel 0 and absolute x 0")
    func leftEdge() {
        let pixel = mapping.framePixel(x: 0, y: 400)
        #expect(pixel == PointerPosition(x: 0, y: 540))
        #expect(ControlCommand.scaled(x: pixel!.x, y: pixel!.y, width: 1920, height: 1080) == (0, 16398))
    }

    @Test("Centre: view (512, 400) is frame pixel (960, 540) and absolute (16392, 16398)")
    func centre() {
        let pixel = mapping.framePixel(x: 512, y: 400)
        #expect(pixel == PointerPosition(x: 960, y: 540))
        #expect(ControlCommand.scaled(x: pixel!.x, y: pixel!.y, width: 1920, height: 1080) == (16392, 16398))
    }

    @Test("Right edge: the last view point inside the image is frame pixel 1919 and absolute x 32767")
    func rightEdge() {
        let pixel = mapping.framePixel(x: 1023.99, y: 400)
        #expect(pixel == PointerPosition(x: 1919, y: 540))
        #expect(ControlCommand.scaled(x: pixel!.x, y: pixel!.y, width: 1920, height: 1080).0 == 32767)
    }

    @Test("Top and bottom of the image map to rows 0 and 1079")
    func verticalEdges() {
        #expect(mapping.framePixel(x: 512, y: 112) == PointerPosition(x: 960, y: 0))
        #expect(mapping.framePixel(x: 512, y: 687.99) == PointerPosition(x: 960, y: 1079))
        #expect(mapping.framePixel(x: 512, y: 111.9) == nil)
    }
}
