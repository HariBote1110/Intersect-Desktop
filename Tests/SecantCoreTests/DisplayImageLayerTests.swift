import QuartzCore
import Testing

@testable import SecantCore

/// Core Animation crossfades a layer's `contents` over 0.25 s unless the layer's
/// actions say otherwise, so every new guest frame ghosted into the previous one.
@Suite("The display image layer does not animate its contents")
struct DisplayImageLayerTests {
    @Test("The image layer has no implicit action for contents")
    func contentsHasNoAction() {
        #expect(DisplayImageLayer.make().action(forKey: "contents") == nil)
    }

    @Test("The image layer has no implicit action for bounds and position")
    func geometryHasNoAction() {
        let layer = DisplayImageLayer.make()
        #expect(layer.action(forKey: "bounds") == nil)
        #expect(layer.action(forKey: "position") == nil)
    }

    @Test("The image layer maps contents to NSNull in its actions")
    func contentsActionIsNull() {
        // A plain CALayer returns nil from action(forKey:) on this macOS, so the
        // dictionary itself is checked: it is what disables the crossfade.
        #expect(DisplayImageLayer.make().actions?["contents"] is NSNull)
    }
}
