import Foundation

// The 3D side of `VirtioGPU` (stage E3, see progress/secant-virtio-gpu-3d.md): the 3D
// commands, the fence timelines and the GPU thread that runs the control queue of a
// device with a `GPU3DBackend`. Everything here runs on the GPU thread, except the
// entry points `processQueue`, `reset` and `stop` that `VirtioGPU` forwards.

/// A control chain whose reply waits for a fence. Only the GPU thread touches
/// `VirtioGPU.pendingFences`.
struct PendingFence {
    /// The timeline: the context for a ring fence, nil for a global fence.
    var context: UInt32?
    var ringIndex: UInt8
    var fenceID: UInt64
    var chain: DescriptorChain
    var queue: VirtQueue
    /// The reply, written when the fence retires.
    var reply: ControlReply
    /// When the fence was created, on the monotonic clock (`DispatchTime.uptimeNanoseconds`).
    var createdNanoseconds: UInt64
}

/// How the GPU thread waits while fences are pending. By default it blocks until a fence
/// descriptor of the backend becomes readable (see `GPU3DWorker`), and polls the backend at
/// `intervalMicroseconds` only for fences that have no descriptor. `SECANT_GPU3D_POLL_US`
/// set to a whole number of microseconds makes the interval explicit: the thread then polls
/// on that timer for every pending fence, as before the descriptors existed. 0 yields the
/// processor instead of waiting, for experiments only.
struct GPU3DPollPolicy: Equatable {
    static let environmentName = "SECANT_GPU3D_POLL_US"
    static let defaultMicroseconds = 1000

    let intervalMicroseconds: Int
    /// True when `SECANT_GPU3D_POLL_US` holds a valid value.
    let isExplicit: Bool

    /// Reads the interval from `environment`. Unset, empty, negative or not a whole number
    /// means the default, and the default is not explicit.
    init(environment: [String: String]) {
        let text = environment[Self.environmentName]?.trimmingCharacters(in: .whitespaces) ?? ""
        if let value = Int(text), value >= 0 {
            intervalMicroseconds = value
            isExplicit = true
        } else {
            intervalMicroseconds = Self.defaultMicroseconds
            isExplicit = false
        }
    }

    /// The pause as a time interval, in seconds.
    var interval: TimeInterval {
        TimeInterval(intervalMicroseconds) / 1_000_000
    }
}

/// The create-to-retire times of the fences, for the console summary. Kept in nanoseconds
/// from the monotonic clock.
///
/// The samples go into a fixed histogram, so the memory is the same whatever the count. Bins are
/// 1 µs wide below 128 µs; from 128 µs each power-of-two octave up to 2^21 µs (about 2.1 s) holds
/// eight bins of one eighth of the octave. A percentile is the lower edge of the bin that holds
/// the nearest-rank sample: it is exact for whole microseconds below 128 µs, and otherwise within
/// one bin (at most 12.5% of the value) below the true value. Longer samples share the last bin.
/// The sum, the count and the maximum are exact. Guarded by the device lock (`VirtioGPU.lock`).
struct FenceLatency {
    static let linearLimitMicroseconds: UInt64 = 128
    static let firstOctave = 7
    static let lastOctave = 20
    static let subBinsPerOctave = 8
    static let bucketCount = 128 + (lastOctave - firstOctave + 1) * subBinsPerOctave

    private var bins = [UInt64](repeating: 0, count: FenceLatency.bucketCount)
    private(set) var count = 0
    private(set) var sumNanoseconds: UInt64 = 0
    private(set) var maxNanoseconds: UInt64 = 0

    /// The number of histogram bins. Fixed, so the statistics keep the same memory.
    var binCount: Int {
        bins.count
    }

    /// The bin that holds a whole number of microseconds.
    static func bin(forMicroseconds microseconds: UInt64) -> Int {
        if microseconds < linearLimitMicroseconds {
            return Int(microseconds)
        }
        let octave = 63 - microseconds.leadingZeroBitCount
        guard octave <= lastOctave else { return bucketCount - 1 }
        let sub = Int((microseconds >> UInt64(octave - 3)) & 7)
        return 128 + (octave - firstOctave) * subBinsPerOctave + sub
    }

    /// The lower edge of a bin, in whole microseconds.
    static func lowerEdge(ofBin index: Int) -> UInt64 {
        if index < 128 {
            return UInt64(index)
        }
        let octave = (index - 128) / subBinsPerOctave + firstOctave
        let sub = UInt64((index - 128) % subBinsPerOctave)
        return (UInt64(1) << UInt64(octave)) + (sub << UInt64(octave - 3))
    }

    mutating func record(nanoseconds value: UInt64) {
        bins[Self.bin(forMicroseconds: value / 1_000)] += 1
        count += 1
        sumNanoseconds &+= value
        maxNanoseconds = max(maxNanoseconds, value)
    }

    /// The nearest-rank percentile, `percent` from 1 to 100, in whole microseconds; nil with no fences.
    /// The 100th percentile is the exact maximum.
    func percentileMicroseconds(_ percent: Int) -> UInt64? {
        guard count > 0 else { return nil }
        if percent >= 100 {
            return maxNanoseconds / 1_000
        }
        let rank = max(1, (percent * count + 99) / 100)
        var cumulative = 0
        for index in bins.indices {
            cumulative += Int(bins[index])
            if cumulative >= rank {
                return Self.lowerEdge(ofBin: index)
            }
        }
        return maxNanoseconds / 1_000
    }

    var medianMicroseconds: UInt64? {
        percentileMicroseconds(50)
    }

    var p90Microseconds: UInt64? {
        percentileMicroseconds(90)
    }

    var maxMicroseconds: UInt64? {
        percentileMicroseconds(100)
    }

    /// One phrase for the console summary, or nil when no fence has retired.
    var summaryText: String? {
        guard let median = medianMicroseconds, let p90 = p90Microseconds, let max = maxMicroseconds else {
            return nil
        }
        return "fence latency n=\(count) median \(median) us, p90 \(p90) us, max \(max) us"
    }
}

/// A fence retirement the backend reported, waiting for the GPU thread to apply it.
struct FenceRetirement {
    var context: UInt32?
    var ringIndex: UInt8
    var fenceID: UInt64
}

/// The safety-timeout polls, and the fences they retired (the missed wakes): the wait ended by
/// the timeout, not by a descriptor, and `poll()` then retired a fence on it. Every miss is
/// counted, by category; only the first `detailLimit` get a detail line. Only the GPU thread
/// touches it. Its `summaryText` goes to the console summary.
struct MissedWakeLog {
    static let detailLimit = 50

    /// One fence a timed-out wait did not wake for.
    struct Event {
        /// The timeline: nil for a global fence.
        var context: UInt32?
        /// The context's capset, when the device saw its creation.
        var capset: UInt32?
        var ringIndex: UInt8
        var fenceID: UInt64
        /// Create-to-retire time of the fence, at the poll that found it.
        var ageMicroseconds: UInt64
        /// How long the timed-out wait lasted: the fence was not seen for at least this long.
        var waitMicroseconds: UInt64
        /// Whether the fence's context had a descriptor in the list the wait watched.
        var descriptorWatched: Bool
        /// Whether that descriptor was readable just before the poll: a byte arrived after the
        /// wait returned, so the wake was late rather than lost.
        var readableBeforePoll: Bool
        var watchedDescriptorCount: Int
    }

    private(set) var total = 0
    private(set) var timeouts = 0
    /// Timeouts that ended with a request still unserved: a request whose wake byte was not seen.
    private(set) var timeoutsWithPendingRequest = 0
    private(set) var categoryCounts: [String: Int] = [:]

    /// Counts one safety timeout that ended a wait with fences pending.
    mutating func recordTimeout(requestPending: Bool) {
        timeouts += 1
        if requestPending {
            timeoutsWithPendingRequest += 1
        }
    }

