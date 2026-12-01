import Foundation
import Testing

@testable import SecantCore
@testable import SecantDisplay

@Suite("Display frame gate: no frames once closed")
struct DisplayFrameGateTests {
    @Test("With no frame source, capture returns nil before and after close")
    func noSourceReturnsNil() {
        let gate = DisplayFrameGate(ramFB: nil, isPaused: { false })
        #expect(gate.capture(into: BGRXFrame()) == nil)
        gate.close()
        #expect(gate.capture(into: BGRXFrame()) == nil)
    }

    @Test("capture returns nil once the gate is closed, even when not paused")
    func captureAfterCloseIsNil() {
        let gate = DisplayFrameGate(ramFB: nil, isPaused: { false })
        gate.close()
        let frame = BGRXFrame()
        #expect(gate.capture(into: frame) == nil)
        #expect(gate.capture(into: frame) == nil)
    }

    @Test("The scanout texture is nil once the gate is closed")
    func scanoutTextureAfterCloseIsNil() {
        let gate = DisplayFrameGate(ramFB: nil, isPaused: { false })
        gate.close()
        #expect(gate.scanoutTexture() == nil)
    }

    @Test("The scanout texture is nil while the machine is paused")
    func scanoutTextureWhilePausedIsNil() {
        let gate = DisplayFrameGate(ramFB: nil, isPaused: { true })
        #expect(gate.scanoutTexture() == nil)
    }

    @Test("The scanout texture is nil when the frame comes from somewhere else")
    func scanoutTextureWithoutScanoutIsNil() {
        let gate = DisplayFrameGate(ramFB: nil, isPaused: { false })
        #expect(gate.scanoutTexture() == nil)
    }
}
