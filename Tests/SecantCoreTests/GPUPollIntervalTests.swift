import Foundation
import Testing
@testable import SecantCore

@Suite("GPU3DWorker poll interval and fence latency statistics")
struct GPUPollIntervalTests {

    /// A serve closure that counts its calls and always reports pending fences.
    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        func increment() {
            lock.lock()
            calls += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    /// Runs a worker whose fence stays pending for 100 ms and returns how often `serve` ran.
    private func pollsWhilePending(environment: [String: String]) -> Int {
        let counter = CallCounter()
        let worker = GPU3DWorker(environment: environment, serve: {
            counter.increment()
            return true
        })
        worker.start()
        worker.request()
        Thread.sleep(forTimeInterval: 0.1)
        worker.stop()
        return counter.value
    }

    @Test("SECANT_GPU3D_POLL_US sets the poll interval; unset, empty or not a whole number means 1000 µs")
    func pollIntervalFromEnvironment() {
        #expect(GPU3DPollPolicy(environment: [:]).intervalMicroseconds == 1000)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": ""]).intervalMicroseconds == 1000)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "abc"]).intervalMicroseconds == 1000)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "-5"]).intervalMicroseconds == 1000)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "100"]).intervalMicroseconds == 100)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": " 0 "]).intervalMicroseconds == 0)
    }

    @Test("the interval is explicit only when SECANT_GPU3D_POLL_US is set to a valid value")
    func pollIntervalExplicitness() {
        #expect(GPU3DPollPolicy(environment: [:]).isExplicit == false)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "abc"]).isExplicit == false)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "0"]).isExplicit == true)
        #expect(GPU3DPollPolicy(environment: ["SECANT_GPU3D_POLL_US": "100"]).isExplicit == true)
    }

    @Test("the worker keeps the poll policy it read from the environment it was given")
    func workerKeepsPolicy() {
        let worker = GPU3DWorker(environment: ["SECANT_GPU3D_POLL_US": "100"], serve: { false })
        #expect(worker.pollPolicy.intervalMicroseconds == 100)
    }

    @Test("with interval 0 the GPU thread polls far more often than with the default 1000 µs while a fence is pending")
    func spinPollsMoreOften() {
        let spinning = pollsWhilePending(environment: ["SECANT_GPU3D_POLL_US": "0"])
        let waiting = pollsWhilePending(environment: [:])
        #expect(waiting > 0)
        #expect(spinning > waiting * 5)
    }

    @Test("fence latency statistics are nearest-rank median, p90 and max of the create-to-retire times in µs")
    func latencyStatistics() {
        var latency = FenceLatency()
        for us in (1...10).reversed() {
            latency.record(nanoseconds: UInt64(us) * 1_000)
        }
        #expect(latency.count == 10)
        #expect(latency.medianMicroseconds == 5)
        #expect(latency.p90Microseconds == 9)
        #expect(latency.maxMicroseconds == 10)
        #expect(latency.summaryText == "fence latency n=10 median 5 us, p90 9 us, max 10 us")
    }

    @Test("a single fence is its own median, p90 and max; no fences give no statistics and no summary text")
    func latencySingleAndEmpty() {
        var latency = FenceLatency()
        #expect(latency.count == 0)
        #expect(latency.medianMicroseconds == nil)
        #expect(latency.summaryText == nil)
        latency.record(nanoseconds: 2_500)
        #expect(latency.medianMicroseconds == 2)
        #expect(latency.p90Microseconds == 2)
        #expect(latency.maxMicroseconds == 2)
    }
}
