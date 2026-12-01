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

    /// A list of descriptors the test can change while the GPU thread reads it.
    private final class DescriptorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var fds: [Int32]

        init(_ fds: [Int32]) {
            self.fds = fds
        }

        func set(_ new: [Int32]) {
            lock.lock()
            fds = new
            lock.unlock()
        }

        var value: [Int32] {
            lock.lock()
            defer { lock.unlock() }
            return fds
        }
    }

    @Test("a descriptor number reused by a new context is watched again on the next wait")
    func reusedDescriptorNumberIsWatched() {
        var first: Channel? = Channel()
        let oldNumber = first?.readEnd ?? -1
        let box = DescriptorBox([oldNumber])
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 2_000,
                                 descriptors: { box.value },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.callCount >= 1 })
        Thread.sleep(forTimeInterval: 0.05)

        // The old channel closes, and a new one takes its descriptor number.
        first = nil
        let second = Channel()
        guard second.readEnd == oldNumber else {
            // The OS gave another number, so the reuse this test needs did not happen.
            worker.stop()
            return
        }
        box.set([second.readEnd])
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.callCount >= 2 })
        // Let the thread enter its wait on the new descriptor before the renderer writes.
        Thread.sleep(forTimeInterval: 0.05)

        probe.retire()
        let started = Date()
        second.signal()
        #expect(waitUntil(seconds: 0.5) { probe.isCompleted })
        #expect(Date().timeIntervalSince(started) < 0.5)
        worker.stop()
    }

    @Test("a request while the thread waits on a silent descriptor wakes it with one signal")
    func requestWakesWaitingThread() {
        let channel = Channel()
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 10_000,
                                 descriptors: { [channel.readEnd] },
                                 serve: { probe.serve(sawTimeout: false) })
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.callCount >= 1 })
        Thread.sleep(forTimeInterval: 0.05)

        probe.retire()
        let before = worker.wakeSignalCount()
        let started = Date()
        worker.request()
        #expect(waitUntil(seconds: 1) { probe.isCompleted })
        #expect(Date().timeIntervalSince(started) < 0.5)
        #expect(worker.wakeSignalCount() - before == 1)
        worker.stop()
    }

    @Test("requests made while the thread is busy in serve signal the wake at most once")
    func busyRequestsSignalOnce() {
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let probe = Probe()
        let worker = GPU3DWorker(environment: [:], serve: {
            // The first round blocks here until the test releases it.
            if probe.callCount == 0 {
                entered.signal()
                gate.wait()
            }
            return probe.serve(sawTimeout: false)
        })
        worker.start()
        worker.request()
        #expect(entered.wait(timeout: .now() + 2) == .success)

        let before = worker.wakeSignalCount()
        for _ in 0..<100 {
            worker.request()
        }
        #expect(worker.wakeSignalCount() - before <= 1)

        gate.signal()
        worker.drain()
        // The 100 requests were made during the blocked round, so a later round serves them.
        #expect(probe.callCount >= 2)
        worker.stop()
    }
}
