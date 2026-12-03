import Foundation
import Testing

@testable import SecantCore
@testable import SecantDisplay

/// Counts the captures a pump makes and holds the clock the pump reads.
private final class PumpProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var captures = 0
    private var clock: UInt64 = 0
    private var lastCaptureAt: UInt64 = 0

    func captured() {
        lock.lock()
        captures += 1
        lastCaptureAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        lock.unlock()
    }

    var captureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return captures
    }

    var capturedAt: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return lastCaptureAt
    }

    var now: UInt64 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return clock
        }
        set {
            lock.lock()
            clock = newValue
            lock.unlock()
        }
    }
}

private func makePump(_ probe: PumpProbe, skipsTimerTick: Bool = false) -> FramePump {
    FramePump(
        captureSource: { _ in
            probe.captured()
            return nil
        },
        deliver: { _ in },
        skipsTimerTick: { skipsTimerTick },
        clock: { probe.now })
}

private let millisecond: UInt64 = 1_000_000

/// Gives the frame a surface of the given size. The pixels are the same every call,
/// so the frame reports no changed row after the first call.
private func fillFrame(_ frame: BGRXFrame, width: Int = 4, height: Int = 2) {
    let bytes = [UInt8](repeating: 0x40, count: width * height * 4)
    bytes.withUnsafeBytes { buffer in
        _ = frame.update(from: buffer.baseAddress!, width: width, height: height, stride: width * 4)
    }
}

/// The texture a pump asks for, and the calls the presenter records.
private final class TextureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshotValue: GPUScanoutTextureSlot.Snapshot?
    private var presentCount = 0
    private var presentResult: MetalScanoutPresentOutcome = .presented
    private var delivered: FrameImage?
    private var deliveredFrames: [FrameImage] = []

    /// The snapshot the pump's texture source hands out.
    func set(_ snapshot: GPUScanoutTextureSlot.Snapshot?) {
        lock.lock()
        snapshotValue = snapshot
        lock.unlock()
    }

    /// What the presenter answers.
    var result: MetalScanoutPresentOutcome {
        get {
            lock.lock()
            defer { lock.unlock() }
            return presentResult
        }
        set {
            lock.lock()
            presentResult = newValue
            lock.unlock()
        }
    }

    /// The source the pump asks.
    func snapshot() -> GPUScanoutTextureSlot.Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshotValue
    }

    /// The presenter's answer, recorded.
    func present(_ texture: AnyObject, _ width: Int, _ height: Int) -> MetalScanoutPresentOutcome {
        lock.lock()
        presentCount += 1
        let answer = presentResult
        lock.unlock()
        return answer
    }

    /// The frame the pump delivered, if any.
    var deliveredFrame: FrameImage? {
        lock.lock()
        defer { lock.unlock() }
        return delivered
    }

    func deliver(_ frame: FrameImage) {
        lock.lock()
        delivered = frame
        deliveredFrames.append(frame)
        lock.unlock()
    }

    /// How many surface packets were delivered.
    var surfaceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveredFrames.filter { if case .surface = $0 { return true } else { return false } }.count
    }

    /// How many texture packets were delivered.
    var textureDeliverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveredFrames.filter { if case .texture = $0 { return true } else { return false } }.count
    }

    var presents: Int {
        lock.lock()
        defer { lock.unlock() }
        return presentCount
    }
}

/// A pump that shows a Metal texture instead of copying the frame.
private func makeTexturePump(_ probe: PumpProbe, _ textures: TextureProbe) -> FramePump {
    FramePump(
        captureSource: { _ in
            probe.captured()
            return nil
        },
        deliver: { textures.deliver($0) },
        textureSource: { textures.snapshot() },
        presentTexture: { texture, width, height in textures.present(texture, width, height) })
}

@Suite("Frame pump: flush-driven capture")
struct FramePumpTests {
    @Test("Several requestCapture calls before the queue runs coalesce into at most two ticks")
    func requestsCoalesce() {
        let probe = PumpProbe()
        let pump = makePump(probe)
        for _ in 0..<5 {
            pump.requestCapture()
        }
        pump.drainForTesting()
        #expect(probe.captureCount >= 1)
        #expect(probe.captureCount <= 2)
    }

