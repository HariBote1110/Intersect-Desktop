#if !DEBUG
import Foundation
import Metal
import Testing

@testable import SecantCore
@testable import SecantDisplay

/// Release-mode benchmarks for Display pipeline (Phase 0 baseline).
/// Run with: `swift test -c release --filter GamePerfDisplayBenchmark`
@Suite("GamePerfDisplayBenchmark", .serialized)
struct GamePerfDisplayBenchmark {

    private static func report(_ label: String, nanos: [UInt64], extra: String = "") {
        guard !nanos.isEmpty else { return }
        let sorted = nanos.sorted()
        let p50 = Double(sorted[sorted.count / 2]) / 1_000.0
        let p95 = Double(sorted[(sorted.count * 95) / 100]) / 1_000.0
        let p99 = Double(sorted[(sorted.count * 99) / 100]) / 1_000.0
        let maxUs = Double(sorted.last ?? 0) / 1_000.0
        let sumMs = Double(sorted.reduce(0, +)) / 1_000_000.0
        let suffix = extra.isEmpty ? "" : " (\(extra))"
        print(String(format: "[perf] %-42@ p50=%7.2f us  p95=%7.2f us  p99=%7.2f us  max=%8.2f us  total=%7.2f ms%@",
                     label as NSString, p50, p95, p99, maxUs, sumMs, suffix as NSString))
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var snapshot: GPUScanoutTextureSlot.Snapshot?
        var deliverCount = 0
        var fallbackCaptureCount = 0
        var lastPresentStart: UInt64 = 0
    }

    @Test("FramePump texture present: main-thread deliver count and flush-to-present latency")
    func framePumpTextureDeliverAndLatency() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1920, height: 1080, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        let texture = try #require(device.makeTexture(descriptor: desc))

        let state = State()
        let relay = CaptureRequestRelay()

        // Measure flush -> presentTexture latency and deliver count across 500 frames (same 1920x1080).
        let pump = FramePump(
            captureSource: { _ in
                state.lock.lock()
                state.fallbackCaptureCount += 1
                state.lock.unlock()
                return nil
            },
            deliver: { _ in
                state.lock.lock()
                state.deliverCount += 1
                state.lock.unlock()
            },
            skipsTimerTick: { true },
            flushRelay: relay,
            textureSource: {
                state.lock.lock()
                defer { state.lock.unlock() }
                return state.snapshot
            },
            presentTexture: { _, _, _ in
                state.lock.lock()
                state.lastPresentStart = DispatchTime.now().uptimeNanoseconds
                state.lock.unlock()
                return .presented
            }
        )
        relay.bind { pump.requestCapture() }

        var flushLatencies: [UInt64] = []
        flushLatencies.reserveCapacity(500)
        for serial: UInt64 in 1...500 {
            state.lock.lock()
            state.snapshot = GPUScanoutTextureSlot.Snapshot(texture: texture, width: 1920, height: 1080, serial: serial)
            state.lock.unlock()

            let t0 = DispatchTime.now().uptimeNanoseconds
            relay.fire()
            pump.drainForTesting()
            state.lock.lock()
            let t1 = state.lastPresentStart
            state.lock.unlock()
            flushLatencies.append(t1 &- t0)
        }
        Self.report("FramePump FLUSH->present (500 frames)", nanos: flushLatencies,
                    extra: "deliverCalls=\(state.deliverCount) fallbacks=\(state.fallbackCaptureCount)")
        #expect(flushLatencies.count == 500)
    }

    @Test("FramePump when presenter has no drawable: fallback CPU copy cost vs skip")
    func framePumpNoDrawableFallbackCost() {
        final class PixelBuffer: @unchecked Sendable {
            let pointer: UnsafeMutableRawPointer
            init(byteCount: Int) {
                pointer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 4096)
                memset(pointer, 0x33, byteCount)
            }
            deinit { pointer.deallocate() }
        }

        let width = 1920
        let height = 1080
        let byteCount = width * height * 4
        let rawPixels = PixelBuffer(byteCount: byteCount)

        let state = State()
        let texture = NSObject()
        let pump = FramePump(
            captureSource: { frame in
                state.lock.lock()
                state.fallbackCaptureCount += 1
                let n = state.fallbackCaptureCount
                state.lock.unlock()
                // Toggle one byte per row so BGRXFrame sees a changed full frame (like a real game).
                rawPixels.pointer.storeBytes(of: UInt8(n & 0xFF), as: UInt8.self)
                return frame.update(from: rawPixels.pointer, width: width, height: height, stride: width * 4)
            },
            deliver: { _ in
                state.lock.lock()
                state.deliverCount += 1
                state.lock.unlock()
            },
            textureSource: {
                state.lock.lock()
                defer { state.lock.unlock() }
                return state.snapshot
            },
            presentTexture: { _, _, _ in
                // Simulates transient `layer.nextDrawable() == nil`.
                return .skipped
            }
        )

        var samples: [UInt64] = []
        samples.reserveCapacity(30)
        for serial: UInt64 in 1...30 {
            state.lock.lock()
            state.snapshot = GPUScanoutTextureSlot.Snapshot(texture: texture, width: width, height: height, serial: serial)
            state.lock.unlock()
            let t0 = DispatchTime.now().uptimeNanoseconds
            pump.simulateTimerTick()
            samples.append(DispatchTime.now().uptimeNanoseconds &- t0)
        }
        Self.report("FramePump no-drawable tick 1080p x30", nanos: samples,
                    extra: "fallbackCaptures=\(state.fallbackCaptureCount) deliverCalls=\(state.deliverCount)")
        #expect(samples.count == 30)
    }
}
#endif
