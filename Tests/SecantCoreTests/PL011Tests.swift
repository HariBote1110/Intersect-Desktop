import Foundation
import Testing

@testable import SecantCore

/// Records the callbacks issued by the UART model.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _transmitted: [UInt8] = []
    private var _interruptStates: [Bool] = []

    var transmitted: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return _transmitted
    }

    var interruptStates: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return _interruptStates
    }

    var interruptCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _interruptStates.count
    }

    func recordTransmit(_ byte: UInt8) {
        lock.lock()
        _transmitted.append(byte)
        lock.unlock()
    }

    func recordInterrupt(_ state: Bool) {
        lock.lock()
        _interruptStates.append(state)
        lock.unlock()
    }
}

private struct Harness {
    let uart: PL011
    let recorder: Recorder

    init() {
        let recorder = Recorder()
        self.recorder = recorder
        self.uart = PL011(
            raiseInterrupt: { recorder.recordInterrupt($0) },
            transmit: { recorder.recordTransmit($0) }
        )
    }
}

@Suite("PL011")
struct PL011Tests {
    // MARK: Register offsets

    private enum Reg {
        static let dr: UInt64 = 0x000
        static let rsrEcr: UInt64 = 0x004
        static let fr: UInt64 = 0x018
        static let ilpr: UInt64 = 0x020
        static let ibrd: UInt64 = 0x024
        static let fbrd: UInt64 = 0x028
        static let lcrH: UInt64 = 0x02C
        static let cr: UInt64 = 0x030
        static let ifls: UInt64 = 0x034
        static let imsc: UInt64 = 0x038
        static let ris: UInt64 = 0x03C
        static let mis: UInt64 = 0x040
        static let icr: UInt64 = 0x044
        static let dmacr: UInt64 = 0x048
    }

    private enum Flag {
        static let busy: UInt64 = 1 << 3
        static let receiveFIFOEmpty: UInt64 = 1 << 4
        static let transmitFIFOFull: UInt64 = 1 << 5
        static let receiveFIFOFull: UInt64 = 1 << 6
        static let transmitFIFOEmpty: UInt64 = 1 << 7
    }

    private enum Interrupt {
        static let receive: UInt64 = 1 << 4
        static let transmit: UInt64 = 1 << 5
    }

    // MARK: Transmission

    @Test("Writing DR transmits one byte per write")
    func transmitSingleByte() {
        let harness = Harness()
        harness.uart.write(offset: Reg.dr, size: 4, value: 0x48)
        #expect(harness.recorder.transmitted == [0x48])
    }

    @Test("Writing DR transmits every byte in order")
    func transmitSequence() {
        let harness = Harness()
        for byte in [UInt8]("Hello\n".utf8) {
            harness.uart.write(offset: Reg.dr, size: 4, value: UInt64(byte))
        }
        #expect(harness.recorder.transmitted == Array("Hello\n".utf8))
    }

    @Test("Writing DR with a byte-sized access transmits the low byte")
    func transmitByteSizedAccess() {
        let harness = Harness()
        harness.uart.write(offset: Reg.dr, size: 1, value: 0x1_0141)
        #expect(harness.recorder.transmitted == [0x41])
    }

    @Test("FLAG reports an always-empty transmit FIFO and a clear busy bit")
    func flagTransmitAlwaysReady() {
        let harness = Harness()
        let flags = harness.uart.read(offset: Reg.fr, size: 4)
        #expect(flags & Flag.transmitFIFOEmpty != 0)
        #expect(flags & Flag.transmitFIFOFull == 0)
        #expect(flags & Flag.busy == 0)

        harness.uart.write(offset: Reg.dr, size: 4, value: 0x41)
        let afterWrite = harness.uart.read(offset: Reg.fr, size: 4)
        #expect(afterWrite & Flag.transmitFIFOEmpty != 0)
        #expect(afterWrite & Flag.transmitFIFOFull == 0)
        #expect(afterWrite & Flag.busy == 0)
    }

