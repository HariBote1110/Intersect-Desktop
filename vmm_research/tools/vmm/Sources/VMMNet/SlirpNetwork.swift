import CSlirp
import Darwin
import Foundation

/// The host side of the guest's network: libslirp (BSD-3-Clause) running as a
/// user-space NAT with the QEMU user-mode defaults, IPv4 only:
/// network 10.0.2.0/24, host 10.0.2.2, DHCP from 10.0.2.15, DNS 10.0.2.3.
///
/// libslirp is not thread-safe, so every libslirp call — creation, input,
/// polling, timers, cleanup — happens on one dedicated thread owned by this
/// class. Frames from the guest arrive through `send(frame:)` on any thread,
/// wait in a lock-protected queue and are handed to `slirp_input` on the slirp
/// thread, which is woken through a pipe that sits in its poll set. Frames
/// towards the guest leave through `onFrame`, called on the slirp thread.
///
/// A failure to create the stack is thrown from `init`; nothing here ever
/// crashes the caller. `stop()` ends the thread (which cleans the stack up on
/// its own way out) and is safe to call more than once; `send(frame:)` after
/// the shutdown is quietly ignored.
public final class SlirpNetwork: @unchecked Sendable {
    public enum NetworkError: Error {
        case wakePipeFailed
        case threadFailed
        case slirpCreationFailed
    }

    /// One timer libslirp asked for. Only the slirp thread touches these; the
    /// array below owns them, so the pointer handed to libslirp stays valid
    /// until `timer_free` removes it.
    private final class Timer {
        let callback: SlirpTimerCb
        let callbackOpaque: UnsafeMutableRawPointer?
        /// Expiry on the monotonic clock in nanoseconds; -1 while disarmed.
        var expiryNanos: Int64 = -1

        init(callback: SlirpTimerCb, callbackOpaque: UnsafeMutableRawPointer?) {
            self.callback = callback
            self.callbackOpaque = callbackOpaque
        }
    }

    /// Frames the guest may queue before the oldest are discarded, the same
    /// drop-tail behaviour a NIC queue has.
    private static let sendQueueDepth = 1024

    private let onFrame: @Sendable ([UInt8]) -> Void

    /// Guards the cross-thread state: the frame queue, the stop request, the
    /// thread handle and the pipe descriptors.
    private let lock = NSLock()
    private var pendingFrames: [[UInt8]] = []
    private var stopRequested = false
    private var thread: pthread_t?
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1

    // Slirp-thread-only state: no lock, nothing else may touch it.
    private var slirp: OpaquePointer?
    private var timers: [Timer] = []
    private var pollFDs: [pollfd] = []

    /// Handshake with `init`: the slirp thread creates the stack and reports
    /// the outcome here, so a creation failure becomes a thrown error.
    private let startSemaphore = DispatchSemaphore(value: 0)
    private var slirpCreated = false

    public init(onFrame: @escaping @Sendable ([UInt8]) -> Void) throws {
        self.onFrame = onFrame

        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { throw NetworkError.wakePipeFailed }
        wakeRead = descriptors[0]
        wakeWrite = descriptors[1]
        // The drain reads until EAGAIN, so the read end must not block.
        _ = fcntl(wakeRead, F_SETFL, O_NONBLOCK)

        // The thread holds an unretained pointer: `deinit` stops and joins it,
        // so the instance always outlives the thread.
        var handle: pthread_t?
        let result = pthread_create(&handle, nil, { raw in
            let network = Unmanaged<SlirpNetwork>.fromOpaque(raw).takeUnretainedValue()
            network.run()
            return nil
        }, Unmanaged.passUnretained(self).toOpaque())
        guard result == 0, let handle else {
            close(wakeRead)
            close(wakeWrite)
            wakeRead = -1
            wakeWrite = -1
            throw NetworkError.threadFailed
        }
        thread = handle

        startSemaphore.wait()
        guard slirpCreated else {
            pthread_join(handle, nil)
            thread = nil
            close(wakeRead)
            close(wakeWrite)
            wakeRead = -1
            wakeWrite = -1
            throw NetworkError.slirpCreationFailed
        }
    }

    deinit {
        stop()
    }

    // MARK: - Public interface