    /// Counts a missed wake. Returns its detail line while under `detailLimit`, nil after.
    mutating func record(_ event: Event) -> String? {
        total += 1
        let category = Self.category(for: event)
        categoryCounts[category, default: 0] += 1
        guard total <= Self.detailLimit else { return nil }
        let capset = event.capset.map { "\($0)" } ?? "-"
        let context = event.context.map { "\($0)" } ?? "global"
        return "gpu3d: missed wake #\(total): context \(context), capset \(capset), ring \(event.ringIndex),"
            + " fence \(event.fenceID), age \(event.ageMicroseconds) us, wait \(event.waitMicroseconds) us,"
            + " descriptor \(event.descriptorWatched ? "watched" : "not watched"),"
            + " readable before poll \(event.readableBeforePoll ? "yes" : "no"),"
            + " \(event.watchedDescriptorCount) descriptor(s) in the wait"
    }

    /// The grouping key: context, capset, ring, whether the context's descriptor was watched,
    /// and whether it was readable just before the poll.
    static func category(for event: Event) -> String {
        let context = event.context.map { "\($0)" } ?? "global"
        let capset = event.capset.map { "\($0)" } ?? "-"
        return "context \(context) capset \(capset) ring \(event.ringIndex)"
            + " descriptor \(event.descriptorWatched ? "watched" : "not watched")"
            + " \(event.readableBeforePoll ? "readable-before-poll" : "silent")"
    }

    /// One line for the console, or nil when no safety timeout has happened.
    var summaryText: String? {
        guard timeouts > 0 || total > 0 else { return nil }
        let categories = categoryCounts.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "; ")
        var text = "safety timeouts \(timeouts) (\(timeoutsWithPendingRequest) with a request pending),"
            + " missed wakes \(total)"
        if !categories.isEmpty {
            text += " [\(categories)]"
        }
        return text
    }
}

/// A blob resource made by `RESOURCE_CREATE_BLOB`.
struct BlobResource {
    var size: UInt64
}

/// A blob resource mapped by `RESOURCE_MAP_BLOB`, at `offset` in the host visible region.
struct BlobMapping {
    var offset: UInt64
    /// The blob's size in the guest, which is the range the mapping takes in the region.
    var length: UInt64
    var mapping: GPUBlobMapping
}

/// The scanout that `SET_SCANOUT_BLOB` sets, and the frame copy the device fills for it.
struct BlobScanout {
    var resourceID: UInt32
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    /// Plane 0's stride and offset in the blob, from `SET_SCANOUT_BLOB`.
    var stride: Int
    var offset: Int
    /// The frame: the scanout's full size, in the scanout's format, with tightly packed rows.
    var frame: VirtioGPU.Resource
    /// True until a flush has copied the frame: the first flush after `SET_SCANOUT_BLOB` copies the
    /// whole frame, later flushes copy only the rectangle they name.
    var needsFullCopy = true
}

/// Where the host pointer of a blob that a scanout reads comes from, for the trace.
enum BlobPointerSource: String {
    /// The mapping the guest made with `RESOURCE_MAP_BLOB`.
    case guest = "guest-map"
    /// A host-only mapping, made for the scanout and kept until the blob is unmapped or unreferenced.
    case host = "host-map"
}

/// The `kevent` system call. The bare name also finds the structure of the same name, so the
/// call goes through this function value, whose type picks the system call.
private let submitKevent: @convention(c) (Int32, UnsafePointer<kevent>?, Int32, UnsafeMutablePointer<kevent>?, Int32, UnsafePointer<timespec>?) -> Int32 = kevent

/// The thread a 3D device runs its control queue on. It calls `serve` after each request,
/// posted job or drain, and while `serve` reports pending fences it waits for the backend:
/// on the fence descriptors that `descriptors` returns (a readable descriptor means the
/// renderer may have retired fences of that context), and on the safety timeout in case a
/// wake is missed. A descriptor of -1, or none at all, means the renderer has no channel;
/// then the thread waits `pollPolicy.intervalMicroseconds` (1 ms by default) and calls `serve`.
/// Jobs run on the thread before `serve`, in the order posted.
///
/// Requests, posted jobs and `stop` trigger a user event on a kqueue, which the wait also watches,
/// so none of them waits for the timeout. A trigger is sent only while the thread is in that
/// wait and none is pending, so a busy thread takes no trigger per request.
final class GPU3DWorker: @unchecked Sendable {
    /// How the thread waits between two polls while fences are pending. Read once, at init.
    let pollPolicy: GPU3DPollPolicy
    /// The longest wait on the descriptors with no wake: the guard against a missed wake.
    let safetyPollMilliseconds: Int32
    /// Whether the wait before the current `serve` ended by the safety timeout rather than a
    /// wake. Written and read on the GPU thread only.
    private(set) var lastWakeTimedOut = false
    /// The descriptors the last wait watched (-1 among them when a context has none), and how
    /// long that wait lasted, in nanoseconds. Written and read on the GPU thread only.
    private(set) var lastWatched: [Int32] = []
    private(set) var lastWaitNanoseconds: UInt64 = 0
    /// Whether a request was still unserved when the last wait ended. Written and read on the GPU thread only.
    private(set) var lastRequestPending = false

    private let condition = NSCondition()
    private let serve: () -> Bool
    private let descriptors: () -> [Int32]
    /// Test seam: runs on the thread in the gap between deciding to wait and waiting.
    private let beforeWait: (() -> Void)?
    private var jobs: [() -> Void] = []
    /// Requests made so far, and requests served so far. Both guarded by `condition`.
    private var requested: UInt64 = 0
    private var served: UInt64 = 0
    private var stopping = false
    private var finished = false
    /// Whether `serve` last reported pending fences. Guarded by `condition`.
    private var polling = false
    /// Whether the GPU thread is inside its kqueue wait, and whether a wake trigger has been
    /// sent since that wait began. Guarded by `condition`.
    private var waiting = false
    private var wakeSent = false
    /// Whether the GPU thread is parked in `condition.wait()`. Guarded by `condition`.
    private var conditionWaiting = false
    /// Number of callers currently blocked inside `drain()`. Guarded by `condition`.
    private var drainWaiters = 0
    /// How many wake triggers were sent. Guarded by `condition`.
    private(set) var wakeSignalsSent: UInt64 = 0
    private var thread: Thread?
    /// The kqueue the GPU thread waits on. It holds a user event that wakes the wait, and a
    /// read filter for each fence descriptor. Made in `init`, closed in `deinit`.
    private let kqueue: Int32
    /// The read filters the last wait registered, so the next wait can delete the ones it drops.
    /// Written and read on the GPU thread only.
    private var registered: [Int32] = []
    /// Reusable change and event buffers for the wait. Written and read on the GPU thread only.
    private var changes: [KernelEvent] = []
    private var events: [KernelEvent] = []