    // MARK: Reception

    @Test("RXFE is set while the receive FIFO is empty")
    func receiveFIFOEmptyFlag() {
        let harness = Harness()
        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOEmpty != 0)

        harness.uart.receive(0x41)
        let afterReceive = harness.uart.read(offset: Reg.fr, size: 4)
        #expect(afterReceive & Flag.receiveFIFOEmpty == 0)
        #expect(afterReceive & Flag.receiveFIFOFull == 0)

        _ = harness.uart.read(offset: Reg.dr, size: 4)
        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOEmpty != 0)
    }

    @Test("Reading DR returns received bytes in order")
    func receiveThenRead() {
        let harness = Harness()
        harness.uart.receive(0x41)
        harness.uart.receive(0x42)
        harness.uart.receive(0x43)

        #expect(harness.uart.read(offset: Reg.dr, size: 4) == 0x41)
        #expect(harness.uart.read(offset: Reg.dr, size: 4) == 0x42)
        #expect(harness.uart.read(offset: Reg.dr, size: 4) == 0x43)
    }

    @Test("Reading DR from an empty receive FIFO returns zero")
    func readEmptyDataRegister() {
        let harness = Harness()
        #expect(harness.uart.read(offset: Reg.dr, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.dr, size: 1) == 0)
    }

    @Test("The receive FIFO holds 32 bytes and discards the overflow")
    func receiveFIFOCapacity() {
        let harness = Harness()
        for index in 0..<40 {
            harness.uart.receive(UInt8(index))
        }

        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOFull != 0)

        // The surplus bytes were discarded, so the FIFO holds exactly 32 bytes.
        let received = (0..<32).map { _ in UInt8(harness.uart.read(offset: Reg.dr, size: 4)) }
        #expect(received == (0..<32).map { UInt8($0) })
        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOEmpty != 0)
    }

    // MARK: Identification registers

    @Test("Identification registers report the PrimeCell and peripheral IDs")
    func identificationRegisters() {
        let harness = Harness()
        #expect(harness.uart.read(offset: 0xFE0, size: 4) == 0x11)
        #expect(harness.uart.read(offset: 0xFE4, size: 4) == 0x10)
        #expect(harness.uart.read(offset: 0xFE8, size: 4) == 0x14)
        #expect(harness.uart.read(offset: 0xFEC, size: 4) == 0x00)
        #expect(harness.uart.read(offset: 0xFF0, size: 4) == 0x0D)
        #expect(harness.uart.read(offset: 0xFF4, size: 4) == 0xF0)
        #expect(harness.uart.read(offset: 0xFF8, size: 4) == 0x05)
        #expect(harness.uart.read(offset: 0xFFC, size: 4) == 0xB1)
    }

    // MARK: Programmed registers

    @Test("Programmed registers read back their last written value")
    func programmedRegistersReadBack() {
        let harness = Harness()
        harness.uart.write(offset: Reg.ilpr, size: 4, value: 0x12)
        harness.uart.write(offset: Reg.ibrd, size: 4, value: 0x1B4)
        harness.uart.write(offset: Reg.fbrd, size: 4, value: 0x06)
        harness.uart.write(offset: Reg.lcrH, size: 4, value: 0x70)
        harness.uart.write(offset: Reg.cr, size: 4, value: 0x301)
        harness.uart.write(offset: Reg.ifls, size: 4, value: 0x12)
        harness.uart.write(offset: Reg.dmacr, size: 4, value: 0x03)

        #expect(harness.uart.read(offset: Reg.ilpr, size: 4) == 0x12)
        #expect(harness.uart.read(offset: Reg.ibrd, size: 4) == 0x1B4)
        #expect(harness.uart.read(offset: Reg.fbrd, size: 4) == 0x06)
        #expect(harness.uart.read(offset: Reg.lcrH, size: 4) == 0x70)
        #expect(harness.uart.read(offset: Reg.cr, size: 4) == 0x301)
        #expect(harness.uart.read(offset: Reg.ifls, size: 4) == 0x12)
        #expect(harness.uart.read(offset: Reg.dmacr, size: 4) == 0x03)
    }

    @Test("RSR reads zero and a write to ECR does not disturb the registers")
    func receiveStatusRegister() {
        let harness = Harness()
        #expect(harness.uart.read(offset: Reg.rsrEcr, size: 4) == 0)
        harness.uart.write(offset: Reg.rsrEcr, size: 4, value: 0x0F)
        #expect(harness.uart.read(offset: Reg.rsrEcr, size: 4) == 0)
    }

    @Test("Unknown offsets read as zero and ignore writes")
    func unknownOffsets() {
        let harness = Harness()
        #expect(harness.uart.read(offset: 0x010, size: 4) == 0)
        #expect(harness.uart.read(offset: 0xFC0, size: 4) == 0)

        harness.uart.write(offset: 0x010, size: 4, value: 0xFFFF_FFFF)
        #expect(harness.uart.read(offset: 0x010, size: 4) == 0)
        #expect(harness.recorder.transmitted.isEmpty)
    }

    // MARK: Interrupts

    @Test("The interrupt line stays low while every source is masked")
    func interruptMaskedByDefault() {
        let harness = Harness()
        harness.uart.receive(0x41)
        harness.uart.write(offset: Reg.dr, size: 4, value: 0x42)

        #expect(harness.uart.read(offset: Reg.mis, size: 4) == 0)
        #expect(harness.recorder.interruptCallCount == 0)
    }

    @Test("TXIS is reported in RIS and sent through MIS when unmasked")
    func transmitInterruptStatus() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)

        #expect(harness.uart.read(offset: Reg.ris, size: 4) == Interrupt.transmit)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true])
    }

    @Test("ICR clears the transmit interrupt and the next DR write asserts it again")
    func transmitInterruptClearAndRearm() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true])

        harness.uart.write(offset: Reg.icr, size: 4, value: Interrupt.transmit)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == 0)
        #expect(harness.recorder.interruptStates == [true, false])

        harness.uart.write(offset: Reg.dr, size: 4, value: 0x41)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) == Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true, false, true])
    }

    @Test("RXIS follows the receive FIFO and is cleared by draining it")
    func receiveInterruptFollowsFIFO() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.receive)

        harness.uart.receive(0x41)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) & Interrupt.receive != 0)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == Interrupt.receive)
        #expect(harness.recorder.interruptStates == [true])

        // Two bytes queued: the FIFO is still non-empty after the first read.
        harness.uart.receive(0x42)
        _ = harness.uart.read(offset: Reg.dr, size: 4)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) & Interrupt.receive != 0)
        #expect(harness.recorder.interruptStates == [true])

        _ = harness.uart.read(offset: Reg.dr, size: 4)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) & Interrupt.receive == 0)
        #expect(harness.recorder.interruptStates == [true, false])
    }

    @Test("ICR does not clear a pending receive interrupt while data remains")
    func receiveInterruptIgnoresClear() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.receive)
        harness.uart.receive(0x41)

        harness.uart.write(offset: Reg.icr, size: 4, value: Interrupt.receive)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) & Interrupt.receive != 0)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == Interrupt.receive)
        #expect(harness.recorder.interruptStates == [true])
    }

    @Test("The interrupt callback fires only when the line state changes")
    func interruptOnlyOnLineChange() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true])

        // Rewriting the same mask must not raise the line again.
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true])

        // Adding the receive source while TXIS is set changes nothing on the line.
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit | Interrupt.receive)
        #expect(harness.recorder.interruptStates == [true])

        // Receiving data keeps the line high.
        harness.uart.receive(0x41)
        #expect(harness.recorder.interruptStates == [true])

        // Masking every source drops the line once.
        harness.uart.write(offset: Reg.imsc, size: 4, value: 0)
        #expect(harness.recorder.interruptStates == [true, false])

        harness.uart.write(offset: Reg.imsc, size: 4, value: 0)
        #expect(harness.recorder.interruptStates == [true, false])
    }

    @Test("Unmasking a pending source raises the line and masking it lowers the line")
    func interruptLineFollowsMask() {
        let harness = Harness()

        // Data is queued while the source is masked: RIS is set but the line is low.
        harness.uart.receive(0x41)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) & Interrupt.receive != 0)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == 0)
        #expect(harness.recorder.interruptStates.isEmpty)

        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.receive)
        #expect(harness.recorder.interruptStates == [true])

        harness.uart.write(offset: Reg.imsc, size: 4, value: 0)
        #expect(harness.recorder.interruptStates == [true, false])
    }

    // MARK: - Warm reset (V4e)

    @Test("Reset empties the receive FIFO")
    func resetDrainsReceiveFIFO() {
        let harness = Harness()
        harness.uart.receive(0x41)
        harness.uart.receive(0x42)
        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOEmpty == 0)

        harness.uart.reset()

        #expect(harness.uart.read(offset: Reg.fr, size: 4) & Flag.receiveFIFOEmpty != 0)
        // The drained bytes are gone: the next read of DR reports nothing.
        #expect(harness.uart.read(offset: Reg.dr, size: 4) == 0)
    }

    @Test("Reset returns every programmed register to its power-on value")
    func resetZeroesProgrammedRegisters() {
        let harness = Harness()
        harness.uart.write(offset: Reg.ilpr, size: 4, value: 0x12)
        harness.uart.write(offset: Reg.ibrd, size: 4, value: 0x1B4)
        harness.uart.write(offset: Reg.fbrd, size: 4, value: 0x06)
        harness.uart.write(offset: Reg.lcrH, size: 4, value: 0x70)
        harness.uart.write(offset: Reg.cr, size: 4, value: 0x301)
        harness.uart.write(offset: Reg.ifls, size: 4, value: 0x12)
        harness.uart.write(offset: Reg.dmacr, size: 4, value: 0x03)
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)

        harness.uart.reset()

        #expect(harness.uart.read(offset: Reg.ilpr, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.ibrd, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.fbrd, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.lcrH, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.cr, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.ifls, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.dmacr, size: 4) == 0)
        // IMSC = 0 is part of the design note's unit test list.
        #expect(harness.uart.read(offset: Reg.imsc, size: 4) == 0)
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == 0)
    }

    @Test("Reset relatches the transmit interrupt so RIS reports the idle TXIS again")
    func resetRelatchesTransmitInterrupt() {
        let harness = Harness()
        harness.uart.write(offset: Reg.icr, size: 4, value: Interrupt.transmit)
        #expect(harness.uart.read(offset: Reg.ris, size: 4) == 0)

        harness.uart.reset()

        #expect(harness.uart.read(offset: Reg.ris, size: 4) == Interrupt.transmit)
    }

    @Test("Reset deasserts a raised interrupt line through the existing callback")
    func resetDeassertsInterrupt() {
        let harness = Harness()
        harness.uart.write(offset: Reg.imsc, size: 4, value: Interrupt.transmit)
        #expect(harness.recorder.interruptStates == [true])

        harness.uart.reset()

        #expect(harness.recorder.interruptStates == [true, false])
        #expect(harness.uart.read(offset: Reg.mis, size: 4) == 0)
    }

    @Test("Reset leaves a line that was already low alone")
    func resetWithLowLineReportsNothing() {
        let harness = Harness()
        harness.uart.receive(0x41)

        harness.uart.reset()

        #expect(harness.recorder.interruptStates.isEmpty)
        #expect(harness.recorder.transmitted.isEmpty)
    }

    @Test("After reset the UART transmits again")
    func resetKeepsTransmissionWorking() {
        let harness = Harness()
        harness.uart.write(offset: Reg.cr, size: 4, value: 0x301)
        harness.uart.reset()

        harness.uart.write(offset: Reg.dr, size: 4, value: 0x48)
        #expect(harness.recorder.transmitted == [0x48])
    }
}
