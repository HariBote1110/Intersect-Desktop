import Foundation
import Testing

@testable import SecantCore

/// Guest RAM for the ring tests: one anonymous allocation, released with the
/// fixture.
private final class GuestRAM {
    let base: UInt64 = 0x4000_0000
    let size = 0x10_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init() {
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        allocated.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        pointer = allocated
        memory = GuestMemory(base: base, pointer: allocated, size: size)
    }

    deinit {
        pointer.deallocate()
    }

    func address(_ offset: Int) -> UInt64 {
        base + UInt64(offset)
    }

    func writeBytes(_ bytes: [UInt8], at offset: Int) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { source in
            pointer.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    func writeTRB(_ trb: XHCITRB, at offset: Int) {
        writeBytes(trb.bytes, at: offset)
    }

    func readBytes(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }

    func readTRB(at offset: Int) -> XHCITRB {
        XHCITRB(bytes: readBytes(at: offset, count: 16))
    }
}

@Suite("xHCI ring encoding")
struct XHCIRingTests {
    @Test("TRB fields round-trip through the guest byte layout")
    func trbFieldRoundTrip() {
        var trb = XHCITRB.normal(buffer: 0x0000_0000_4242_1000, length: 13)
        trb.cycle = true
        trb.chain = true
        trb.interruptOnCompletion = true
        trb.interruptOnShortPacket = true
        trb.type = XHCITRBType.dataStage
        trb.directionIn = true

        let decoded = XHCITRB(bytes: trb.bytes)

        #expect(decoded.parameter == 0x0000_0000_4242_1000)
        #expect(decoded.transferLength == 13)
        #expect(decoded.cycle)
        #expect(decoded.chain)
        #expect(decoded.interruptOnCompletion)
        #expect(decoded.interruptOnShortPacket)
        #expect(decoded.directionIn)
        #expect(decoded.type == XHCITRBType.dataStage)
    }

    @Test("A transfer TRB length is 17 bits and TD Size sits above it")
    func transferLengthIsSeventeenBits() {
        // The word Windows wrote in the failing log: a 4 KiB TRB that is the
        // first of a chained descriptor, so TD Size saturates at 31. Decoding
        // the length with a 24 bit mask turned this into 4067328 bytes and made
        // the controller believe the whole READ belonged to one 4 KiB buffer.
        var trb = XHCITRB(parameter: 0x1_05EC_1000, status: 0x003E_1000, control: 0)
        trb.type = XHCITRBType.normal
        #expect(trb.transferLength == 4096)

        // The largest length the field can express, with TD Size 0.
        var widest = XHCITRB(parameter: 0, status: 0x0001_FFFF, control: 0)
        widest.type = XHCITRBType.normal
        #expect(widest.transferLength == 0x1_FFFF)
    }

    @Test("TRB type occupies control bits 15:10")
    func trbTypeBits() {
        var trb = XHCITRB()
        trb.type = XHCITRBType.enableSlot
        // Bit layout: type 9 lives at bit 10, so the low byte of the control
        // dword's byte 1 is 0x24.
        #expect(trb.bytes[13] == 0x24)
        #expect(trb.control & 0xFC00 == UInt32(XHCITRBType.enableSlot) << 10)
    }

    @Test("Link TRB carries TC in control bit 1")
    func linkToggleCycleBit() {
        let link = XHCITRB.link(to: 0x4000_2000, toggleCycle: true)
        #expect(link.type == XHCITRBType.link)
        #expect(link.cycle)
        #expect(link.toggleCycle)
        #expect(link.control & 0x2 == 0x2)
    }

    @Test("Transfer Event puts the slot in bits 31:24 and the endpoint in 20:16")
    func transferEventEncoding() {
        let event = XHCITRB.transferEvent(
            slot: 3, endpoint: 4, trbAddress: 0x4000_1234,
            code: XHCICompletionCode.shortPacket, residual: 6
        )
        #expect(event.parameter == 0x4000_1234)
        #expect(event.completionCode == 13)
        #expect(event.transferLength == 6)
        #expect(event.type == 32)
        #expect(event.eventSlotID == 3)
        #expect(event.eventEndpointID == 4)
        #expect(event.control >> 24 == 3)
    }

