import Synchronization

/// A coalescing flag for a signal handler that publishes no other data.
public struct PendingSignalFlag: ~Copyable, Sendable {
    private let pending = Atomic(false)

    public init() {}

    public func raise() {
        pending.store(true, ordering: .relaxed)
    }

    public func consume() -> Bool {
        pending.exchange(false, ordering: .relaxed)
    }
}
