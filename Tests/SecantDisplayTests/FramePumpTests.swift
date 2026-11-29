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
}
