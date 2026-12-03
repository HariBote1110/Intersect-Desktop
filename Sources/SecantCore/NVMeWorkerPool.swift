import Foundation

/// A fixed set of threads that run NVMe backing-file commands.
///
/// The threads are created once, by `init`, and never use Grand Central
/// Dispatch. Jobs wait in a FIFO under a condition variable and run in
/// submission order, at most `threadCount` at a time. Deallocating the pool
/// lets the threads finish the jobs already queued and then exit, so the
/// owning controller decides their lifetime: they live as long as it does.
final class NVMeWorkerPool: @unchecked Sendable {
    /// The state the threads share. They hold this box and never the pool, so
    /// that deallocating the pool is what stops them.
    private final class Shared: @unchecked Sendable {
        let condition = NSCondition()
        var jobs: [@Sendable () -> Void] = []
        /// Index of the next job to run in `jobs`.
        var next = 0
        var stopping = false
    }

    private let shared = Shared()

    init(threadCount: Int) {
        let shared = shared
        for index in 0..<threadCount {
            let thread = Thread {
                NVMeWorkerPool.run(shared)
            }
            thread.name = "vmm.nvme.io.\(index)"
            thread.stackSize = 512 * 1024
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    deinit {
        shared.condition.lock()
        shared.stopping = true
        shared.condition.broadcast()
        shared.condition.unlock()
    }

    /// Queues one job. Jobs run in FIFO order on the pool's threads.
    func submit(_ job: @escaping @Sendable () -> Void) {
        shared.condition.lock()
        shared.jobs.append(job)
        shared.condition.signal()
        shared.condition.unlock()
    }

    private static func run(_ shared: Shared) {
        while true {
            shared.condition.lock()
            while shared.next == shared.jobs.count, !shared.stopping {
                shared.condition.wait()
            }
            guard shared.next < shared.jobs.count else {
                // Stopping with nothing left to run.
                shared.condition.unlock()
                return
            }
            let job = shared.jobs[shared.next]
            shared.next += 1
            if shared.next == shared.jobs.count {
                // Drained: reuse the storage rather than let it grow.
                shared.jobs.removeAll(keepingCapacity: true)
                shared.next = 0
            }
            shared.condition.unlock()
            job()
        }
    }
}
