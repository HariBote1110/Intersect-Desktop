import Foundation

/// Register model of the Arm PrimeCell UART (PL011).
///
/// The model is based on the PL011 Technical Reference Manual and covers the subset
/// of behaviour the Linux `amba-pl011` driver relies on: data transmission and
/// reception, flag reporting, the interrupt status/mask/clear set and the
/// PrimeCell identification registers.
///
/// The model is thread safe: the vCPU thread calls `read`/`write`, while the
/// standard-input thread calls `receive`. All state is guarded by a lock, and the
/// callbacks are always invoked after the lock has been released.
public final class PL011: @unchecked Sendable {
    /// Depth of the receive FIFO in bytes.
    public static let receiveFIFOCapacity = 32

    // Register offsets (word aligned) from the PL011 Technical Reference Manual.
    private enum Register {
        static let data: UInt64 = 0x000            // DR
        static let receiveStatus: UInt64 = 0x004   // RSR (read) / ECR (write)
        static let flag: UInt64 = 0x018            // FR
        static let lowPowerCounter: UInt64 = 0x020 // ILPR
        static let integerBaudDivisor: UInt64 = 0x024 // IBRD
        static let fractionalBaudDivisor: UInt64 = 0x028 // FBRD
        static let lineControl: UInt64 = 0x02C     // LCR_H
        static let control: UInt64 = 0x030         // CR
        static let interruptFIFOLevel: UInt64 = 0x034 // IFLS
        static let interruptMaskSet: UInt64 = 0x038   // IMSC
        static let rawInterruptStatus: UInt64 = 0x03C // RIS
        static let maskedInterruptStatus: UInt64 = 0x040 // MIS
        static let interruptClear: UInt64 = 0x044  // ICR
        static let DMAcontrol: UInt64 = 0x048      // DMACR

        static let peripheralID0: UInt64 = 0xFE0
        static let peripheralID1: UInt64 = 0xFE4
        static let peripheralID2: UInt64 = 0xFE8
        static let peripheralID3: UInt64 = 0xFEC
        static let cellID0: UInt64 = 0xFF0
        static let cellID1: UInt64 = 0xFF4
        static let cellID2: UInt64 = 0xFF8
        static let cellID3: UInt64 = 0xFFC
    }

    // Flag register bits (FR, 0x018).
    private enum Flag {
        static let clearToSend: UInt32 = 1 << 0
        static let dataSetReady: UInt32 = 1 << 1
        static let dataCarrierDetect: UInt32 = 1 << 2
        static let busy: UInt32 = 1 << 3
        static let receiveFIFOEmpty: UInt32 = 1 << 4
        static let transmitFIFOFull: UInt32 = 1 << 5
        static let receiveFIFOFull: UInt32 = 1 << 6
        static let transmitFIFOEmpty: UInt32 = 1 << 7
    }

    // Interrupt bits. Only the receive and transmit lines are modelled.
    private enum Interrupt {
        static let receive: UInt32 = 1 << 4   // RXIS
        static let transmit: UInt32 = 1 << 5  // TXIS
    }

    private let lock = NSLock()
    private let raiseInterruptHandler: @Sendable (Bool) -> Void
    private let transmitHandler: @Sendable (UInt8) -> Void

    // Receive FIFO, oldest byte first.
    private var receiveFIFO: [UInt8] = []

    // Latched transmit interrupt. The transmit FIFO is always empty, so TXIS is
    // asserted whenever the model is idle; ICR clears the latch and the next write
    // to DR asserts it again.
    private var transmitInterruptLatched = true

    /// Current state of the level triggered interrupt line.
    private var interruptLineActive = false

    // Programmed registers.
    private var receiveStatus = UInt32(0)
    private var lowPowerCounter = UInt32(0)
    private var integerBaudDivisor = UInt32(0)
    private var fractionalBaudDivisor = UInt32(0)
    private var lineControl = UInt32(0)
    private var control = UInt32(0)
    private var interruptFIFOLevel = UInt32(0)
    private var interruptMask = UInt32(0)
    private var DMAcontrol = UInt32(0)

    /// Creates a UART model.
    /// - Parameters:
    ///   - raiseInterrupt: called whenever the state of the interrupt line
    ///     (`(RIS & IMSC) != 0`) changes, with the new state.
    ///   - transmit: called once for every byte written to DR.
    public init(
        raiseInterrupt: @escaping @Sendable (Bool) -> Void,
        transmit: @escaping @Sendable (UInt8) -> Void
    ) {
        self.raiseInterruptHandler = raiseInterrupt
        self.transmitHandler = transmit
    }

    // MARK: - Bus access

    /// Reads a register. `size` is the access width in bytes.
    public func read(offset: UInt64, size: Int) -> UInt64 {
        var pendingLineState: Bool?

        lock.lock()
        let value = readLocked(offset: offset)
        pendingLineState = updateInterruptLineLocked()
        lock.unlock()

        if let state = pendingLineState {
            raiseInterruptHandler(state)
        }
        return mask(value, size: size)
    }

