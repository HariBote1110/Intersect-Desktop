import Foundation

/// Holds the newest value until the consumer takes it, so a burst of frames becomes
/// one delivery of the latest frame. Values are never reordered; a value posted
/// while another is pending replaces it.
public final class LatestFrameSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Value?

    public init() {}

    /// Stores `value` as the newest one. Returns true when the slot was empty, which
    /// means the caller must schedule a delivery; false when one is already scheduled.
    public func post(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasEmpty = pending == nil
        pending = value
        return wasEmpty
    }

    /// Removes and returns the newest value, or nil when nothing is pending.
    public func take() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        let value = pending
        pending = nil
        return value
    }
}