    @Test("Command Completion Event keeps the slot in control bits 31:24")
    func commandCompletionEncoding() {
        let event = XHCITRB.commandCompletionEvent(
            slot: 5, trbAddress: 0x4000_2200, code: XHCICompletionCode.success
        )
        #expect(event.parameter == 0x4000_2200)
        #expect(event.eventSlotID == 5)
        #expect(event.control >> 24 == 5)
        #expect(event.completionCode == 1)
        #expect(event.type == 33)
    }

    @Test("Port Status Change Event carries the port number in parameter bits 31:24")
    func portStatusChangeEncoding() {
        let event = XHCITRB.portStatusChangeEvent(port: 3)
        #expect(event.portID == 3)
        #expect(event.type == 34)
        #expect(event.completionCode == 1)
    }

    @Test("Setup Stage TRB packs the 8 request bytes into its parameter")
    func setupStagePacking() {
        let setup = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0100,
            index: 0x0409, length: 18
        )
        let trb = XHCITRB.setupStage(setup: setup)
        #expect(trb.type == XHCITRBType.setupStage)
        #expect(trb.immediateData)
        #expect(trb.transferLength == 8)

        var bytes = [UInt8](repeating: 0, count: 8)
        for index in 0..<8 {
            bytes[index] = UInt8(truncatingIfNeeded: trb.parameter >> (8 * UInt64(index)))
        }
        #expect(bytes == [0x80, 0x06, 0x00, 0x01, 0x09, 0x04, 0x12, 0x00])
        #expect(USBSetup(bytes: bytes) == setup)
    }

    // MARK: - Command ring walking

    @Test("Command ring walk stops at a cycle mismatch")
    func commandRingStopsOnCycleMismatch() {
        let ram = GuestRAM()
        var first = XHCITRB(parameter: 0, status: 0, control: 0)
        first.type = XHCITRBType.noOpCommand
        first.cycle = true
        ram.writeTRB(first, at: 0x1000)

        var walker = XHCIRingWalker(address: ram.address(0x1000), cycle: true)
        let stepped = walker.step(memory: ram.memory)
        #expect(stepped != nil)
        #expect(walker.address == ram.address(0x1010))
        // The next slot holds a zero TRB whose cycle bit is zero, i.e. still
        // owned by the guest.
        let stuck = walker.step(memory: ram.memory)
        #expect(stuck == nil)
        #expect(walker.address == ram.address(0x1010))
    }

    @Test("Link TRB without TC keeps the cycle state")
    func linkWithoutToggleCycleKeepsCycle() {
        let ram = GuestRAM()
        ram.writeTRB(XHCITRB.link(to: ram.address(0x2000), toggleCycle: false), at: 0x1000)
        var target = XHCITRB()
        target.type = XHCITRBType.noOpCommand
        target.cycle = true
        ram.writeTRB(target, at: 0x2000)

        var walker = XHCIRingWalker(address: ram.address(0x1000), cycle: true)
        #expect(walker.step(memory: ram.memory)?.type == XHCITRBType.link)
        #expect(walker.address == ram.address(0x2000))
        #expect(walker.cycle)
        #expect(walker.step(memory: ram.memory)?.type == XHCITRBType.noOpCommand)
    }

    @Test("Link TRB with TC inverts the cached cycle state exactly once")
    func linkWithToggleCycleFlipsCycle() {
        let ram = GuestRAM()
        ram.writeTRB(XHCITRB.link(to: ram.address(0x2000), toggleCycle: true), at: 0x1000)
        var target = XHCITRB()
        target.type = XHCITRBType.noOpCommand
        target.cycle = false
        ram.writeTRB(target, at: 0x2000)

        var walker = XHCIRingWalker(address: ram.address(0x1000), cycle: true)
        #expect(walker.step(memory: ram.memory)?.type == XHCITRBType.link)
        #expect(walker.cycle == false)
        // The target TRB has cycle 0, which now matches.
        #expect(walker.step(memory: ram.memory)?.type == XHCITRBType.noOpCommand)
    }