    /// `serve` runs on the thread and returns whether fences are still pending. `descriptors`
    /// returns the fence descriptors to wait on while fences are pending, on the thread.
    /// `environment` supplies `SECANT_GPU3D_POLL_US`; tests pass their own.
    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         safetyPollMilliseconds: Int32 = 50,
         descriptors: @escaping () -> [Int32] = { [] },
         serve: @escaping () -> Bool,
         beforeWait: (() -> Void)? = nil) {
        self.serve = serve
        self.descriptors = descriptors
        self.beforeWait = beforeWait
        self.pollPolicy = GPU3DPollPolicy(environment: environment)
        self.safetyPollMilliseconds = safetyPollMilliseconds
        kqueue = Darwin.kqueue()
        precondition(kqueue >= 0, "the GPU thread's kqueue could not be made")
        _ = fcntl(kqueue, F_SETFD, FD_CLOEXEC)
        // The wake: a user event that stays triggered until the wait takes it, then clears.
        var wake = KernelEvent(ident: Self.wakeIdent, filter: Int16(EVFILT_USER),
                          flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil)
        precondition(submitKevent(kqueue, &wake, 1, nil, 0, nil) == 0,
                     "the GPU thread's wake event could not be registered")
    }

    deinit {
        close(kqueue)
    }

    /// The identifier of the user event that wakes the GPU thread.
    private static let wakeIdent: UInt = 1
    /// The `kevent` structure. The bare name also finds the C function, so this alias names the type.
    private typealias KernelEvent = kevent

    /// Starts the thread. Call once.
    func start() {
        condition.lock()
        let thread = Thread { [self] in self.run() }
        thread.name = "secant.virtio-gpu.3d"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        condition.unlock()
        thread.start()
    }

    /// Asks the thread for one round of `serve`.
    func request() {
        condition.lock()
        requested += 1
        if conditionWaiting {
            condition.signal()
        }
        let trigger = wakeNeededLocked()
        condition.unlock()
        if trigger { triggerWake() }
    }

    /// Runs `job` on the thread before the next round of `serve`.
    func post(_ job: @escaping () -> Void) {
        condition.lock()
        jobs.append(job)
        requested += 1
        if conditionWaiting {
            condition.signal()
        }
        let trigger = wakeNeededLocked()
        condition.unlock()
        if trigger { triggerWake() }
    }

    /// Runs `body` on the thread and blocks until it returns; a throw from `body` is thrown here.
    /// A stopped thread runs no job: the call returns without running `body`.
    func runAndWait(_ body: @escaping () throws -> Void) throws {
        let done = DispatchSemaphore(value: 0)
        let failure = FailureBox()
        condition.lock()
        let stopping = self.stopping
        var trigger = false
        if !stopping {
            jobs.append {
                do {
                    try body()
                } catch {
                    failure.error = error
                }
                done.signal()
            }
            requested += 1
            if conditionWaiting {
                condition.signal()
            }
            trigger = wakeNeededLocked()
        }
        condition.unlock()
        if stopping {
            return
        }
        if trigger { triggerWake() }
        done.wait()
        if let error = failure.error {
            throw error
        }
    }

    /// The error a job on the GPU thread threw. Written there, read after its signal.
    private final class FailureBox: @unchecked Sendable {
        var error: Error?
    }

    /// Whether the caller runs on the thread itself. A job that waits for the thread from
    /// the thread would deadlock, so such a job runs its body here instead.
    func isCurrentThread() -> Bool {
        Thread.current === thread
    }

    /// Blocks until the thread has run one full round that began after this call.
    func drain() {
        condition.lock()
        requested += 1
        let target = requested
        if conditionWaiting {
            condition.signal()
        }
        let trigger = wakeNeededLocked()
        condition.unlock()
        if trigger { triggerWake() }
        condition.lock()
        drainWaiters += 1
        while served < target && !finished {
            condition.wait()
        }
        drainWaiters -= 1
        condition.unlock()
    }

    /// Ends the thread and waits for it, unless called from the thread itself.
    func stop() {
        condition.lock()
        stopping = true
        condition.broadcast()
        wakeSignalsSent += 1
        wakeSent = true
        condition.unlock()
        triggerWake()
        condition.lock()
        if Thread.current !== thread {
            while !finished {
                condition.wait()
            }
        }
        condition.unlock()
    }

    /// Under `condition`, which the caller holds: whether a trigger must be sent, and counts it
    /// when so. Only a thread in its wait needs one, and only the first request of that wait
    /// sends it; the caller sends the trigger after unlocking.
    private func wakeNeededLocked() -> Bool {
        guard waiting && !wakeSent else { return false }
        wakeSent = true
        wakeSignalsSent += 1
        return true
    }

    /// How many wake triggers were sent so far. Takes `condition` itself, so any thread may call it.
    func wakeSignalCount() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return wakeSignalsSent
    }

    /// Triggers the wake event. A trigger that arrives when no wait is in progress is kept by
    /// the kqueue, so the next wait returns at once. Called without `condition` held.
    private func triggerWake() {
        var trigger = KernelEvent(ident: Self.wakeIdent, filter: Int16(EVFILT_USER),
                             flags: 0, fflags: UInt32(NOTE_TRIGGER), data: 0, udata: nil)
        _ = submitKevent(kqueue, &trigger, 1, nil, 0, nil)
    }

    /// Waits on the wake event and the descriptors, for at most the time the list calls for, in
    /// one `kevent` call. Runs on the GPU thread without `condition` held.
    private func waitForDescriptors(_ list: [Int32]) {
        let hasFallback = list.isEmpty || list.contains { $0 < 0 }
        let timeout: Int32 = hasFallback
            ? Int32(max(1, (pollPolicy.intervalMicroseconds + 999) / 1000))
            : safetyPollMilliseconds

        // Every listed descriptor is added on every wait, never skipped as already registered:
        // a closed descriptor leaves the kqueue by itself, and its number may belong to a new context.
        changes.removeAll(keepingCapacity: true)
        for fd in list where fd >= 0 {
            changes.append(KernelEvent(ident: UInt(fd), filter: Int16(EVFILT_READ),
                                  flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil))
        }
        for fd in registered where !list.contains(fd) {
            changes.append(KernelEvent(ident: UInt(fd), filter: Int16(EVFILT_READ),
                                  flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil))
        }
        // Room for every change to report an error, and for every event, the wake included.
        if events.count < changes.count + 1 {
            events = [KernelEvent](repeating: KernelEvent(ident: 0, filter: 0, flags: 0, fflags: 0, data: 0, udata: nil),
                              count: changes.count + 1)
        }
        var spec = timespec(tv_sec: Int(timeout) / 1000, tv_nsec: Int(timeout % 1000) * 1_000_000)

        let started = DispatchTime.now().uptimeNanoseconds
        let count = changes.withUnsafeMutableBufferPointer { changeBuffer in
            events.withUnsafeMutableBufferPointer { eventBuffer in
                submitKevent(kqueue, changeBuffer.baseAddress, Int32(changeBuffer.count),
                              eventBuffer.baseAddress, Int32(eventBuffer.count), &spec)
            }
        }
        let failure = count < 0 ? errno : 0
        lastWaitNanoseconds = DispatchTime.now().uptimeNanoseconds &- started
        if count >= 0 {
            registered.removeAll(keepingCapacity: true)
            for fd in list where fd >= 0 {
                registered.append(fd)
            }
        } else {
            // A failed call may have applied some changes: keep every descriptor that may still be
            // registered, so the next wait deletes the dropped ones (a delete it no longer needs
            // comes back as ENOENT, which is ignored).
            for fd in list where fd >= 0 && !registered.contains(fd) {
                registered.append(fd)
            }
        }

        // Without EV_RECEIPT, a change that fails comes back as an event flagged EV_ERROR. A
        // delete of a descriptor the kqueue already dropped (ENOENT) is expected and ignored.
        // Any other error means a bad descriptor, which would end every wait at once: sleep then,
        // but only for the fallback interval, so a request that comes meanwhile waits no longer.
        var badDescriptor = false
        var realEvent = false
        if count > 0 {
            for event in events[0..<Int(count)] {
                if event.flags & UInt16(EV_ERROR) != 0 {
                    if Int32(truncatingIfNeeded: event.data) != ENOENT {
                        badDescriptor = true
                    }
                } else {
                    realEvent = true
                }
            }
        }
        if (count < 0 && failure != EINTR) || (count > 0 && badDescriptor && !realEvent) {
            usleep(useconds_t(max(1, (pollPolicy.intervalMicroseconds + 999) / 1000)) * 1000)
        }
        lastWakeTimedOut = count == 0 && !hasFallback
    }

    /// The watched descriptors that are readable now, checked without waiting and without
    /// reading them. Runs on the GPU thread after a wait.
    func readableWatchedDescriptors() -> [Int32] {
        let fds = lastWatched.filter { $0 >= 0 }
        guard !fds.isEmpty else { return [] }
        var watched = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        let ready = watched.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 0) }
        guard ready > 0 else { return [] }
        return zip(fds, watched).filter { $0.1.revents != 0 }.map { $0.0 }
    }

    private func run() {
        condition.lock()
        while !stopping {
            if served == requested && !polling {
                conditionWaiting = true
                condition.wait()
                conditionWaiting = false
                continue
            }
            if served == requested {
                // Only fences are pending. An explicit interval keeps the timed poll; otherwise
                // wait for the renderer's descriptors, with the wake event and the safety timeout.
                if pollPolicy.isExplicit {
                    lastWakeTimedOut = false
                    if pollPolicy.intervalMicroseconds > 0 {
                        conditionWaiting = true
                        _ = condition.wait(until: Date(timeIntervalSinceNow: pollPolicy.interval))
                        conditionWaiting = false
                    } else {
                        condition.unlock()
                        sched_yield()
                        condition.lock()
                    }
                } else {
                    let list = descriptors()
                    lastWatched = list
                    // Set under `condition`: a request counted after this point sees `waiting`
                    // and sends the trigger, and one counted before it was seen by the check above.
                    waiting = true
                    wakeSent = false
                    condition.unlock()
                    beforeWait?()
                    waitForDescriptors(list)
                    condition.lock()
                    waiting = false
                    lastRequestPending = requested != served
                }
            }
            let target = requested
            let pending: [() -> Void]
            if jobs.isEmpty {
                pending = []
            } else {
                pending = jobs
                jobs.removeAll(keepingCapacity: true)
            }
            condition.unlock()

            for job in pending {
                job()
            }
            let stillPolling = serve()

            condition.lock()
            polling = stillPolling
            served = target
            if drainWaiters > 0 {
                condition.broadcast()
            }
        }
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

extension VirtioGPU {
    // MARK: - GPU thread

    /// Runs on the GPU thread: serves the queued control chains, polls the backend while
    /// fences are pending and completes the replies of the retired fences. Returns whether
    /// fences are still pending.
    func serveGPUThread() -> Bool {
        guard let backend else { return false }
        threadLock.lock()
        let queue = controlQueue
        threadLock.unlock()

        if let queue {
            drainControlQueue(queue)
        }
        completeRetirements()
        if !pendingFences.isEmpty {
            // Read the watched descriptors before the poll drains them: a byte that arrived
            // after the wait returned is then visible here, so the wake was late, not lost.
            let timedOut = worker?.lastWakeTimedOut == true
            let readable = timedOut ? (worker?.readableWatchedDescriptors() ?? []) : []
            backend.poll()
            let completed = completeRetirements()
            // A fence that retires at the safety timeout was not reported by its descriptor.
            // The timeout keeps the guest from stalling; the miss is counted, not logged per event.
            if timedOut {
                recordSafetyPoll(completed: completed, readable: readable)
            }
        }
        return !pendingFences.isEmpty
    }

    /// Counts a safety timeout, and each fence the poll after it retired (see `MissedWakeLog`).
    /// Prints the detail line of the first `MissedWakeLog.detailLimit` misses. Runs on the GPU thread.
    private func recordSafetyPoll(completed: [PendingFence], readable: [Int32]) {
        guard let worker else { return }
        lock.lock()
        missedWakes.recordTimeout(requestPending: worker.lastRequestPending)
        lock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        for fence in completed {
            let descriptor = watchedDescriptors.first { $0.context == fence.context }?.descriptor
            let event = MissedWakeLog.Event(
                context: fence.context,
                capset: fence.context.flatMap { contextCapsets[$0] },
                ringIndex: fence.ringIndex,
                fenceID: fence.fenceID,
                ageMicroseconds: (now &- fence.createdNanoseconds) / 1_000,
                waitMicroseconds: worker.lastWaitNanoseconds / 1_000,
                descriptorWatched: (descriptor ?? -1) >= 0,
                readableBeforePoll: descriptor.map { readable.contains($0) } ?? false,
                watchedDescriptorCount: watchedDescriptors.count)
            lock.lock()
            let line = missedWakes.record(event)
            lock.unlock()
            if let line {
                FileHandle.standardError.write(Data((line + "\n").utf8))
            }
        }
    }

    /// The descriptors the pending fences wait on: one per context in the queue, -1 for a
    /// context the renderer has no channel for. Also keeps the pairs for `recordSafetyPoll`.
    /// Runs on the GPU thread.
    func pendingFenceDescriptors() -> [Int32] {
        guard let backend else { return [] }
        pendingFenceContextsScratch.removeAll(keepingCapacity: true)
        for fence in pendingFences where !pendingFenceContextsScratch.contains(where: { $0 == fence.context }) {
            pendingFenceContextsScratch.append(fence.context)
        }
        watchedDescriptors.removeAll(keepingCapacity: true)
        pendingFenceDescriptorsScratch.removeAll(keepingCapacity: true)
        for context in pendingFenceContextsScratch {
            let descriptor = backend.fenceDescriptor(context: context)
            watchedDescriptors.append((context: context, descriptor: descriptor))
            pendingFenceDescriptorsScratch.append(descriptor)
        }
        return pendingFenceDescriptorsScratch
    }

    /// Serves every available chain of the control queue. Replies that are ready go to the
    /// used ring at once; fenced replies wait in `pendingFences`. Signals the transport once
    /// if anything was used.
    private func drainControlQueue(_ queue: VirtQueue) {
        var used = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                // A broken chain stops the queue until the driver resets it.
                break
            }
            if let reply = serveControl(chain, queue: queue) {
                complete(chain: chain, queue: queue, reply: reply)
                used = true
            }
        }
        completeRetirements()
        if used {
            signalUsedRing()
        }
    }

    /// Executes one control chain. Returns the reply when it is ready now, or nil when the
    /// chain was queued behind a fence.
    private func serveControl(_ chain: DescriptorChain, queue: VirtQueue) -> ControlReply? {
        guard let backend else { return nil }
        guard readReadableBytes(from: chain.buffers, into: &requestScratch), requestScratch.count >= Self.headerSize,
              let header = parseHeader(requestScratch) else {
            return reply(type: Response.errorUnspecified, payload: [], to: nil)
        }

        let (type, payload) = execute(&requestScratch, header: header)
        commandTrace?.command(requestScratch, header: header, reply: type)
        notifyScanoutFlushIfPending()
        notifyCursorChangeIfPending()
        notifyBlobMappedIfPending()
        let answer = reply(type: type, payload: payload, to: header)

        guard header.flags & Self.flagFence != 0, Self.isSuccess(type) else {
            return answer
        }
        let ringTimeline = header.flags & Self.flagInfoRingIndex != 0
        let timeline = ringTimeline ? header.context : nil
        let rc = backend.createFence(context: timeline, ringIndex: header.ringIndex, fenceID: header.fence)
        lock.lock()
        fencesCreated += 1
        let tracer = self.tracer
        lock.unlock()
        tracer?.fence(created: true, context: timeline, ringIndex: header.ringIndex, fenceID: header.fence, status: rc)
        guard rc == 0 else {
            return reply(type: Response.errorUnspecified, payload: [], to: header)
        }
        pendingFences.append(PendingFence(
            context: timeline,
            ringIndex: header.ringIndex,
            fenceID: header.fence,
            chain: chain,
            queue: queue,
            reply: answer,
            createdNanoseconds: DispatchTime.now().uptimeNanoseconds
        ))
        return nil
    }

    /// Applies the fence retirements the backend reported, in arrival order. A retirement
    /// completes every pending reply on its timeline whose fence id is at or below it, in
    /// submission order.
    /// Returns the fences it completed, in the order they completed.
    @discardableResult
    private func completeRetirements() -> [PendingFence] {
        retirementLock.lock()
        let incoming = retirements
        retirements.removeAll(keepingCapacity: true)
        retirementLock.unlock()
        guard !incoming.isEmpty, !pendingFences.isEmpty else { return [] }

        var used = false
        retiredDurationsScratch.removeAll(keepingCapacity: true)
        retiredFencesScratch.removeAll(keepingCapacity: true)
        let tracer = commandTrace
        for retirement in incoming {
            // Compacts in place: the fences that stay keep their order, and so do the completions.
            var kept = 0
            for index in 0..<pendingFences.count {
                let fence = pendingFences[index]
                guard Self.timelineMatches(fence, retirement), fence.fenceID <= retirement.fenceID else {
                    pendingFences[kept] = fence
                    kept += 1
                    continue
                }
                let retiredNanoseconds = DispatchTime.now().uptimeNanoseconds
                retiredDurationsScratch.append(retiredNanoseconds &- fence.createdNanoseconds)
                tracer?.fence(created: false, context: fence.context, ringIndex: fence.ringIndex,
                              fenceID: fence.fenceID)
                complete(chain: fence.chain, queue: fence.queue, reply: fence.reply)
                used = true
                retiredFencesScratch.append(fence)
            }
            pendingFences.removeLast(pendingFences.count - kept)
        }
        if !retiredDurationsScratch.isEmpty {
            lock.lock()
            fencesRetired += retiredDurationsScratch.count
            for duration in retiredDurationsScratch {
                fenceLatency.record(nanoseconds: duration)
            }
            lock.unlock()
        }
        if used {
            signalUsedRing()
        }
        return retiredFencesScratch
    }

    /// Writes a reply into the chain's device-writable buffers and places the chain in
    /// the used ring. The caller signals the transport.
    private func complete(chain: DescriptorChain, queue: VirtQueue, reply: ControlReply) {
        let written = copyOut(reply, toWritableIn: chain.buffers)
        try? queue.pushUsed(head: chain.head, writtenLength: written)
    }

    /// Tells the transport that the control queue's used ring has new entries.
    private func signalUsedRing() {
        threadLock.lock()
        let signal = usedRingSignal
        threadLock.unlock()
        signal?(Queue.control)
    }

    /// Records a retirement from the backend. Only queues it; the GPU thread applies it.
    func recordRetirement(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) {
        retirementLock.lock()
        retirements.append(FenceRetirement(context: context, ringIndex: ringIndex, fenceID: fenceID))
        retirementLock.unlock()
    }

    /// Runs on the GPU thread after `reset`: frees what the backend holds for the device.
    func releaseBackend(resourceIDs: [UInt32], mappedIDs: [UInt32], contexts: [UInt32]) {
        guard let backend else { return }
        pendingFences.removeAll()
        retirementLock.lock()
        retirements.removeAll()
        retirementLock.unlock()
        for context in contexts {
            backend.destroyContext(id: context)
        }
        for id in mappedIDs {
            _ = backend.unmapBlob(resourceID: id)
        }
        for id in resourceIDs {
            backend.unrefResource(id)
        }
    }

    /// Whether a pending fence sits on the timeline of a retirement. A global retirement
    /// (nil context) matches the global fences only; a ring retirement matches its ring.
    private static func timelineMatches(_ fence: PendingFence, _ retirement: FenceRetirement) -> Bool {
        guard fence.context == retirement.context else { return false }
        return retirement.context == nil || fence.ringIndex == retirement.ringIndex
    }

    static func isSuccess(_ type: UInt32) -> Bool {
        type & 0xFF00 == 0x1100
    }

    // MARK: - 3D commands (called with the device lock held)

    /// Serves the 3D commands. Without a backend every one of them is refused.
    func execute3D(_ request: [UInt8], header: ControlHeader) -> (UInt32, [UInt8]) {
        guard let backend else { return (Response.errorUnspecified, []) }
        switch header.type {
        case Command.ctxCreate:
            return (createContext(request, header: header, backend: backend), [])
        case Command.ctxDestroy:
            guard header.context != 0 else { return (Response.errorInvalidParameter, []) }
            backend.destroyContext(id: header.context)
            contextIDs.remove(header.context)
            return (Response.okNoData, [])
        case Command.ctxAttachResource, Command.ctxDetachResource:
            return (contextResource(request, header: header, backend: backend), [])
        case Command.resourceCreate3D:
            return (createResource3D(request, backend: backend), [])
        case Command.resourceCreateBlob:
            return (createBlob(request, context: header.context, backend: backend), [])
        case Command.resourceMapBlob:
            return mapBlob(request, backend: backend)
        case Command.resourceUnmapBlob:
            return (unmapBlob(request, backend: backend), [])
        case Command.setScanoutBlob:
            return (setScanoutBlob(request), [])
        default:
            return (Response.errorUnspecified, [])
        }
    }

    /// `CTX_CREATE`: `nlen` at 24, `context_init` at 28 (its low byte is the capset),
    /// `debug_name` from 32.
    private func createContext(_ request: [UInt8], header: ControlHeader, backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 32, header.context != 0 else { return Response.errorInvalidParameter }
        let available = min(64, request.count - 32)
        let length = min(Int(wire32(request, at: 24)), available)
        let name = String(decoding: request[32..<(32 + length)], as: UTF8.self)
        let capsetID = wire32(request, at: 28) & 0xFF
        guard backend.createContext(id: header.context, capsetID: capsetID, name: name) == 0 else {
            return Response.errorUnspecified
        }
        contextIDs.insert(header.context)
        contextCapsets[header.context] = capsetID
        return Response.okNoData
    }

    /// `CTX_ATTACH_RESOURCE` and `CTX_DETACH_RESOURCE`: `resource_id` at 24. The resource
    /// must exist, as QEMU requires.
    private func contextResource(_ request: [UInt8], header: ControlHeader, backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 28 else { return Response.errorInvalidParameter }
        let id = wire32(request, at: 24)
        guard resources[id] != nil || blobs[id] != nil else { return Response.errorInvalidResource }
        if header.type == Command.ctxAttachResource {
            backend.attachResource(context: header.context, resource: id)
        } else {
            backend.detachResource(context: header.context, resource: id)
        }
        return Response.okNoData
    }

    /// `RESOURCE_CREATE_3D` (72 bytes): `resource_id` at 24, `target` 28, `format` 32,
    /// `bind` 36, `width` 40, `height` 44, `depth` 48, `array_size` 52, `last_level` 56,
    /// `nr_samples` 60, `flags` 64. The host copy is allocated when first read.
    private func createResource3D(_ request: [UInt8], backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 72 else { return Response.errorInvalidParameter }
        let id = wire32(request, at: 24)
        let width = wire32(request, at: 40)
        let height = wire32(request, at: 44)
        guard id != 0 else { return Response.errorInvalidResource }
        guard resources[id] == nil, blobs[id] == nil else { return Response.errorUnspecified }
        guard width > 0, height > 0 else { return Response.errorInvalidParameter }

        let arguments = GPUResourceCreate3D(
            resourceID: id,
            target: wire32(request, at: 28),
            format: wire32(request, at: 32),
            bind: wire32(request, at: 36),
            width: width,
            height: height,
            depth: wire32(request, at: 48),
            arraySize: wire32(request, at: 52),
            lastLevel: wire32(request, at: 56),
            samples: wire32(request, at: 60),
            flags: wire32(request, at: 64)
        )
        guard backend.createResource3D(arguments) == 0 else { return Response.errorUnspecified }
        resources[id] = Resource(format: arguments.format, width: Int(width), height: Int(height), pixels: [])
        return Response.okNoData
    }

    /// Runs `SUBMIT_3D` and `TRANSFER_TO_HOST_3D` / `TRANSFER_FROM_HOST_3D` with the device lock
    /// released, as `execute` routes them. Only the GPU thread calls the backend, so these calls
    /// stay serialised without a lock of their own. Touches no device state except, after a
    /// successful `TRANSFER_TO_HOST_3D` of the scanout resource, `scanoutHasContent`, which is
    /// set under the lock again.
    func executeBackendCommand(_ request: inout [UInt8], header: ControlHeader, backend: GPU3DBackend) -> (UInt32, [UInt8]) {
        if header.type == Command.submit3D {
            return (submit3D(&request, header: header, backend: backend), [])
        }
        let response = transfer3D(request, header: header, backend: backend)
        // A successful transfer has a request of at least 72 bytes, so the resource id is in range.
        if response == Response.okNoData, header.type == Command.transferToHost3D {
            let resourceID = wire32(request, at: 56)
            lock.lock()
            if scanout?.resourceID == resourceID {
                scanoutHasContent = true
            }
            lock.unlock()
        }
        return (response, [])
    }

    /// `TRANSFER_TO_HOST_3D` and `TRANSFER_FROM_HOST_3D` (72 bytes): `box` at 24 (six words),
    /// `offset` 48, `resource_id` 56, `level` 60, `stride` 64, `layer_stride` 68. Called without
    /// the device lock, from `executeBackendCommand`.
    private func transfer3D(_ request: [UInt8], header: ControlHeader, backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 72 else { return Response.errorInvalidParameter }
        let box = GPUBox(
            x: wire32(request, at: 24),
            y: wire32(request, at: 28),
            z: wire32(request, at: 32),
            width: wire32(request, at: 36),
            height: wire32(request, at: 40),
            depth: wire32(request, at: 44)
        )
        let arguments = GPUTransfer3D(
            context: header.context,
            resourceID: wire32(request, at: 56),
            box: box,
            offset: wire64(request, at: 48),
            level: wire32(request, at: 60),
            stride: wire32(request, at: 64),
            layerStride: wire32(request, at: 68)
        )
        if header.type == Command.transferToHost3D {
            guard backend.transferToHost3D(arguments) == 0 else { return Response.errorUnspecified }
        } else {
            guard backend.transferFromHost3D(arguments) == 0 else { return Response.errorUnspecified }
        }
        return Response.okNoData
    }

    /// `SUBMIT_3D`: `size` at 24, then the command buffer from 32. A buffer that is not a
    /// multiple of four bytes is refused, as virglrenderer refuses it (EFAULT). Called without
    /// the device lock, from `executeBackendCommand`.
    private func submit3D(_ request: inout [UInt8], header: ControlHeader, backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 32 else { return Response.errorInvalidParameter }
        let size = Int(wire32(request, at: 24))
        guard size <= request.count - 32 else { return Response.errorInvalidParameter }
        guard size % 4 == 0 else { return Response.errorUnspecified }
        // The command bytes are handed over in place as a mutable slice of `requestScratch` so
        // backends taking a non-const C pointer (virgl_renderer_submit_cmd) avoid a second copy.
        let status = request.withUnsafeMutableBytes { raw in
            backend.submit3D(context: header.context,
                             commands: UnsafeMutableRawBufferPointer(rebasing: raw[32..<(32 + size)]))
        }
        guard status == 0 else {
            return Response.errorUnspecified
        }
        return Response.okNoData
    }

    /// `RESOURCE_CREATE_BLOB` (56 bytes, then `nr_entries` entries of 16 bytes): `resource_id`
    /// at 24, `blob_mem` 28, `blob_flags` 32, `nr_entries` 36, `blob_id` 40, `size` 48.
    /// Guest memory entries become host iovecs for a guest blob; other blobs take none.
    /// The blob belongs to the command's context: a HOST3D blob made on context 0 is refused
    /// by the renderer.
    private func createBlob(_ request: [UInt8], context: UInt32, backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 56 else { return Response.errorInvalidParameter }
        let id = wire32(request, at: 24)
        let blobMemory = wire32(request, at: 28)
        let count = wire32(request, at: 36)
        let size = wire64(request, at: 48)
        guard id != 0 else { return Response.errorInvalidResource }
        guard resources[id] == nil, blobs[id] == nil else { return Response.errorUnspecified }
        guard size > 0 else { return Response.errorInvalidParameter }
        guard count <= Self.maximumBackingEntries, request.count >= 56 + Int(count) * 16 else {
            return Response.errorInvalidParameter
        }

        var iovecs: [GPUHostIOVec] = []
        if blobMemory == Self.blobMemGuest {
            for index in 0..<Int(count) {
                let base = 56 + index * 16
                let address = wire64(request, at: base)
                let length = Int(wire32(request, at: base + 8))
                guard memory.contains(address, length: length),
                      let pointer = memory.pointer(at: address, length: length) else {
                    return Response.errorUnspecified
                }
                iovecs.append(GPUHostIOVec(base: pointer, length: length))
            }
        }

        let arguments = GPUBlobCreate(
            context: context,
            resourceID: id,
            blobMemory: blobMemory,
            blobFlags: wire32(request, at: 32),
            blobID: wire64(request, at: 40),
            size: size
        )
        guard backend.createBlob(arguments, iovecs: iovecs) == 0 else { return Response.errorUnspecified }
        blobs[id] = BlobResource(size: size)
        return Response.okNoData
    }

    /// `RESOURCE_MAP_BLOB` (40 bytes): `resource_id` at 24, `offset` at 32. The mapping
    /// must lie inside the host visible region, at a multiple of `blobMapGranule`, and must
    /// not overlap another mapping. The reply is `OK_MAP_INFO`. The host side of the
    /// mapping is left to `blobMapped`.
    private func mapBlob(_ request: [UInt8], backend: GPU3DBackend) -> (UInt32, [UInt8]) {
        guard request.count >= 40 else { return (Response.errorInvalidParameter, []) }
        let id = wire32(request, at: 24)
        let offset = wire64(request, at: 32)
        guard let blob = blobs[id] else { return (Response.errorInvalidResource, []) }
        guard blobMapping(id) == nil else { return (Response.errorUnspecified, []) }
        let region = threeD?.hostVisibleSize ?? 0
        guard offset <= region, blob.size <= region - offset else {
            return (Response.errorInvalidParameter, [])
        }
        let granule = threeD?.blobMapGranule ?? BlobMapGranule.sixteenKiB
        guard offset % granule == 0 else { return (Response.errorUnspecified, []) }
        guard !overlapsMapping(offset: offset, length: blob.size) else {
            return (Response.errorInvalidParameter, [])
        }
        // A host-only mapping made for a scanout becomes the guest's: one live mapping per blob.
        let mapping: GPUBlobMapping
        if let host = blobHostMappings[id] {
            mapping = host
        } else {
            guard let made = backend.mapBlob(resourceID: id) else { return (Response.errorUnspecified, []) }
            mapping = made
        }
        // A mapping with no cache mode has no map info to answer with. It stays the host mapping
        // for the scanout, and the guest is refused as before.
        guard mapping.mapInfo & Self.mapCacheMask != 0 else {
            blobHostMappings[id] = mapping
            return (Response.errorUnspecified, [])
        }
        blobHostMappings[id] = nil
        blobMappings[id] = BlobMapping(offset: offset, length: blob.size, mapping: mapping)
        blobMappedPending = (offset: offset, mapping: mapping)
        return (Response.okMapInfo, littleEndianWords(mapping.mapInfo, 0))
    }

    /// `RESOURCE_UNMAP_BLOB` (32 bytes): `resource_id` at 24.
    private func unmapBlob(_ request: [UInt8], backend: GPU3DBackend) -> UInt32 {
        guard request.count >= 28 else { return Response.errorInvalidParameter }
        let id = wire32(request, at: 24)
        guard let mapping = blobMapping(id) else { return Response.errorUnspecified }
        guard backend.unmapBlob(resourceID: id) == 0 else { return Response.errorUnspecified }
        blobMappings[id] = nil
        blobMappedPending = (offset: mapping.offset, mapping: nil)
        return Response.okNoData
    }

    /// The mapping of a blob, or nil when it is not mapped. Runs under the device lock
    /// that `execute` holds, so it must not take the lock itself.
    func blobMapping(_ id: UInt32) -> BlobMapping? {
        blobMappings[id]
    }

    /// Whether `offset..<offset + length` meets a mapping in the region. Runs under the
    /// device lock that `execute` holds.
    private func overlapsMapping(offset: UInt64, length: UInt64) -> Bool {
        blobMappings.values.contains { $0.offset < offset + length && offset < $0.offset + $0.length }
    }

    /// `SET_SCANOUT_BLOB` (96 bytes): `r` at 24, `scanout_id` 40, `resource_id` 44, `width` 48,
    /// `height` 52, `format` 56, `strides` 64, `offsets` 80 (plane 0 is the first of each).
    /// The frame is copied from the blob's host pointer right away, and again at each flush.
    private func setScanoutBlob(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 96 else { return Response.errorInvalidParameter }
        let area = readRect(request, at: 24)
        let scanoutID = wire32(request, at: 40)
        let id = wire32(request, at: 44)
        let width = Int(wire32(request, at: 48))
        let height = Int(wire32(request, at: 52))
        let format = wire32(request, at: 56)
        let stride = Int(wire32(request, at: 64))
        let offset = Int(wire32(request, at: 80))

        guard scanoutID == 0 else { return Response.errorInvalidScanout }
        guard id != 0 else {
            blobScanout = nil
            scanoutHasContent = false
            blobScanoutTraceKey = nil
            releaseScanoutTexture()
            return Response.okNoData
        }
        guard resources[id] != nil || blobs[id] != nil else { return Response.errorInvalidResource }
        guard width > 0, height > 0, Self.channelOrder(of: format) != nil,
              Int(area.width) > 0, Int(area.height) > 0,
              Int(area.x) + Int(area.width) <= width, Int(area.y) + Int(area.height) <= height else {
            return Response.errorInvalidParameter
        }

        scanout = nil
        scanoutHasContent = false
        blobScanoutTraceKey = nil
        lastScanoutSize = "\(width)x\(height)"
        // The frame of the same resource, size and format is kept, so that a refused copy
        // leaves the last frame on the display.
        let frame: VirtioGPU.Resource
        if let previous = blobScanout?.frame, blobScanout?.resourceID == id,
           previous.width == width, previous.height == height, previous.format == format {
            frame = previous
        } else {
            frame = Resource(format: format, width: width, height: height, pixels: [])
        }
        let blob = BlobScanout(
            resourceID: id,
            x: Int(area.x),
            y: Int(area.y),
            width: Int(area.width),
            height: Int(area.height),
            stride: stride,
            offset: offset,
            frame: frame
        )
        blobScanout = blob
        // The blob is shown as a texture when the renderer can share it: the frame is then
        // not copied on every flush.
        let layout = GPUScanoutLayout(width: UInt32(width), height: UInt32(height), format: format,
                                      stride: UInt32(stride), offset: UInt32(offset))
        publishScanoutTexture(resourceID: id, layout: layout, width: width, height: height)
        if scanoutTexturePublished {
            // As after a flush: the texture holds the frame, so the host copy is made when
            // someone asks for it instead of here.
            scanoutHasContent = true
            scanoutFrameStale = true
        } else if readBlobScanout(blob) {
            scanoutHasContent = true
        }
        return Response.okNoData
    }

    // MARK: - Scanout textures

    /// Publishes the texture of the shown resource, or nil when the renderer cannot share it.
    /// Blob scanout handles are cached per `(resourceID, layout)` so swapchain flips reuse them
    /// without recreating Metal textures every frame; non-blob resources keep single-slot release.
    /// Runs on the GPU thread, like every other backend call.
    func publishScanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?, width: Int, height: Int) {
        guard let backend else {
            // Without a backend the frame is copied on every flush, as before.
            blobScanoutTextureCache.removeAll()
            blobScanoutTextureUseOrder = 0
            scanoutTextureResource = nil
            scanoutTextureLayout = nil
            scanoutTexturePublished = false
            scanoutFrameStale = false
            scanoutSlot.publish(texture: nil, width: 0, height: 0)
            return
        }

        if let layout {
            // Switching from a non-blob scanout releases its non-cached handle.
            if let previous = scanoutTextureResource, scanoutTextureLayout == nil {
                backend.releaseScanoutTexture(resourceID: previous)
            }
            if var cached = blobScanoutTextureCache[resourceID], cached.layout == layout {
                blobScanoutTextureUseOrder &+= 1
                cached.lastUsedOrder = blobScanoutTextureUseOrder
                blobScanoutTextureCache[resourceID] = cached
                scanoutTextureResource = resourceID
                scanoutTextureLayout = layout
                scanoutTexturePublished = true
                scanoutFrameStale = false
                scanoutSlot.publish(texture: cached.texture, width: width, height: height)
                return
            }
            if blobScanoutTextureCache.removeValue(forKey: resourceID) != nil {
                backend.releaseScanoutTexture(resourceID: resourceID)
            }
            if blobScanoutTextureCache.count >= Self.blobScanoutTextureCacheLimit,
               let evicted = blobScanoutTextureCache.min(by: { $0.value.lastUsedOrder < $1.value.lastUsedOrder })?.key {
                blobScanoutTextureCache.removeValue(forKey: evicted)
                backend.releaseScanoutTexture(resourceID: evicted)
            }
            guard let texture = backend.scanoutTexture(resourceID: resourceID, layout: layout) else {
                scanoutTextureResource = nil
                scanoutTextureLayout = nil
                scanoutTexturePublished = false
                scanoutFrameStale = false
                scanoutSlot.publish(texture: nil, width: 0, height: 0)
                return
            }
            blobScanoutTextureUseOrder &+= 1
            blobScanoutTextureCache[resourceID] = CachedBlobScanoutTexture(
                layout: layout, texture: texture, lastUsedOrder: blobScanoutTextureUseOrder)
            scanoutTextureResource = resourceID
            scanoutTextureLayout = layout
            scanoutTexturePublished = true
            scanoutFrameStale = false
            scanoutSlot.publish(texture: texture, width: width, height: height)
            return
        }

        // Non-blob 2D/3D scanout: release any cached blob handles and keep single-slot release.
        if !blobScanoutTextureCache.isEmpty {
            for cachedID in blobScanoutTextureCache.keys {
                backend.releaseScanoutTexture(resourceID: cachedID)
            }
            blobScanoutTextureCache.removeAll()
            blobScanoutTextureUseOrder = 0
        }
        if scanoutTextureResource != resourceID || scanoutTextureLayout != nil {
            if scanoutTexturePublished, let previous = scanoutTextureResource, scanoutTextureLayout == nil {
                backend.releaseScanoutTexture(resourceID: previous)
            }
        } else if scanoutTexturePublished {
            let current = scanoutSlot.snapshot()
            if current.width == width, current.height == height, current.texture != nil {
                scanoutFrameStale = false
                return
            }
        }
        guard let texture = backend.scanoutTexture(resourceID: resourceID, layout: nil) else {
            scanoutTextureResource = nil
            scanoutTextureLayout = nil
            scanoutTexturePublished = false
            scanoutFrameStale = false
            scanoutSlot.publish(texture: nil, width: 0, height: 0)
            return
        }
        scanoutTextureResource = resourceID
        scanoutTextureLayout = nil
        scanoutTexturePublished = true
        scanoutFrameStale = false
        scanoutSlot.publish(texture: texture, width: width, height: height)
    }

    /// Releases the texture of the shown resource (and any cached blob handles) and publishes nil.
    /// Runs on the GPU thread.
    func releaseScanoutTexture() {
        for cachedID in blobScanoutTextureCache.keys {
            backend?.releaseScanoutTexture(resourceID: cachedID)
        }
        if scanoutTexturePublished, let previous = scanoutTextureResource, blobScanoutTextureCache[previous] == nil {
            backend?.releaseScanoutTexture(resourceID: previous)
        }
        blobScanoutTextureCache.removeAll()
        blobScanoutTextureUseOrder = 0
        scanoutTextureResource = nil
        scanoutTextureLayout = nil
        scanoutTexturePublished = false
        scanoutFrameStale = false
        scanoutSlot.publish(texture: nil, width: 0, height: 0)
    }

    /// Whether the host copy of the shown frame has to be made on demand: a texture is
    /// published for the shown resource and a flush has made the copy stale.
    func needsLazyScanoutCopy() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanoutTexturePublished && scanoutFrameStale
    }

    /// Makes the host copy of the shown frame, on the GPU thread: the copy reads through
    /// the backend, and every backend call runs on that thread. The copy is made once per
    /// flush: the next flush marks it stale again.
    func copyScanoutOnGPUThread() {
        guard let worker else {
            // Without a GPU thread there is no backend call to make: the copy stays stale.
            return
        }
        if worker.isCurrentThread() {
            // The caller is on the GPU thread: waiting for it would deadlock, so the copy is
            // made here.
            copyScanoutNow()
            return
        }
        try? worker.runAndWait { [weak self] in
            self?.copyScanoutNow()
        }
    }

    /// Makes the host copy of the shown frame now. Runs on the GPU thread.
    private func copyScanoutNow() {
        lock.lock()
        defer { lock.unlock() }
        guard scanoutTexturePublished, scanoutFrameStale else { return }
        // The frame stays stale until the copy succeeds: a refused copy is tried again by the
        // next capture.
        if let blob = blobScanout {
            // The whole frame is copied: a flush names only the rectangle it changed.
            if readBlobScanout(blob) {
                scanoutHasContent = true
                scanoutFrameStale = false
                blobScanout?.needsFullCopy = false
            }
            return
        }
        guard let scanout, let resource = resources[scanout.resourceID], let backend else { return }
        if readScanoutPixels(backend, resourceID: scanout.resourceID, into: resource) {
            scanoutHasContent = true
            scanoutFrameStale = false
        }
    }

    // MARK: - Blob scanout frames (caller holds the lock)

    /// Copies a blob scanout's frame from the blob's host pointer: `width` × `height` pixels,
    /// row `r` at `offset + r × stride`, into tightly packed rows of the frame. With `area` (the
    /// rectangle of a flush) only its rows and columns are copied, unless the frame has no pixels
    /// yet; nil copies the whole frame. Returns whether the frame was filled. A refused copy leaves
    /// the previous frame as it was.
    func readBlobScanout(_ blob: BlobScanout, area: Rect? = nil) -> Bool {
        let frame = blob.frame
        let rowBytes = frame.width * 4
        guard let found = hostPointer(ofBlob: blob.resourceID) else {
            traceBlobScanout("failed res=\(blob.resourceID) reason=map")
            return false
        }
        let mapping = found.mapping
        guard blob.stride >= rowBytes else {
            traceBlobScanout("failed res=\(blob.resourceID) reason=stride \(blob.stride)")
            return false
        }
        let needed = blob.offset + (frame.height - 1) * blob.stride + rowBytes
        guard UInt64(needed) <= mapping.size else {
            traceBlobScanout("failed res=\(blob.resourceID) reason=bounds needed=\(needed) size=\(mapping.size)")
            return false
        }

        var partial = area != nil
        if frame.pixels.count != rowBytes * frame.height {
            frame.pixels = [UInt8](repeating: 0, count: rowBytes * frame.height)
            partial = false
        }
        let columns: Range<Int>
        let rows: Range<Int>
        if let area, partial {
            columns = Int(area.x)..<(Int(area.x) + Int(area.width))
            rows = Int(area.y)..<(Int(area.y) + Int(area.height))
        } else {
            columns = 0..<frame.width
            rows = 0..<frame.height
        }
        let base = mapping.pointer
        let firstByte = columns.lowerBound * 4
        let byteCount = columns.count * 4
        frame.pixels.withUnsafeMutableBytes { destination in
            for row in rows {
                memcpy(destination.baseAddress! + row * rowBytes + firstByte,
                       base + blob.offset + row * blob.stride + firstByte, byteCount)
            }
        }
        traceBlobScanout("res=\(blob.resourceID) source=\(found.source.rawValue) size=\(mapping.size)"
            + " \(frame.width)x\(frame.height) stride=\(blob.stride) offset=\(blob.offset)"
            + " needed=\(needed) format=\(frame.format)")
        traceBlobHead(blob.resourceID, mapping, offset: blob.offset)
        if let tracer {
            tracer.scanoutFrame(resourceID: blob.resourceID, hash: GPUCommandTrace.frameHash(
                frame.pixels, rowBytes: rowBytes, height: frame.height))
        }
        return true
    }

    /// The host pointer a blob scanout reads: the guest's mapping when the guest mapped the blob,
    /// else a host-only mapping that is made once and kept. Nil when the renderer cannot map it.
    /// `mapBlob` is called only when no mapping of the blob is live.
    private func hostPointer(ofBlob id: UInt32) -> (mapping: GPUBlobMapping, source: BlobPointerSource)? {
        if let mapping = blobMappings[id]?.mapping {
            return (mapping, .guest)
        }
        if let mapping = blobHostMappings[id] {
            return (mapping, .host)
        }
        guard let backend, let mapping = backend.mapBlob(resourceID: id) else { return nil }
        blobHostMappings[id] = mapping
        return (mapping, .host)
    }

    /// Writes the first 32 bytes at `offset` of a blob's mapping, once per resource, with the
    /// mapping's pointer. The detail is built only while the trace is on.
    private func traceBlobHead(_ id: UInt32, _ mapping: GPUBlobMapping, offset: Int) {
        guard let tracer, !blobHeadLogged.contains(id) else { return }
        blobHeadLogged.insert(id)
        let count = max(0, min(32, Int(mapping.size) - offset))
        let bytes = (0..<count).map { index -> String in
            let value = mapping.pointer.load(fromByteOffset: offset + index, as: UInt8.self)
            return value < 16 ? "0\(String(value, radix: 16))" : String(value, radix: 16)
        }
        let pointer = String(UInt(bitPattern: mapping.pointer), radix: 16)
        tracer.blobScanout("head res=\(id) ptr=0x\(pointer) offset=\(offset) bytes=\(bytes.joined(separator: " "))")
    }

    /// Writes a `BLOB_SCANOUT` trace line when the detail differs from the last one written.
    /// The detail is built only while the trace is on.
    private func traceBlobScanout(_ detail: @autoclosure () -> String) {
        guard let tracer else { return }
        let text = detail()
        guard text != blobScanoutTraceKey else { return }
        blobScanoutTraceKey = text
        tracer.blobScanout(text)
    }

    // MARK: - Wire helpers (little endian)

    private func wire32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }

    private func wire64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
    }

    /// VIRTIO_GPU_MAP_CACHE_MASK: the cache mode in a blob's `map_info`, 0 when there is none.
    private static let mapCacheMask: UInt32 = 0x0F

    /// The `map_info` word followed by the padding word of `RESP_OK_MAP_INFO`.
    private func littleEndianWords(_ first: UInt32, _ second: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: first >> (8 * UInt32($0))) }
            + (0..<4).map { UInt8(truncatingIfNeeded: second >> (8 * UInt32($0))) }
    }
}
