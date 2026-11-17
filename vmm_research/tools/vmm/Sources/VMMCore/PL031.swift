import Foundation

/// Register model of the Arm PrimeCell Real Time Clock (PL031).
///
/// The model is based on the PL031 Technical Reference Manual and covers the
/// subset of behaviour the UEFI `GetTime` path relies on: reading the current
/// time, setting it through the load register, and the identification
/// registers. The time is obtained from a closure supplied by the caller, so
/// tests can advance it by hand.
///
/// The reported time is kept as an offset from the clock: DR reads
/// `now() - offset`, which starts at zero and is recomputed whenever LR is
/// written. All arithmetic wraps at 32 bits, as it does in the hardware.
///
/// The model is thread safe: the vCPU thread calls `read`/`write` while the
/// clock closure may be called from the same thread. All state is guarded by a
/// lock, and the clock closure is invoked while the lock is held so that a load
/// and a subsequent read see a consistent offset.
public final class PL031: @unchecked Sendable {
    // Register offsets (word aligned) from the PL031 Technical Reference Manual.
    private enum Register {
        static let data: UInt64 = 0x000         // DR
        static let match: UInt64 = 0x004        // MR
        static let load: UInt64 = 0x008         // LR
        static let control: UInt64 = 0x00C      // CR
        static let interruptMaskSet: UInt64 = 0x010   // IMSC
        static let rawInterruptStatus: UInt64 = 0x014 // RIS
        static let maskedInterruptStatus: UInt64 = 0x018 // MIS
        static let interruptClear: UInt64 = 0x01C     // ICR

        static let peripheralID0: UInt64 = 0xFE0
        static let peripheralID1: UInt64 = 0xFE4
        static let peripheralID2: UInt64 = 0xFE8
        static let peripheralID3: UInt64 = 0xFEC
        static let cellID0: UInt64 = 0xFF0
        static let cellID1: UInt64 = 0xFF4
        static let cellID2: UInt64 = 0xFF8
        static let cellID3: UInt64 = 0xFFC
    }

    /// Bit 0 of CR enables the counter; bit 0 of IMSC enables the match
    /// interrupt. No interrupt is ever raised, so both are stored only.
    private static let interruptBit: UInt32 = 1 << 0

    private let lock = NSLock()
    private let now: @Sendable () -> UInt32

    // Registers without side effects.
    private var matchValue = UInt32(0)
    private var loadValue = UInt32(0)
    private var control = UInt32(1)
    private var interruptMask = UInt32(0)

    /// How far the clock is ahead of the reported time. Reading DR subtracts it.
    private var offset = UInt32(0)

    /// Creates a real time clock model.
    /// - Parameter now: returns the current UNIX time in seconds. Called on
    ///   every read of DR and on every write of LR.
    public init(now: @escaping @Sendable () -> UInt32) {
        self.now = now
    }

    // MARK: - Bus access

    /// Reads a register. `size` is the access width in bytes.
    public func read(offset: UInt64, size: Int) -> UInt64 {
        lock.lock()
        let value = readLocked(offset: offset)
        lock.unlock()
        return mask(value, size: size)
    }

    /// Writes a register. `size` is the access width in bytes. Unknown offsets
    /// and read-only registers are ignored.
    public func write(offset: UInt64, size: Int, value: UInt64) {
        let value = UInt32(truncatingIfNeeded: value)

        lock.lock()
        switch offset {
        case Register.match:
            matchValue = value

        case Register.load:
            // Setting the time means re-basing the offset on the current clock.
            loadValue = value
            self.offset = now() &- value

        case Register.control:
            control = value & Self.interruptBit

        case Register.interruptMaskSet:
            interruptMask = value & Self.interruptBit

        default:
            // DR, RIS, MIS, ICR and the identification registers are read-only
            // or have no effect; anything else is unimplemented.
            break
        }
        lock.unlock()
    }

    // MARK: - Warm reset

    /// Returns the clock to its power-on state.
    ///
    /// The match, load and mask registers go back to their initial values and
    /// the offset dropped, so DR reports the clock again. The time source keeps
    /// running, as a real RTC does across a reset.
    public func reset() {
        lock.lock()
        matchValue = 0
        loadValue = 0
        control = 1
        interruptMask = 0
        offset = 0
        lock.unlock()
    }

    // MARK: - Helpers

    private func readLocked(offset: UInt64) -> UInt64 {
        switch offset {
        case Register.data:
            return UInt64(now() &- self.offset)

        case Register.match:
            return UInt64(matchValue)

        case Register.load:
            return UInt64(loadValue)

        case Register.control:
            return UInt64(control)

        case Register.interruptMaskSet:
            return UInt64(interruptMask)

        case Register.rawInterruptStatus, Register.maskedInterruptStatus:
            // No interrupt is modelled, so no status bit is ever set.
            return 0

        case Register.peripheralID0:
            return 0x31
        case Register.peripheralID1:
            return 0x10
        case Register.peripheralID2:
            return 0x14
        case Register.peripheralID3:
            return 0x00
        case Register.cellID0:
            return 0x0D
        case Register.cellID1:
            return 0xF0
        case Register.cellID2:
            return 0x05
        case Register.cellID3:
            return 0xB1

        default:
            // ICR is write-only; everything else is unimplemented.
            return 0
        }
    }

    /// Truncates a register value to an access of `size` bytes.
    private func mask(_ value: UInt64, size: Int) -> UInt64 {
        switch size {
        case 1:
            return value & 0xFF
        case 2:
            return value & 0xFFFF
        case 4:
            return value & 0xFFFF_FFFF
        default:
            return value & 0xFFFF_FFFF
        }
    }
}
