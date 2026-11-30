import Foundation
import Testing
@testable import SecantCore

/// The GPU thread waits on the renderer's fence descriptors while fences are pending, so a
/// retirement wakes it at once instead of after a poll interval (see VirtioGPU3D.swift).
@Suite("GPU3DWorker wakes on fence descriptors")
struct GPUFenceWakeTests {

    /// A pipe standing in for a renderer's fence channel: a byte on the write end makes the read end readable.
    private final class Channel: @unchecked Sendable {
        let readEnd: Int32
        let writeEnd: Int32

        init() {
            var fds: [Int32] = [0, 0]
            precondition(pipe(&fds) == 0, "pipe failed")
            readEnd = fds[0]
            writeEnd = fds[1]
        }

        deinit {
            close(readEnd)
            close(writeEnd)
        }

        func signal() {
            var byte: UInt8 = 1
            _ = write(writeEnd, &byte, 1)
        }
    }

    /// What the test's `serve` saw and did, read from the test thread.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var retired = false
        private var completed = false
        private var timeoutsSeen: [Bool] = []

        /// Counts a call and returns whether fences are still pending, as `serve` does.
        func serve(sawTimeout: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            calls += 1
            timeoutsSeen.append(sawTimeout)
            if retired {
                completed = true
                return false
            }
            return true
        }

        func retire() {
            lock.lock()
            retired = true
            lock.unlock()
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }

        var isCompleted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return completed
        }

        var timeouts: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return timeoutsSeen
        }
    }

    /// Lets a serve closure reach the worker that runs it.
    private final class WorkerBox: @unchecked Sendable {
        var worker: GPU3DWorker?
    }

    /// Waits up to `seconds` for `condition`, checking every 5 ms; returns whether it held.
    private func waitUntil(seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return condition()
    }

    @Test("a descriptor that becomes readable completes the pending fence long before the 10 s safety poll")
    func descriptorWakesWorker() {
        let channel = Channel()
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 10_000,
                                 descriptors: { [channel.readEnd] },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.callCount >= 1 })

        // The renderer retires the fence on its own thread and writes its channel.
        probe.retire()
        let started = Date()
        channel.signal()
        #expect(waitUntil(seconds: 1) { probe.isCompleted })
        #expect(Date().timeIntervalSince(started) < 1)
        worker.stop()
    }

    @Test("an idle worker runs serve once per request and does not poll while no fence is pending")
    func idleWorkerDoesNotPoll() {
        let probe = Probe()
        // Nothing is pending: serve reports no fences from the first call on.
        probe.retire()
        let worker = GPU3DWorker(environment: [:], serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        Thread.sleep(forTimeInterval: 0.3)
        #expect(probe.callCount == 1)
        worker.stop()
    }

    @Test("stop returns promptly while the thread is blocked on a descriptor that never becomes readable")
    func stopWhileBlocked() {
        let channel = Channel()
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 10_000,
                                 descriptors: { [channel.readEnd] },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.callCount >= 1 })
        let started = Date()
        worker.stop()
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test("a wait that ends at the safety timeout tells the next serve that it was a timeout, not a wake")
    func safetyTimeoutIsReported() {
        let channel = Channel()
        let probe = Probe()
        let box = WorkerBox()
        // serve retires the fence on its second call, which only the safety timeout reaches.
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 50,
                                 descriptors: { [channel.readEnd] },
                                 serve: {
                                     let timedOut = box.worker?.lastWakeTimedOut ?? false
                                     if probe.callCount >= 1 { probe.retire() }
                                     return probe.serve(sawTimeout: timedOut)
                                 })
        box.worker = worker
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 2) { probe.isCompleted })
        #expect(probe.timeouts.last == true)
        worker.stop()
    }

    @Test("a fence without a descriptor is polled at the 1 ms fallback interval, not spun")
    func fallbackPollsAtInterval() {
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], descriptors: { [-1] },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        Thread.sleep(forTimeInterval: 0.2)
        worker.stop()
        #expect(probe.callCount >= 20)
        #expect(probe.callCount < 1_000)
    }

    @Test("SECANT_GPU3D_POLL_US set explicitly keeps the timed poll, even when descriptors exist")
    func explicitIntervalKeepsTimedPoll() {
        let channel = Channel()
        let probe = Probe()
        let worker = GPU3DWorker(environment: ["SECANT_GPU3D_POLL_US": "100"],
                                 descriptors: { [channel.readEnd] },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        Thread.sleep(forTimeInterval: 0.2)
        worker.stop()
        #expect(probe.callCount >= 50)
    }
}
