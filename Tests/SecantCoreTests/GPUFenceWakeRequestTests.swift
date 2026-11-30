import Foundation
import Testing
@testable import SecantCore

/// A request made after the GPU thread decided to wait, but before it starts waiting, must wake
/// the wait. Its wake byte must not be drained by the thread's own drain (see GPU3DWorker.run).
@Suite("GPUFenceWake lost request")
struct GPUFenceWakeRequestTests {

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class WorkerBox: @unchecked Sendable {
        var worker: GPU3DWorker?
        var fired = false
    }

    private func waitUntil(seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return condition()
    }

    @Test("a request made in the gap before the wait is served at once, not at the 10 s safety poll")
    func requestInGapIsServed() {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let readEnd = fds[0]

        let serves = Counter()
        let box = WorkerBox()
        // Fences stay pending, so the thread keeps waiting on the descriptor.
        let worker = GPU3DWorker(environment: [:], safetyPollMilliseconds: 10_000,
                                 descriptors: { [readEnd] },
                                 serve: {
                                     serves.increment()
                                     return true
                                 },
                                 beforeWait: {
                                     // Once, in the gap between deciding to wait and waiting.
                                     guard let worker = box.worker, !box.fired else { return }
                                     box.fired = true
                                     worker.request()
                                 })
        box.worker = worker
        worker.start()
        worker.request()
        #expect(waitUntil(seconds: 1) { serves.count >= 1 })
        // The first serve left a fence pending, so the thread now waits with the gap request in it.
        #expect(waitUntil(seconds: 2) { serves.count >= 2 })
        worker.stop()
    }
}