    /// Writes a register. `size` is the access width in bytes. Unknown offsets and
    /// read-only registers are ignored.
    public func write(offset: UInt64, size: Int, value: UInt64) {
        var pendingLineState: Bool?
        var byteToTransmit: UInt8?

        lock.lock()
        switch offset {
        case Register.data:
            let byte = UInt8(truncatingIfNeeded: value)
            byteToTransmit = byte
            transmitInterruptLatched = true

        case Register.receiveStatus:
            // ECR: writing acknowledges the error status. No errors are modelled.
            receiveStatus = 0

        case Register.lowPowerCounter:
            lowPowerCounter = UInt32(truncatingIfNeeded: value)

        case Register.integerBaudDivisor:
            integerBaudDivisor = UInt32(truncatingIfNeeded: value)

        case Register.fractionalBaudDivisor:
            fractionalBaudDivisor = UInt32(truncatingIfNeeded: value)

        case Register.lineControl:
            lineControl = UInt32(truncatingIfNeeded: value)

        case Register.control:
            control = UInt32(truncatingIfNeeded: value)

        case Register.interruptFIFOLevel:
            interruptFIFOLevel = UInt32(truncatingIfNeeded: value)

        case Register.interruptMaskSet:
            interruptMask = UInt32(truncatingIfNeeded: value)

        case Register.interruptClear:
            let clear = UInt32(truncatingIfNeeded: value)
            if clear & Interrupt.transmit != 0 {
                transmitInterruptLatched = false
            }
            // RXIS follows the receive FIFO level and is therefore not latched.

        case Register.DMAcontrol:
            DMAcontrol = UInt32(truncatingIfNeeded: value)

        default:
            // FLAG, RIS, MIS and the identification registers are read-only;
            // anything else is unimplemented.
            break
        }
        pendingLineState = updateInterruptLineLocked()
        lock.unlock()

        if let byte = byteToTransmit {
            transmitHandler(byte)
        }
        if let state = pendingLineState {
            raiseInterruptHandler(state)
        }
    }

    /// Appends a byte to the receive FIFO. Bytes arriving while the FIFO is full
    /// are discarded.
    public func receive(_ byte: UInt8) {
        var pendingLineState: Bool?

        lock.lock()
        if receiveFIFO.count < Self.receiveFIFOCapacity {
            receiveFIFO.append(byte)
        }
        pendingLineState = updateInterruptLineLocked()
        lock.unlock()

        if let state = pendingLineState {
            raiseInterruptHandler(state)
        }
    }

    /// Returns the UART to its power-on state.
    ///
    /// The receive FIFO is emptied, every programmed register goes back to
    /// zero, and the transmit interrupt is latched again because the transmit
    /// FIFO is idle. The interrupt line is lowered through the usual callback
    /// when it was up, so a reset never leaves a stale assertion behind.
    public func reset() {
        var pendingLineState: Bool?

        lock.lock()
        receiveFIFO.removeAll(keepingCapacity: false)
        receiveStatus = 0
        lowPowerCounter = 0
        integerBaudDivisor = 0
        fractionalBaudDivisor = 0
        lineControl = 0
        control = 0
        interruptFIFOLevel = 0
        interruptMask = 0
        DMAcontrol = 0
        transmitInterruptLatched = true
        pendingLineState = updateInterruptLineLocked()
        lock.unlock()

        if let state = pendingLineState {
            raiseInterruptHandler(state)
        }
    }

    // MARK: - Locked helpers

    private func readLocked(offset: UInt64) -> UInt64 {
        switch offset {
        case Register.data:
            // Reading DR removes the oldest byte; an empty FIFO reads as zero.
            guard !receiveFIFO.isEmpty else { return 0 }
            return UInt64(receiveFIFO.removeFirst())

        case Register.receiveStatus:
            // RSR reports overrun, break, parity and framing errors. None are modelled.
            return UInt64(receiveStatus)

        case Register.flag:
            var flags: UInt32 = Flag.transmitFIFOEmpty
            if receiveFIFO.isEmpty {
                flags |= Flag.receiveFIFOEmpty
            }
            if receiveFIFO.count >= Self.receiveFIFOCapacity {
                flags |= Flag.receiveFIFOFull
            }
            return UInt64(flags)

        case Register.lowPowerCounter:
            return UInt64(lowPowerCounter)

        case Register.integerBaudDivisor:
            return UInt64(integerBaudDivisor)

        case Register.fractionalBaudDivisor:
            return UInt64(fractionalBaudDivisor)

        case Register.lineControl:
            return UInt64(lineControl)

        case Register.control:
            return UInt64(control)

        case Register.interruptFIFOLevel:
            return UInt64(interruptFIFOLevel)

        case Register.interruptMaskSet:
            return UInt64(interruptMask)

        case Register.rawInterruptStatus:
            return UInt64(rawInterruptStatusLocked())

        case Register.maskedInterruptStatus:
            return UInt64(rawInterruptStatusLocked() & interruptMask)

        case Register.DMAcontrol:
            return UInt64(DMAcontrol)

        case Register.peripheralID0:
            return 0x11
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

    private func rawInterruptStatusLocked() -> UInt32 {
        var status: UInt32 = 0
        if !receiveFIFO.isEmpty {
            status |= Interrupt.receive
        }
        if transmitInterruptLatched {
            status |= Interrupt.transmit
        }
        return status
    }

    /// Recomputes the level triggered interrupt line. Returns the new state when it
    /// differs from the last reported one, otherwise `nil`.
    private func updateInterruptLineLocked() -> Bool? {
        let active = (rawInterruptStatusLocked() & interruptMask) != 0
        guard active != interruptLineActive else { return nil }
        interruptLineActive = active
        return active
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
