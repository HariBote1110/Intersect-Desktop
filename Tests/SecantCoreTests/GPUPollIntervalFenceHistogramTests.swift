import Foundation
import Testing

@testable import SecantCore

/// The fixed-size histogram behind `FenceLatency`: its percentiles against the exact
/// nearest-rank percentiles of the same samples, and its memory against the sample count.
@Suite("GPUPollInterval fence latency histogram")
struct GPUPollIntervalFenceHistogramTests {
    /// A deterministic generator, so the samples are the same on every run.
    private struct Generator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 11
        }

        /// A sample spread log-uniformly over 1 µs ... 2^20.9 µs, in nanoseconds.
        mutating func latencyNanoseconds() -> UInt64 {
            let exponent = Double(next() % 1_000_000) / 1_000_000 * 20.9
            let microseconds = pow(2.0, exponent)
            return UInt64(microseconds * 1_000) + next() % 1_000
        }
    }

    /// The width, in µs, of the histogram bin that holds `microseconds`: 1 µs below 128 µs,
    /// then one eighth of its power-of-two octave.
    private static func binWidth(of microseconds: UInt64) -> UInt64 {
        guard microseconds >= 128 else { return 1 }
        let octave = 63 - UInt64(microseconds.leadingZeroBitCount)
        return 1 << (octave - 3)
    }

    /// Nearest-rank percentile of `samples`, in whole µs, computed exactly.
    private static func exactPercentile(_ samples: [UInt64], _ percent: Int) -> UInt64 {
        let sorted = samples.sorted()
        let rank = max(1, (percent * sorted.count + 99) / 100)
        return sorted[rank - 1] / 1_000
    }

    @Test("histogram percentiles lie in the same bin as the exact nearest-rank percentile")
    func percentilesWithinOneBin() {
        var generator = Generator(state: 0x5EC4_47)
        var samples: [UInt64] = []
        var latency = FenceLatency()
        for _ in 0..<20_000 {
            let value = generator.latencyNanoseconds()
            samples.append(value)
            latency.record(nanoseconds: value)
        }
        for percent in [10, 50, 90, 99] {
            let exact = Self.exactPercentile(samples, percent)
            let estimate = latency.percentileMicroseconds(percent) ?? .max
            #expect(estimate <= exact, "p\(percent): estimate \(estimate) above exact \(exact)")
            #expect(exact - estimate < Self.binWidth(of: exact),
                    "p\(percent): estimate \(estimate) more than one bin below exact \(exact)")
        }
        #expect(latency.maxMicroseconds == samples.max()! / 1_000)
        #expect(latency.count == 20_000)
    }

    @Test("below 128 µs every whole microsecond is its own bin, so the percentiles are exact")
    func exactBelowLinearLimit() {
        var latency = FenceLatency()
        for us in (1...100).reversed() {
            latency.record(nanoseconds: UInt64(us) * 1_000)
        }
        #expect(latency.medianMicroseconds == 50)
        #expect(latency.p90Microseconds == 90)
        #expect(latency.maxMicroseconds == 100)
    }

    @Test("the statistics keep their memory: the bin count and the storage do not grow with the sample count")
    func memoryDoesNotGrowWithCount() {
        var latency = FenceLatency()
        let binsAtStart = latency.binCount
        var generator = Generator(state: 7)
        for _ in 0..<1_000 {
            latency.record(nanoseconds: generator.latencyNanoseconds())
        }
        let binsAfterThousand = latency.binCount
        for _ in 0..<1_000_000 {
            latency.record(nanoseconds: generator.latencyNanoseconds())
        }
        #expect(latency.count == 1_001_000)
        #expect(latency.binCount == binsAtStart)
        #expect(binsAfterThousand == binsAtStart)
        #expect(latency.binCount == 240)
    }

    @Test("the sum and the maximum are kept exactly in nanoseconds")
    func sumAndMaximumExact() {
        var latency = FenceLatency()
        latency.record(nanoseconds: 2_500)
        latency.record(nanoseconds: 7_000_123)
        latency.record(nanoseconds: 900)
        #expect(latency.sumNanoseconds == 7_003_523)
        #expect(latency.maxNanoseconds == 7_000_123)
    }

    @Test("the histogram reaches at least one second without clamping the percentile below the bin")
    func coversOneSecond() {
        var latency = FenceLatency()
        latency.record(nanoseconds: 1_000_000_000)
        latency.record(nanoseconds: 1_100_000_000)
        let median = latency.medianMicroseconds ?? 0
        #expect(median <= 1_000_000)
        #expect(1_000_000 - median < Self.binWidth(of: 1_000_000))
    }
}