    @Test("Transfer ring walk crosses two chained Normal TRBs and a Link")
    func transferRingWalk() {
        let ram = GuestRAM()
        var first = XHCITRB.normal(buffer: ram.address(0x4000), length: 512, chain: true)
        first.cycle = true
        var second = XHCITRB.normal(buffer: ram.address(0x4200), length: 512)
        second.cycle = true
        ram.writeTRB(first, at: 0x1000)
        ram.writeTRB(second, at: 0x1010)
        ram.writeTRB(XHCITRB.link(to: ram.address(0x1000), toggleCycle: true), at: 0x1020)

        var walker = XHCIRingWalker(address: ram.address(0x1000), cycle: true)
        let one = walker.step(memory: ram.memory)
        let two = walker.step(memory: ram.memory)
        let link = walker.step(memory: ram.memory)

        #expect(one?.type == XHCITRBType.normal)
        #expect(one?.chain == true)
        #expect(two?.transferLength == 512)
        #expect(link?.type == XHCITRBType.link)
        #expect(walker.address == ram.address(0x1000))
        #expect(walker.cycle == false)
    }

    @Test("A ring address outside guest RAM yields no TRB")
    func outOfRangeRingAddress() {
        let ram = GuestRAM()
        var walker = XHCIRingWalker(address: 0x0000_0000_0000_1000, cycle: true)
        let stuck = walker.step(memory: ram.memory)
        #expect(stuck == nil)
    }

    // MARK: - Event ring