    /// Queue one Ethernet frame from the guest. Thread-safe; after `stop()`
    /// the frame is dropped without an error.
    public func send(frame: [UInt8]) {
        lock.lock()
        guard !stopRequested, thread != nil else {
            lock.unlock()
            return
        }
        pendingFrames.append(frame)
        if pendingFrames.count > Self.sendQueueDepth {
            pendingFrames.removeFirst(pendingFrames.count - Self.sendQueueDepth)
        }
        lock.unlock()
        wake()
    }

    /// End the slirp thread, which calls `slirp_cleanup` on its own way out.
    /// Safe to call twice, and from any thread.
    public func stop() {
        lock.lock()
        if stopRequested {
            lock.unlock()
            // Another caller is already stopping: wait for it to finish so
            // that returning from stop() always means the thread is gone.
            while true {
                lock.lock()
                let done = thread == nil
                lock.unlock()
                if done { return }
                usleep(1000)
            }
        }
        stopRequested = true
        let handle = thread
        lock.unlock()

        wake()
        if let handle {
            pthread_join(handle, nil)
        }

        lock.lock()
        thread = nil
        pendingFrames = []
        if wakeRead >= 0 { close(wakeRead); wakeRead = -1 }
        if wakeWrite >= 0 { close(wakeWrite); wakeWrite = -1 }
        lock.unlock()
    }

    // MARK: - Wake pipe

    /// One byte into the pipe wakes the poll on the slirp thread. A full pipe
    /// already holds a wake-up, so a failed write needs no retry.
    private func wake() {
        lock.lock()
        let descriptor = wakeWrite
        lock.unlock()
        guard descriptor >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(descriptor, &byte, 1)
    }

