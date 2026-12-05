import Foundation

package final class Mutex: @unchecked Sendable {
    fileprivate var raw = pthread_mutex_t()

    package init() {
        pthread_mutex_init(&raw, nil)
    }

    deinit {
        pthread_mutex_destroy(&raw)
    }

    package func withLock<T>(_ body: () throws -> T) rethrows -> T {
        pthread_mutex_lock(&raw)
        defer { pthread_mutex_unlock(&raw) }
        return try body()
    }
}

/// A reader-writer lock (`pthread_rwlock_t`). Concurrent vCPU MMIO exits and
/// background USB/xHCI callbacks acquire the shared read lock so independent
/// devices run in parallel; warm reset acquires the exclusive write lock.
package final class RWLock: @unchecked Sendable {
    private var raw = pthread_rwlock_t()

    package init() {
        pthread_rwlock_init(&raw, nil)
    }

    deinit {
        pthread_rwlock_destroy(&raw)
    }

    package func withReadLock<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(&raw)
        defer { pthread_rwlock_unlock(&raw) }
        return try body()
    }

    package func withWriteLock<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(&raw)
        defer { pthread_rwlock_unlock(&raw) }
        return try body()
    }
}

/// A condition variable paired with the `Mutex` it is waited on. Used to park
/// vCPUs that PSCI has turned off, and to wake them when CPU_ON arrives.
package final class Condition: @unchecked Sendable {
    private var raw = pthread_cond_t()

    package init() {
        pthread_cond_init(&raw, nil)
    }

    deinit {
        pthread_cond_destroy(&raw)
    }

    /// Waits on `mutex`, which the caller holds. Spurious wake-ups are handled
    /// by the waiters' loops, so no timed wait is needed.
    package func wait(_ mutex: Mutex) {
        pthread_cond_wait(&raw, &mutex.raw)
    }

    package func broadcast() {
        pthread_cond_broadcast(&raw)
    }
}
