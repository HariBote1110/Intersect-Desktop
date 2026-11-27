import Foundation

/// The Generic Event Device (ACPI0013) the guest sees as `GED_`. Its event selector
/// is a 4 byte register at offset 0 of the device's MMIO page.
///
/// A 4 byte read returns the pending event bits and clears them (read-to-clear). An
/// 8 byte read at offset 0 does the same, zero-extended: a QWordAcc field reads that
/// way, and the event must still reach the guest. Writes are ignored; any other
/// access reads zero and leaves the bits alone.
/// The host raises an event by setting its bit and pulsing the device's SPI.
public final class GenericEventDevice: @unchecked Sendable {
    /// Bit 1 of the selector: a power-down (power button) event.
    public static let powerDownBit: UInt32 = 0x2

    private let lock = NSLock()
    private var pending: UInt32 = 0

    public init() {}

    /// Reads the selector. A 4 or 8 byte read at offset 0 returns the pending bits and clears them.
    public func read(offset: UInt64, width: Int) -> UInt64 {
        guard offset == 0, width == 4 || width == 8 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let value = pending
        pending = 0
        return UInt64(value)
    }

    /// Writes are ignored: the guest cannot clear or raise events.
    public func write(offset: UInt64, width: Int, value: UInt64) {}

    /// Marks a power-down event pending. Returns true when the interrupt should be
    /// pulsed, and false when an earlier power-down is still unread: the guest
    /// has not yet seen that event, so a second pulse would add nothing.
    @discardableResult
    public func requestPowerDown() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasPending = pending & Self.powerDownBit != 0
        pending |= Self.powerDownBit
        return !wasPending
    }
}