    @Test("Timer ticks capture every time when the source is not the scanout")
    func timerTicksCaptureByDefault() {
        let probe = PumpProbe()
        let pump = makePump(probe)
        for _ in 0..<3 {
            pump.simulateTimerTick()
        }
        #expect(probe.captureCount == 3)
    }

    @Test("Timer ticks skip the scanout except the 250 ms safety tick; requests still capture")
    func timerTicksSkipScanout() {
        let probe = PumpProbe()
        let pump = makePump(probe, skipsTimerTick: true)

        probe.now = 0
        for _ in 0..<10 {
            pump.simulateTimerTick()
        }
        #expect(probe.captureCount == 0)

        probe.now = 249 * millisecond
        pump.simulateTimerTick()
        #expect(probe.captureCount == 0)

        probe.now = 250 * millisecond
        pump.simulateTimerTick()
        #expect(probe.captureCount == 1)

        probe.now = 300 * millisecond
        pump.simulateTimerTick()
        #expect(probe.captureCount == 1)

        probe.now = 500 * millisecond
        pump.simulateTimerTick()
        #expect(probe.captureCount == 2)

        pump.requestCapture()
        pump.drainForTesting()
        #expect(probe.captureCount == 3)
    }

    @Test("From a scanout flush to the capture running: median of 50 trials under 2 ms")
    func flushToCaptureLatency() {
        let probe = PumpProbe()
        let pump = makePump(probe, skipsTimerTick: true)
        let relay = CaptureRequestRelay()
        relay.bind { pump.requestCapture() }

        var samples: [UInt64] = []
        for _ in 0..<50 {
            let fired = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            relay.fire()
            pump.drainForTesting()
            samples.append(probe.capturedAt &- fired)
        }
        samples.sort()
        let median = (samples[24] + samples[25]) / 2
        print("flush-to-capture median: \(median) ns")
        #expect(median < 2 * millisecond)
    }