    @Test("Event ring wraps from the first segment to the second without a cycle flip")
    func eventRingSegmentWrap() {
        let ram = GuestRAM()
        let ring = XHCIEventRing(segments: [
            .init(base: ram.address(0x1000), size: 2),
            .init(base: ram.address(0x2000), size: 4),
        ])
        var writer = ring

        let firstWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 1), memory: ram.memory)
        #expect(firstWritten)
        let secondWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 2), memory: ram.memory)
        #expect(secondWritten)
        // Third event goes to the second segment, cycle stays 1.
        let thirdWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 3), memory: ram.memory)
        #expect(thirdWritten)

        #expect(ram.readTRB(at: 0x1000).portID == 1)
        #expect(ram.readTRB(at: 0x1010).portID == 2)
        let third = ram.readTRB(at: 0x2000)
        #expect(third.portID == 3)
        #expect(third.cycle)
        #expect(writer.cycle)
        #expect(writer.segmentIndex == 1)
        #expect(writer.offset == 1)
    }

    @Test("Event ring flips the cycle bit only after the last ERST segment")
    func eventRingCycleToggle() {
        let ram = GuestRAM()
        var writer = XHCIEventRing(segments: [
            .init(base: ram.address(0x1000), size: 2),
            .init(base: ram.address(0x2000), size: 2),
        ])

        // One slot is always kept free (§4.9.4), so three of the four fit.
        for port in 1...3 {
            let written = writer.write(XHCITRB.portStatusChangeEvent(port: UInt8(port)), memory: ram.memory)
            #expect(written)
        }
        #expect(writer.hasSpace == false)
        // The guest consumes the first segment; the writer takes the fourth
        // slot, which wraps the whole table and toggles.
        writer.dequeuePointer = ram.address(0x2000)
        let fourth = writer.write(XHCITRB.portStatusChangeEvent(port: 4), memory: ram.memory)
        #expect(fourth)
        #expect(writer.cycle == false)
        #expect(writer.segmentIndex == 0)
        #expect(writer.offset == 0)
        // Two events are still unread (the tail of the second segment), so the
        // ring is full only once the next slot reaches the dequeue pointer
        // again.
        #expect(writer.outstanding == 2)
        #expect(writer.hasSpace)

        writer.dequeuePointer = ram.address(0x2000)
        let fifth = writer.write(XHCITRB.portStatusChangeEvent(port: 1), memory: ram.memory)
        #expect(fifth)
        let recycled = ram.readTRB(at: 0x1000)
        #expect(recycled.portID == 1)
        #expect(recycled.cycle == false)
        #expect(ram.readTRB(at: 0x2000).cycle)
    }

    @Test("A full event ring stalls and keeps the queue until ERDP advances")
    func eventRingFullThenDrain() {
        let ram = GuestRAM()
        var writer = XHCIEventRing(
            segments: [.init(base: ram.address(0x1000), size: 2)],
            dequeuePointer: ram.address(0x1000)
        )

        let firstWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 1), memory: ram.memory)
        #expect(firstWritten)
        // Two slots, one kept free: the second write is refused until ERDP moves.
        let secondWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 2), memory: ram.memory)
        #expect(secondWritten == false)
        #expect(writer.hasSpace == false)
        let refused = writer.write(XHCITRB.portStatusChangeEvent(port: 3), memory: ram.memory)
        #expect(refused == false)

        // The guest consumed the event it had; the next slot is free.
        writer.dequeuePointer = ram.address(0x1010)
        #expect(writer.hasSpace)
        let thirdWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 3), memory: ram.memory)
        #expect(thirdWritten)
        #expect(ram.readTRB(at: 0x1010).portID == 3)
    }

    @Test("Space is measured from ERDP, not reset by every ERDP write")
    func eventRingSpaceFollowsDequeuePointer() {
        let ram = GuestRAM()
        let slots = 8
        var writer = XHCIEventRing(segments: [.init(base: ram.address(0x1000), size: UInt32(slots))])

        let placed = 5
        for port in 1...placed {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(port)), memory: ram.memory
            )
            #expect(written)
        }

        // The guest read two events and published that position: three events
        // are still unread, and one slot is always kept free (§4.9.4).
        let read = 2
        writer.dequeuePointer = ram.address(0x1000 + read * 16)
        let unread = placed - read
        #expect(writer.outstanding == unread)

        let free = slots - 1 - unread
        for port in 1...free {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(0x40 + port)), memory: ram.memory
            )
            #expect(written)
        }
        // The ring is full: enqueue is one slot before dequeue, so there is no
        // room left and the oldest unread event must not be overwritten.
        #expect(writer.hasSpace == false)
        #expect(writer.write(XHCITRB.portStatusChangeEvent(port: 0x7F), memory: ram.memory) == false)
    }

    @Test("A refused write leaves every unread event in guest memory untouched")
    func eventRingRefusalKeepsUnreadEvents() {
        let ram = GuestRAM()
        let slots = 8
        var writer = XHCIEventRing(segments: [.init(base: ram.address(0x1000), size: UInt32(slots))])
        for port in 1...slots - 1 {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(port)), memory: ram.memory
            )
            #expect(written)
        }

        let read = 3
        writer.dequeuePointer = ram.address(0x1000 + read * 16)
        let before = (read..<(slots - 1)).map { ram.readBytes(at: 0x1000 + $0 * 16, count: 16) }
        let unreadAddresses = (read..<(slots - 1)).map { ram.address(0x1000 + $0 * 16) }

        for port in 0..<4 {
            _ = writer.write(XHCITRB.portStatusChangeEvent(port: UInt8(0x50 + port)), memory: ram.memory)
        }

        for (index, address) in unreadAddresses.enumerated() {
            #expect(ram.readBytes(at: Int(address - ram.base), count: 16) == before[index])
        }
    }

    @Test("ERDP at the enqueue position empties the ring again")
    func eventRingDequeueAtEnqueueEmpties() {
        let ram = GuestRAM()
        let slots = 8
        var writer = XHCIEventRing(segments: [.init(base: ram.address(0x1000), size: UInt32(slots))])
        let placed = 5
        for port in 1...placed {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(port)), memory: ram.memory
            )
            #expect(written)
        }

        writer.dequeuePointer = ram.address(0x1000 + placed * 16)
        #expect(writer.outstanding == 0)
        #expect(writer.hasSpace)
        for port in 1...slots - 1 {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(0x60 + port)), memory: ram.memory
            )
            #expect(written)
        }
        #expect(writer.hasSpace == false)
    }

    @Test("Distance is counted across both ERST segments")
    func eventRingDistanceAcrossSegments() {
        let ram = GuestRAM()
        let first = 4
        let second = 4
        var writer = XHCIEventRing(segments: [
            .init(base: ram.address(0x1000), size: UInt32(first)),
            .init(base: ram.address(0x2000), size: UInt32(second)),
        ])
        let placed = first + 2
        for port in 1...placed {
            let written = writer.write(
                XHCITRB.portStatusChangeEvent(port: UInt8(port)), memory: ram.memory
            )
            #expect(written)
        }
        #expect(writer.segmentIndex == 1)
        #expect(writer.offset == 2)

        // ERDP in the second segment, at its first slot: two unread events.
        writer.dequeuePointer = ram.address(0x2000)
        #expect(writer.outstanding == 2)

        // ERDP in the first segment, two slots in: four unread events.
        writer.dequeuePointer = ram.address(0x1000 + 2 * 16)
        #expect(writer.outstanding == placed - 2)
        #expect(writer.hasSpace)
    }

    @Test("An ERDP outside every segment blocks writes instead of overwriting")
    func eventRingDequeueOutsideRingBlocksWrites() {
        let ram = GuestRAM()
        var writer = XHCIEventRing(segments: [.init(base: ram.address(0x1000), size: 8)])
        let firstWritten = writer.write(XHCITRB.portStatusChangeEvent(port: 1), memory: ram.memory)
        #expect(firstWritten)
        let written = ram.readBytes(at: 0x1000, count: 16)

        // ERSTBA was reprogrammed and ERDP is still zero, or the guest wrote a
        // pointer that belongs to no segment: nothing may be placed.
        writer.dequeuePointer = 0
        #expect(writer.hasSpace == false)
        #expect(writer.write(XHCITRB.portStatusChangeEvent(port: 2), memory: ram.memory) == false)
        #expect(ram.readBytes(at: 0x1000, count: 16) == written)
    }

    // MARK: - Contexts

    @Test("Endpoint context encodes DCS, dequeue pointer, packet size and type")
    func endpointContextEncoding() {
        var context = XHCIEndpointContext()
        context.state = .running
        context.kind = .bulkOut
        context.maxPacketSize = 512
        context.errorCount = 3
        context.interval = 0
        context.dequeuePointer = 0x0000_0000_4242_1000
        context.dequeueCycleState = true
        context.averageTRBLength = 3072

        let bytes = context.bytes
        #expect(bytes.count == 32)
        // DW2: DCS bit 0 plus the low 28 bits of the pointer.
        let dw2 = UInt32(bytes[8]) | (UInt32(bytes[9]) << 8)
            | (UInt32(bytes[10]) << 16) | (UInt32(bytes[11]) << 24)
        #expect(dw2 == 0x4242_1001)
        // DW3: bits 63:32.
        let dw3 = UInt32(bytes[12]) | (UInt32(bytes[13]) << 8)
            | (UInt32(bytes[14]) << 16) | (UInt32(bytes[15]) << 24)
        #expect(dw3 == 0x0000_0000)
        // DW1: CErr 3 (bits 2:1), type 2 (bits 5:3), MPS 512 (bits 31:16).
        let dw1 = UInt32(bytes[4]) | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 24)
        #expect((dw1 >> 3) & 0x07 == 0x2)
        #expect((dw1 >> 1) & 0x03 == 3)
        #expect(dw1 >> 16 == 512)

        let decoded = XHCIEndpointContext(bytes: bytes)
        #expect(decoded.dequeuePointer == 0x4242_1000)
        #expect(decoded.dequeueCycleState)
        #expect(decoded.maxPacketSize == 512)
        #expect(decoded.kind == .bulkOut)
        #expect(decoded.state == .running)
    }

    @Test("Slot context encodes device address, port, speed and state")
    func slotContextEncoding() {
        var context = XHCISlotContext(
            speed: .highSpeed, contextEntries: 4, rootHubPortNumber: 2,
            deviceAddress: 3, state: .addressed
        )
        context.interrupterTarget = 0

        let bytes = context.bytes
        #expect(bytes.count == 32)

        let dw0 = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        #expect((dw0 >> 20) & 0x0F == 3)
        #expect(dw0 >> 27 == 4)

        let dw1 = UInt32(bytes[4]) | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 24)
        #expect((dw1 >> 16) & 0xFF == 2)

        let dw3 = UInt32(bytes[12]) | (UInt32(bytes[13]) << 8)
            | (UInt32(bytes[14]) << 16) | (UInt32(bytes[15]) << 24)
        // Device Address is DW3 bits 7:0 (xHCI 1.2 table 6-4); bits 15:8 are
        // reserved and must stay zero.
        #expect(dw3 & 0xFF == 3)
        #expect(dw3 & 0xFF00 == 0)
        #expect(dw3 >> 27 == XHCISlotContext.State.addressed.rawValue)

        let decoded = XHCISlotContext(bytes: bytes)
        #expect(decoded.speed == .highSpeed)
        #expect(decoded.rootHubPortNumber == 2)
        #expect(decoded.deviceAddress == 3)
        #expect(decoded.contextEntries == 4)
        #expect(decoded.state == .addressed)
    }

    @Test("Endpoint type numbers match the specification table")
    func endpointTypeNumbers() {
        #expect(XHCIEndpointContext.Kind(transferType: 2, isIn: false) == .bulkOut)
        #expect(XHCIEndpointContext.Kind(transferType: 2, isIn: true) == .bulkIn)
        #expect(XHCIEndpointContext.Kind(transferType: 3, isIn: true) == .interruptIn)
        #expect(XHCIEndpointContext.Kind(transferType: 3, isIn: false) == .interruptOut)
        #expect(XHCIEndpointContext.Kind.bulkOut.rawValue == 2)
        #expect(XHCIEndpointContext.Kind.bulkIn.rawValue == 6)
        #expect(XHCIEndpointContext.Kind.interruptIn.rawValue == 7)
        #expect(XHCIEndpointContext.Kind.control.rawValue == 4)
    }

    @Test("Completion code numbers follow the xHCI enumeration")
    func completionCodes() {
        #expect(XHCICompletionCode.success == 1)
        #expect(XHCICompletionCode.trbError == 5)
        #expect(XHCICompletionCode.stallError == 6)
        #expect(XHCICompletionCode.noSlotsAvailable == 9)
        #expect(XHCICompletionCode.shortPacket == 13)
        #expect(XHCICompletionCode.eventRingFull == 21)
        #expect(XHCICompletionCode.commandAborted == 25)
        #expect(XHCICompletionCode.stopped == 26)
    }

    // MARK: - A TRB the guest is still writing

    @Test("A TRB the guest is still writing is never decoded from a torn read")
    func tornTRBIsNotConsumed() {
        // The control dword repeats from use to use on a reused ring slot, so it
        // already carries the new cycle bit and the new flags while the body
        // still belongs to the previous transfer. Reading the slot straight
        // through then yields the old buffer pointer with the new length, which
        // is how a 0 pointer (Data Buffer Error) and a stray write into guest
        // RAM appeared in the trace.
        let stale = XHCITRB.normal(buffer: 0x0, length: 2048)
        let fresh = XHCITRB.normal(buffer: 0x4000_2000, length: 512)

        // Byte copies of the two states, and a reader that serves `stale` once
        // and then `fresh` — one field update of a live producer.
        var ram: [UInt8] = stale.bytes
        var reads = 0
        let read: (UInt64) -> [UInt8]? = { _ in
            reads += 1
            defer { ram = fresh.bytes }
            return ram
        }

        let snapshot = XHCITRBSnapshot.read(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(snapshot?.parameter == 0x4000_2000)
        #expect(snapshot?.transferLength == 512)
    }

    @Test("A torn read leaves the TRB queued for the next poll instead of guessing")
    func tornTRBThatNeverSettlesStaysQueued() {
        // A slot the guest rewrites on every read never yields a consistent
        // pair. The walker must not consume it: the next doorbell or poll
        // retries, and the guest eventually finishes publishing.
        var flip = false
        var reads = 0
        let read: (UInt64) -> [UInt8]? = { _ in
            reads += 1
            flip.toggle()
            return flip
                ? XHCITRB.normal(buffer: 0, length: 2048).bytes
                : XHCITRB.normal(buffer: 0x4000_2000, length: 512).bytes
        }

        let snapshot = XHCITRBSnapshot.read(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(snapshot == nil)
        // Two reads per attempt, so every attempt saw a different pair.
        #expect(reads == XHCITRBSnapshot.attempts * 2)
    }

    @Test("A slot that never settles is reported as still being written, not as the guest's")
    func tornReadIsDistinguishedFromGuestOwnership() {
        // A guest that rewrites the slot on every read never yields a matching
        // pair. That is a slot the controller must come back to on its own; it
        // is not a TRB the guest has kept, which is what an idle ring looks
        // like. The two must be distinguishable so the caller can reserve a
        // re-read only in the first case.
        var flip = false
        let read: (UInt64) -> [UInt8]? = { _ in
            flip.toggle()
            return flip
                ? XHCITRB.normal(buffer: 0, length: 2048).bytes
                : XHCITRB.normal(buffer: 0x4000_2000, length: 512).bytes
        }

        let outcome = XHCITRBSnapshot.readOutcome(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(outcome == .torn)
    }

    @Test("A slot whose cycle bit still belongs to the guest is reported as the guest's")
    func unownedReadIsReportedAsTheGuest() {
        var reads = 0
        let read: (UInt64) -> [UInt8]? = { _ in
            reads += 1
            var trb = XHCITRB.normal(buffer: 0x4000_2000, length: 512)
            trb.cycle = false
            return trb.bytes
        }

        let outcome = XHCITRBSnapshot.readOutcome(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(outcome == .guest)
        #expect(reads == 1)
    }

    @Test("A settled slot is reported as the TRB the controller owns")
    func settledReadIsReportedAsReady() {
        let trb = XHCITRB.normal(buffer: 0x4000_2000, length: 512)
        let read: (UInt64) -> [UInt8]? = { _ in trb.bytes }

        let outcome = XHCITRBSnapshot.readOutcome(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(outcome == .ready(trb))
    }

    @Test("A TRB the guest has not handed over is not torn and costs one read")
    func unownedTRBStopsAtTheCycleBit() {
        // The cycle bit is the ownership token: a slot that still belongs to
        // the guest must not be retried, or an idle ring would spin.
        var reads = 0
        let read: (UInt64) -> [UInt8]? = { _ in
            reads += 1
            var trb = XHCITRB.normal(buffer: 0x4000_2000, length: 512)
            trb.cycle = false
            return trb.bytes
        }

        let snapshot = XHCITRBSnapshot.read(
            address: 0x4000_1000, expectedCycle: true, read: read, pause: {}
        )

        #expect(snapshot == nil)
        #expect(reads == 1)
    }

    @Test("Consuming a TRB does not re-read the slot the guest may be refilling")
    func consumeUsesTheSnapshotInHand() {
        // `step` reads and consumes in one go, which is right when nothing was
        // acted upon yet. Once a transfer has run, a second read that fails
        // would leave the walker on the TRB whose data has already moved, and
        // the next doorbell would repeat the transfer into the guest's buffer.
        let ram = GuestRAM()
        let first = XHCITRB.normal(buffer: ram.address(0x2000), length: 512)
        let second = XHCITRB.normal(buffer: ram.address(0x2400), length: 512)
        ram.writeTRB(first, at: 0x1000)
        ram.writeTRB(second, at: 0x1010)

        var walker = XHCIRingWalker(address: ram.address(0x1000), cycle: true)
        let taken = walker.peek(memory: ram.memory)
        #expect(taken == first)

        // The guest starts refilling the slot the walker has just read.
        ram.writeTRB(XHCITRB.normal(buffer: 0, length: 2048), at: 0x1000)

        // Consuming the TRB in hand advances regardless of the slot's contents.
        walker.consume(taken!)

        #expect(walker.address == ram.address(0x1010))
        #expect(walker.peek(memory: ram.memory) == second)
    }
}
