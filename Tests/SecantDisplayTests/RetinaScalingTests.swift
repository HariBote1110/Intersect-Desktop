import AppKit
import Foundation
import Testing

@testable import SecantDisplay

@Suite("DisplayView Retina (HiDPI) scaling")
struct RetinaScalingTests {
    @Test("Retina enabled multiplies view bounds by backingScaleFactor")
    @MainActor
    func retinaMultipliesByScaleFactor() {
        let size = DisplayView.requestedPixelSize(
            boundsSize: NSSize(width: 1280, height: 800),
            backingScaleFactor: 2.0,
            retinaEnabled: true
        )
        #expect(size.width == 2560)
        #expect(size.height == 1600)
    }

    @Test("Retina disabled keeps 1x point dimensions")
    @MainActor
    func retinaDisabledUsesPoints() {
        let size = DisplayView.requestedPixelSize(
            boundsSize: NSSize(width: 1280, height: 800),
            backingScaleFactor: 2.0,
            retinaEnabled: false
        )
        #expect(size.width == 1280)
        #expect(size.height == 800)
    }

    @Test("Sub-1x backing scale factor is clamped to 1.0")
    @MainActor
    func scaleFactorClampedToAtLeastOne() {
        let size = DisplayView.requestedPixelSize(
            boundsSize: NSSize(width: 1024, height: 768),
            backingScaleFactor: 0.0,
            retinaEnabled: true
        )
        #expect(size.width == 1024)
        #expect(size.height == 768)
    }
}