    @Test("A new texture is presented once and the frame is not copied")
    func presentsNewTexture() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))

        pump.simulateTimerTick()

        #expect(textures.presents == 1)
        #expect(probe.captureCount == 0, "the texture is shown: the frame is not copied")
        #expect(textures.deliveredFrame != nil)
    }

    @Test("The same texture and serial are presented once and nothing else")
    func presentsSameTextureOnlyOnce() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))

        pump.simulateTimerTick()
        pump.simulateTimerTick()
        pump.simulateTimerTick()

        #expect(textures.presents == 1)
        #expect(probe.captureCount == 0, "an unchanged texture needs no copy")
    }

    @Test("Another texture with the same serial is presented again")
    func presentsAnotherTexture() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: NSObject(), width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: NSObject(), width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()

        #expect(textures.presents == 2, "a new texture is presented even with the same serial")
        #expect(probe.captureCount == 0)
    }

    @Test("The same texture with a new serial is presented again")
    func presentsSameTextureWithNewSerial() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 2))
        pump.simulateTimerTick()

        #expect(textures.presents == 2, "a new frame of the same texture is presented again")
        #expect(probe.captureCount == 0)
    }

    @Test("A texture the presenter refuses falls back to the copy")
    func fallsBackWhenPresentFails() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        textures.result = .unsupported
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: NSObject(), width: 64, height: 32, serial: 1))

        pump.simulateTimerTick()

        #expect(textures.presents == 1)
        #expect(probe.captureCount == 1, "the refused texture falls back to the copy")
    }

    @Test("A temporarily skipped texture skips CPU fallback and retries on the next tick")
    func skipsCPUFallbackWhenPresenterSkips() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.result = .skipped
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))

        pump.simulateTimerTick()
        #expect(textures.presents == 1)
        #expect(probe.captureCount == 0, "transient skip must not fall back to CPU copy")

        // Next tick retries the same snapshot because it was not yet presented.
        pump.simulateTimerTick()
        #expect(textures.presents == 2)
        #expect(probe.captureCount == 0)

        // Once the drawable becomes available, presentation succeeds and settles.
        textures.result = .presented
        pump.simulateTimerTick()
        #expect(textures.presents == 3)
        #expect(probe.captureCount == 0)
        #expect(textures.textureDeliverCount == 1)

        // Same snapshot on a subsequent tick is now unchanged.
        pump.simulateTimerTick()
        #expect(textures.presents == 3)
    }

    @Test("No texture at all falls back to the copy")
    func fallsBackWithoutTexture() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        textures.set(nil)

        pump.simulateTimerTick()

        #expect(textures.presents == 0)
        #expect(probe.captureCount == 1)
    }

    @Test("A texture falling back with no changed rows still shows the surface once")
    func fallbackAfterTextureShowsTheSurfaceOnce() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = FramePump(
            captureSource: { frame in
                probe.captured()
                fillFrame(frame)
                return nil
            },
            deliver: { textures.deliver($0) },
            textureSource: { textures.snapshot() },
            presentTexture: { texture, width, height in textures.present(texture, width, height) })
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))

        pump.simulateTimerTick()
        #expect(textures.surfaceCount == 0, "the texture is shown: no surface yet")

        // The texture is gone and the capture reports no changed row: the surface
        // must still be shown once, or the Metal layer keeps the stale texture.
        textures.set(nil)
        pump.simulateTimerTick()
        #expect(textures.surfaceCount == 1, "the stale texture is replaced by the surface")

        pump.simulateTimerTick()
        #expect(textures.surfaceCount == 1, "the surface is not shown again")
    }

    @Test("The same texture and serial with another width is presented again")
    func presentsSameTextureWithAnotherWidth() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 48, height: 32, serial: 1))
        pump.simulateTimerTick()

        #expect(textures.presents == 2, "a new size is presented again")
        #expect(probe.captureCount == 0)
    }

    @Test("The same texture and serial with another height is presented again")
    func presentsSameTextureWithAnotherHeight() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 16, serial: 1))
        pump.simulateTimerTick()

        #expect(textures.presents == 2, "a new size is presented again")
        #expect(probe.captureCount == 0)
    }

    @Test("Repeated texture frames of the same size deliver to the main thread only once")
    func omitsRedundantTextureDeliverWhenSizeUnchanged() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = makeTexturePump(probe, textures)
        let texture = NSObject()

        for serial: UInt64 in 1...5 {
            textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: serial))
            pump.simulateTimerTick()
        }

        #expect(textures.presents == 5, "every new serial is still blitted to the Metal layer")
        #expect(probe.captureCount == 0)
        #expect(textures.textureDeliverCount == 1, "unchanged size must not schedule redundant main-thread updates")
    }

    @Test("Texture delivery resumes after a size change or after a surface fallback")
    func deliversTextureAgainWhenSizeChangesOrAfterSurfaceFallback() {
        let probe = PumpProbe()
        let textures = TextureProbe()
        let pump = FramePump(
            captureSource: { frame in
                probe.captured()
                fillFrame(frame)
                return 0...1
            },
            deliver: { textures.deliver($0) },
            textureSource: { textures.snapshot() },
            presentTexture: { texture, width, height in textures.present(texture, width, height) })
        let texture = NSObject()

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 64, height: 32, serial: 1))
        pump.simulateTimerTick()
        #expect(textures.textureDeliverCount == 1)

        // Size change must deliver so the window updates layout and title.
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 128, height: 72, serial: 2))
        pump.simulateTimerTick()
        #expect(textures.textureDeliverCount == 2)

        // Same new size again: no redundant deliver.
        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 128, height: 72, serial: 3))
        pump.simulateTimerTick()
        #expect(textures.textureDeliverCount == 2)

        // Fallback to surface hides the Metal layer; returning to texture must deliver again to unhide it.
        textures.set(nil)
        pump.simulateTimerTick()
        #expect(textures.surfaceCount == 1)

        textures.set(GPUScanoutTextureSlot.Snapshot(texture: texture, width: 128, height: 72, serial: 4))
        pump.simulateTimerTick()
        #expect(textures.textureDeliverCount == 3)
    }
}