    private static func monotonicNanos() -> Int64 {
        Int64(bitPattern: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
    }

    // MARK: - The slirp thread

    /// The whole life of the libslirp instance: creation, the poll loop and
    /// cleanup, all on this one thread.
    private func run() {
        var config = SlirpConfig()
        // Version 6 adds the socket registration callbacks below. A version 4
        // config makes libslirp call register_poll_fd instead, which this
        // stack never sets: the first UDP flow then jumps through a null pointer.
        config.version = 6
        config.restricted = 0
        config.in_enabled = true
        config.vnetwork = in_addr(s_addr: inet_addr("10.0.2.0"))
        config.vnetmask = in_addr(s_addr: inet_addr("255.255.255.0"))
        config.vhost = in_addr(s_addr: inet_addr("10.0.2.2"))
        config.in6_enabled = false
        config.vdhcp_start = in_addr(s_addr: inet_addr("10.0.2.15"))
        config.vnameserver = in_addr(s_addr: inet_addr("10.0.2.3"))

        var callbacks = SlirpCb()
        callbacks.send_packet = { buffer, length, opaque in
            guard let buffer, let opaque, length > 0 else { return 0 }
            let network = Unmanaged<SlirpNetwork>.fromOpaque(opaque).takeUnretainedValue()
            let frame = [UInt8](UnsafeBufferPointer(
                start: buffer.assumingMemoryBound(to: UInt8.self), count: length))
            network.onFrame(frame)
            return length
        }
        callbacks.guest_error = { _, _ in
            // Guest misbehaviour is the guest's problem; nothing to do here.
        }
        callbacks.clock_get_ns = { _ in
            SlirpNetwork.monotonicNanos()
        }
        callbacks.timer_new = { callback, callbackOpaque, opaque in
            guard let callback, let opaque else { return nil }
            let network = Unmanaged<SlirpNetwork>.fromOpaque(opaque).takeUnretainedValue()
            let timer = Timer(callback: callback, callbackOpaque: callbackOpaque)
            network.timers.append(timer)
            return Unmanaged.passUnretained(timer).toOpaque()
        }
        callbacks.timer_free = { pointer, opaque in
            guard let pointer, let opaque else { return }
            let network = Unmanaged<SlirpNetwork>.fromOpaque(opaque).takeUnretainedValue()
            let timer = Unmanaged<Timer>.fromOpaque(pointer).takeUnretainedValue()
            network.timers.removeAll { $0 === timer }
        }
        callbacks.timer_mod = { pointer, expiryMillis, opaque in
            guard let pointer, let opaque else { return }
            _ = Unmanaged<SlirpNetwork>.fromOpaque(opaque).takeUnretainedValue()
            let timer = Unmanaged<Timer>.fromOpaque(pointer).takeUnretainedValue()
            timer.expiryNanos = expiryMillis * 1_000_000
        }
        callbacks.notify = { _ in
            // The kick is for the application's I/O thread; the poll loop
            // here IS that thread, so there is nobody to wake.
        }
        // Each round of the poll loop asks libslirp for its whole poll set
        // (slirp_pollfds_fill_socket), so the sockets need no bookkeeping here.
        callbacks.register_poll_socket = { _, _ in }
        callbacks.unregister_poll_socket = { _, _ in }

        slirp = slirp_new(&config, &callbacks, Unmanaged.passUnretained(self).toOpaque())
        slirpCreated = slirp != nil
        startSemaphore.signal()
        guard let slirp else { return }

        let opaque = Unmanaged.passUnretained(self).toOpaque()
        let addPoll: SlirpAddPollSocketCb = { descriptor, events, context in
            guard let context else { return -1 }
            let network = Unmanaged<SlirpNetwork>.fromOpaque(context).takeUnretainedValue()
            var mask: Int16 = 0
            if events & Int32(SLIRP_POLL_IN) != 0 { mask |= Int16(POLLIN) }
            if events & Int32(SLIRP_POLL_OUT) != 0 { mask |= Int16(POLLOUT) }
            if events & Int32(SLIRP_POLL_PRI) != 0 { mask |= Int16(POLLPRI) }
            network.pollFDs.append(pollfd(fd: descriptor, events: mask, revents: 0))
            return Int32(network.pollFDs.count - 1)
        }
        let getREvents: SlirpGetREventsCb = { index, context in
            guard let context else { return 0 }
            let network = Unmanaged<SlirpNetwork>.fromOpaque(context).takeUnretainedValue()
            guard index >= 0, Int(index) < network.pollFDs.count else { return 0 }
            let ready = network.pollFDs[Int(index)].revents
            var events: Int32 = 0
            if ready & Int16(POLLIN) != 0 { events |= Int32(SLIRP_POLL_IN) }
            if ready & Int16(POLLOUT) != 0 { events |= Int32(SLIRP_POLL_OUT) }
            if ready & Int16(POLLPRI) != 0 { events |= Int32(SLIRP_POLL_PRI) }
            if ready & (Int16(POLLERR) | Int16(POLLNVAL)) != 0 { events |= Int32(SLIRP_POLL_ERR) }
            if ready & Int16(POLLHUP) != 0 { events |= Int32(SLIRP_POLL_HUP) }
            return events
        }

        loop: while true {
            lock.lock()
            let stopping = stopRequested
            let wakeDescriptor = wakeRead
            lock.unlock()
            if stopping || wakeDescriptor < 0 { break loop }

            // The wake pipe is always index 0; libslirp's sockets follow.
            pollFDs = [pollfd(fd: wakeDescriptor, events: Int16(POLLIN), revents: 0)]
            var timeout: UInt32 = .max
            slirp_pollfds_fill_socket(slirp, &timeout, addPoll, opaque)

            // The poll must also reach the earliest armed timer.
            let now = Self.monotonicNanos()
            for timer in timers where timer.expiryNanos >= 0 {
                let remainingMillis = max(0, (timer.expiryNanos - now) / 1_000_000)
                timeout = min(timeout, UInt32(min(remainingMillis, Int64(UInt32.max))))
            }
            let millis = timeout == .max ? -1 : Int32(min(timeout, UInt32(Int32.max)))
            let ready = poll(&pollFDs, nfds_t(pollFDs.count), millis)

            // Guest frames first, so libslirp sees them in the same round as
            // the socket events they may cause.
            if pollFDs[0].revents & Int16(POLLIN) != 0 {
                var buffer = [UInt8](repeating: 0, count: 256)
                while read(wakeDescriptor, &buffer, buffer.count) > 0 {}
                lock.lock()
                let frames = pendingFrames
                pendingFrames = []
                lock.unlock()
                for frame in frames {
                    frame.withUnsafeBufferPointer { bytes in
                        slirp_input(slirp, bytes.baseAddress, Int32(bytes.count))
                    }
                }
            }

            slirp_pollfds_poll(slirp, ready < 0 ? 1 : 0, getREvents, opaque)

            // Fire due timers. The callback may free or re-arm timers, so the
            // walk is over a snapshot and skips what has been freed.
            let fired = Self.monotonicNanos()
            for timer in timers where timer.expiryNanos >= 0 && timer.expiryNanos <= fired {
                guard timers.contains(where: { $0 === timer }) else { continue }
                timer.expiryNanos = -1
                timer.callback(timer.callbackOpaque)
            }
        }

        slirp_cleanup(slirp)
        self.slirp = nil
    }
}