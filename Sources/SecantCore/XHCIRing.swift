import Foundation

// The ring side of the xHCI host controller: TRB encoding, the guest produced
// command and transfer ring walker (with Link TRB and Toggle Cycle handling),
// the controller produced event ring (ERST segments and event cycle state) and
// the two 32 byte contexts that live in guest RAM.
//
// Everything here is a plain value type so it can be exercised without a
// controller; the controller owns the locking and the guest memory access.

/// TRB type numbers (xHCI 1.2 table 6-91, "TRB Type" field, control bits 15:10).
public enum XHCITRBType {
    public static let normal: UInt8 = 1
    public static let setupStage: UInt8 = 2
    public static let dataStage: UInt8 = 3
    public static let statusStage: UInt8 = 4
    public static let isochronous: UInt8 = 5
    public static let link: UInt8 = 6
    public static let eventData: UInt8 = 7
    public static let noOpTransfer: UInt8 = 8

    public static let enableSlot: UInt8 = 9
    public static let disableSlot: UInt8 = 10
    public static let addressDevice: UInt8 = 11
    public static let configureEndpoint: UInt8 = 12
    public static let evaluateContext: UInt8 = 13
    public static let resetEndpoint: UInt8 = 14
    public static let stopEndpoint: UInt8 = 15
    public static let setTRDequeuePointer: UInt8 = 16
    public static let resetDevice: UInt8 = 17
    public static let noOpCommand: UInt8 = 23

    public static let transferEvent: UInt8 = 32
    public static let commandCompletionEvent: UInt8 = 33
    public static let portStatusChangeEvent: UInt8 = 34
}

/// Completion codes (xHCI 1.2 table 6-90). The numbers follow the
/// specification's enumeration order; the research note's "Event Ring Full = 20"
/// and "Stopped = 25" were off by one and are corrected here.
public enum XHCICompletionCode {
    public static let success: UInt8 = 1
    public static let dataBufferError: UInt8 = 2
    public static let babbleDetected: UInt8 = 3
    public static let usbTransactionError: UInt8 = 4
    public static let trbError: UInt8 = 5
    public static let stallError: UInt8 = 6
    public static let resourceError: UInt8 = 7
    public static let noSlotsAvailable: UInt8 = 9
    public static let slotNotEnabled: UInt8 = 11
    public static let endpointNotEnabled: UInt8 = 12
    public static let shortPacket: UInt8 = 13
    public static let contextStateError: UInt8 = 19
    /// The event ring had no space. The controller keeps the events it could
    /// not place in an internal queue and reports this once the guest has made
    /// room again (see `XHCIController.flushEventsLocked`).
    public static let eventRingFull: UInt8 = 21
    public static let commandAborted: UInt8 = 25
    public static let stopped: UInt8 = 26
    public static let stoppedLengthInvalid: UInt8 = 27
}

/// One 16 byte Transfer Request Block (xHCI 1.2 §6.4.4, table 6-91).
///
/// `parameter`, `status` and `control` are the three dwords exactly as they
/// appear in guest memory; the accessors below only name the fields the
/// controller uses, so a guest written ring decodes without any copying.
///
/// Control dword bit positions (the design note's table was shifted by three;
/// this follows the specification and QEMU's `xhci_trb` encoding):
/// bit 0 cycle, bit 1 ENT / Link TC, bit 2 ISP, bit 3 NS, bit 4 CH, bit 5 IOC,
/// bit 6 IDT, bit 9 BEI, bits 15:10 type. The Data/Status Stage DIR bit is
/// bit 16 of the control dword.
public struct XHCITRB: Equatable, Sendable {
    /// Dword 0: buffer pointer, setup packet, ring base (Link) or event payload.
    public var parameter: UInt64
    /// Dword 1: transfer length / event status.
    public var status: UInt32
    /// Dword 2: type, flags, cycle bit and the event slot/endpoint fields.
    public var control: UInt32

    public init(parameter: UInt64 = 0, status: UInt32 = 0, control: UInt32 = 0) {
        self.parameter = parameter
        self.status = status
        self.control = control
    }

    /// Decodes 16 little endian bytes. A shorter slice decodes as far as it goes
    /// (the controller only calls this after a bounds check, so this is a
    /// convenience for tests rather than an error path).
    public init(bytes: [UInt8]) {
        var parameter: UInt64 = 0
        for index in 0..<8 where index < bytes.count {
            parameter |= UInt64(bytes[index]) << (8 * UInt64(index))
        }
        var status: UInt32 = 0
        for index in 8..<12 where index < bytes.count {
            status |= UInt32(bytes[index]) << (8 * UInt32(index - 8))
        }
        var control: UInt32 = 0
        for index in 12..<16 where index < bytes.count {
            control |= UInt32(bytes[index]) << (8 * UInt32(index - 12))
        }
        self.parameter = parameter
        self.status = status
        self.control = control
    }

    /// The 16 little endian bytes a guest would see.
    public var bytes: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 {
            bytes[index] = UInt8(truncatingIfNeeded: parameter >> (8 * UInt64(index)))
        }
        for index in 0..<4 {
            bytes[8 + index] = UInt8(truncatingIfNeeded: status >> (8 * UInt32(index)))
            bytes[12 + index] = UInt8(truncatingIfNeeded: control >> (8 * UInt32(index)))
        }
        return bytes
    }

    // MARK: - Control dword flags

    /// Cycle bit: the owner token of every ring.
    public var cycle: Bool {
        get { Self.bit(control, 0) }
        set { Self.setBit(&control, 0, newValue) }
    }

    /// ENT (transfer TRBs) / Toggle Cycle (Link TRBs).
    public var toggleCycle: Bool {
        get { Self.bit(control, 1) }
        set { Self.setBit(&control, 1, newValue) }
    }

    /// Interrupt on Short Packet.
    public var interruptOnShortPacket: Bool {
        get { Self.bit(control, 2) }
        set { Self.setBit(&control, 2, newValue) }
    }

    /// Event Data flag of a Transfer Event (xHCI 1.2 table 6-91), control bit 2.
    /// It shares its position with the ISP bit of a transfer TRB; a TRB is
    /// either a report or an event, never both.
    public var isEventData: Bool {
        get { Self.bit(control, 2) }
        set { Self.setBit(&control, 2, newValue) }
    }

    /// No Snoop.
    public var noSnoop: Bool {
        get { Self.bit(control, 3) }
        set { Self.setBit(&control, 3, newValue) }
    }

    /// Chain.
    public var chain: Bool {
        get { Self.bit(control, 4) }
        set { Self.setBit(&control, 4, newValue) }
    }

    /// Interrupt on Completion.
    public var interruptOnCompletion: Bool {
        get { Self.bit(control, 5) }
        set { Self.setBit(&control, 5, newValue) }
    }

    /// Immediate Data (IDT).
    public var immediateData: Bool {
        get { Self.bit(control, 6) }
        set { Self.setBit(&control, 6, newValue) }
    }

    /// The OUT payload of a Normal or Data Stage TRB with IDT set (xHCI 1.2
    /// §6.4.1.2.2). The parameter is the data itself, little-endian from bit 0,
    /// and Transfer Length says how many of its 8 bytes are valid. Without IDT
    /// the parameter is a buffer address, so callers read guest memory instead.
    public var immediateBytes: [UInt8] {
        let count = min(Int(transferLength), 8)
        return (0..<count).map { UInt8(truncatingIfNeeded: parameter >> (8 * UInt64($0))) }
    }

    /// Block Event Interrupt (BEI), accepted and ignored.
    public var blockEventInterrupt: Bool {
        get { Self.bit(control, 9) }
        set { Self.setBit(&control, 9, newValue) }
    }

    /// TRB type, bits 15:10.
    public var type: UInt8 {
        get { UInt8(truncatingIfNeeded: (control >> 10) & 0x3F) }
        set { control = (control & ~(UInt32(0x3F) << 10)) | (UInt32(newValue & 0x3F) << 10) }
    }

    /// Data Stage / Status Stage direction; 1 = IN (device to host).
    public var directionIn: Bool {
        get { Self.bit(control, 16) }
        set { Self.setBit(&control, 16, newValue) }
    }

    /// Slot ID of a Transfer Event, control bits 31:24.
    public var eventSlotID: UInt8 {
        get { UInt8(truncatingIfNeeded: control >> 24) }
        set { control = (control & 0x00FF_FFFF) | (UInt32(newValue) << 24) }
    }

    /// Endpoint ID of a Transfer Event, control bits 20:16.
    public var eventEndpointID: UInt8 {
        get { UInt8(truncatingIfNeeded: (control >> 16) & 0x1F) }
        set { control = (control & ~(UInt32(0x1F) << 16)) | (UInt32(newValue & 0x1F) << 16) }
    }

    /// Slot ID named by a command TRB. It shares the control dword position
    /// with the Transfer/Command Completion Event's slot ID (bits 31:24), which
    /// is how the completion event inherits it.
    public var commandSlotID: UInt8 {
        get { eventSlotID }
        set { eventSlotID = newValue }
    }

    /// Endpoint ID named by a command TRB, control bits 20:16.
    public var commandEndpointID: UInt8 {
        get { eventEndpointID }
        set { eventEndpointID = newValue }
    }

    /// Port ID of a Port Status Change Event, parameter bits 31:24.
    public var portID: UInt8 {
        get { UInt8(truncatingIfNeeded: parameter >> 24) }
        set { parameter = (parameter & 0xFFFF_FFFF_00FF_FFFF) | (UInt64(newValue) << 24) }
    }

    // MARK: - Status dword

    /// Transfer length in bytes of a Transfer TRB: status bits 16:0 (xHCI 1.2
    /// table 6-91). Truncated TRBs put the already-transferred count here
    /// instead, which is why the field is only 17 bits wide.
    ///
    /// Do not read this from a Transfer Event: its status dword has no TD Size
    /// field and the residual spans bits 23:0, so `eventResidual` is the
    /// accessor there. A 24 bit mask used to be shared by both, which turned a
    /// 4 KiB TRB carrying TD Size 31 (`0x003E1000`) into 4,067,328 bytes and
    /// made Windows' large reads report a short transfer.
    public var transferLength: UInt32 {
        get { status & 0x0001_FFFF }
        set { status = (status & ~UInt32(0x0001_FFFF)) | (newValue & 0x0001_FFFF) }
    }

    /// TD Size (status bits 21:17): the number of 512-byte packets still to
    /// come in this Transfer Descriptor after this TRB, saturating at 31. The
    /// controller does not need it — it walks the chain itself — but it must
    /// stay out of `transferLength`.
    public var tdSize: UInt8 {
        get { UInt8(truncatingIfNeeded: (status >> 17) & 0x1F) }
        set { status = (status & ~(UInt32(0x1F) << 17)) | (UInt32(newValue & 0x1F) << 17) }
    }

    /// Residual length (or EDTLA) carried by a Transfer Event: status bits
    /// 23:0, with no TD Size above it.
    public var eventResidual: UInt32 {
        get { status & 0x00FF_FFFF }
        set { status = (status & 0xFF00_0000) | (newValue & 0x00FF_FFFF) }
    }

    /// Completion code (status bits 31:24).
    public var completionCode: UInt8 {
        get { UInt8(truncatingIfNeeded: status >> 24) }
        set { status = (status & 0x00FF_FFFF) | (UInt32(newValue) << 24) }
    }

    /// Setup Stage transfer type (control bits 17:16): 0 no data stage,
    /// 2 OUT, 3 IN. It shares bit 16 with `directionIn`, which is the same
    /// value for a data stage and unused otherwise.
    public var setupTransferType: UInt8 {
        get { UInt8(truncatingIfNeeded: (control >> 16) & 0x3) }
        set { control = (control & ~(UInt32(0x3) << 16)) | (UInt32(newValue & 0x3) << 16) }
    }

    // MARK: - Constructors

    /// A Normal TRB. The direction comes from the endpoint context, so the
    /// control dword carries no DIR bit here.
    public static func normal(
        buffer: UInt64,
        length: Int,
        chain: Bool = false,
        interruptOnCompletion: Bool = false
    ) -> XHCITRB {
        var trb = XHCITRB(parameter: buffer, status: 0, control: 0)
        trb.transferLength = UInt32(length)
        trb.type = XHCITRBType.normal
        trb.chain = chain
        trb.interruptOnCompletion = interruptOnCompletion
        trb.cycle = true
        return trb
    }

    public static func setupStage(setup: USBSetup) -> XHCITRB {
        var payload: UInt64 = 0
        let value = [setup.requestType, setup.request]
            + Array(littleEndian: setup.value)
            + Array(littleEndian: setup.index)
            + Array(littleEndian: setup.length)
        for (index, byte) in value.enumerated() where index < 8 {
            payload |= UInt64(byte) << (8 * UInt64(index))
        }
        var trb = XHCITRB(parameter: payload, status: 0, control: 0)
        trb.transferLength = 8
        trb.type = XHCITRBType.setupStage
        trb.immediateData = true
        trb.setupTransferType = setup.isDeviceToHost ? 3 : (setup.length == 0 ? 0 : 2)
        trb.cycle = true
        return trb
    }

    public static func dataStage(buffer: UInt64, length: Int, directionIn: Bool) -> XHCITRB {
        var trb = XHCITRB(parameter: buffer, status: 0, control: 0)
        trb.transferLength = UInt32(length)
        trb.type = XHCITRBType.dataStage
        trb.directionIn = directionIn
        trb.cycle = true
        return trb
    }

    public static func statusStage(directionIn: Bool) -> XHCITRB {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.statusStage
        trb.directionIn = directionIn
        trb.cycle = true
        return trb
    }

    public static func link(to base: UInt64, toggleCycle: Bool) -> XHCITRB {
        var trb = XHCITRB(parameter: base, status: 0, control: 0)
        trb.type = XHCITRBType.link
        trb.toggleCycle = toggleCycle
        trb.cycle = true
        return trb
    }

    /// A Transfer Event. Slot ID sits in control bits 31:24, endpoint ID in
    /// bits 20:16 and the residual length in status bits 23:0.
    ///
    /// With `eventData` set (xHCI 1.2 §6.4.2.1), `parameter` is the value the
    /// guest put in the Event Data TRB and `status` carries the EDTLA — the
    /// bytes the Transfer Descriptor moved since its previous Event Data TRB,
    /// or since the descriptor started — instead of a residual length.
    public static func transferEvent(
        slot: UInt8,
        endpoint: UInt8,
        trbAddress: UInt64,
        code: UInt8,
        residual: UInt32 = 0,
        eventData: Bool = false
    ) -> XHCITRB {
        var trb = XHCITRB(parameter: trbAddress, status: 0, control: 0)
        trb.eventResidual = residual
        trb.completionCode = code
        trb.type = XHCITRBType.transferEvent
        trb.eventSlotID = slot
        trb.eventEndpointID = endpoint
        trb.isEventData = eventData
        return trb
    }

    /// An Event Data TRB (xHCI 1.2 §6.4.4.4). Its parameter is the value the
    /// Transfer Event must carry, so the guest can tag a descriptor's last
    /// report with a pointer of its own.
    public static func eventData(value: UInt64, interruptOnCompletion: Bool = false) -> XHCITRB {
        var trb = XHCITRB(parameter: value, status: 0, control: 0)
        trb.type = XHCITRBType.eventData
        trb.interruptOnCompletion = interruptOnCompletion
        trb.cycle = true
        return trb
    }

    /// A Command Completion Event naming the command TRB at `trbAddress`. The
    /// slot ID sits in control bits 15:8.
    public static func commandCompletionEvent(
        slot: UInt8,
        trbAddress: UInt64,
        code: UInt8
    ) -> XHCITRB {
        var trb = XHCITRB(parameter: trbAddress, status: 0, control: 0)
        trb.completionCode = code
        trb.type = XHCITRBType.commandCompletionEvent
        trb.eventSlotID = slot
        return trb
    }

    /// A Port Status Change Event; the port number sits in parameter bits 31:24.
    public static func portStatusChangeEvent(port: UInt8) -> XHCITRB {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.portID = port
        trb.completionCode = XHCICompletionCode.success
        trb.type = XHCITRBType.portStatusChangeEvent
        return trb
    }

    // MARK: - Bit helpers

    private static func bit(_ value: UInt32, _ index: UInt32) -> Bool {
        value & (UInt32(1) << index) != 0
    }

    private static func setBit(_ value: inout UInt32, _ index: UInt32, _ flag: Bool) {
        if flag {
            value |= UInt32(1) << index
        } else {
            value &= ~(UInt32(1) << index)
        }
    }
}

/// The outcome of reading one transfer ring slot.
///
/// The three cases must stay apart, because they call for different work:
/// `ready` is a TRB the controller may act on, `guest` is a slot the guest has
/// not handed over (or has taken back, or that lies outside RAM), and `torn` is
/// a slot the guest is in the middle of writing. Only `torn` leaves work
/// behind: the transfer has not run, and no doorbell or device announcement is
/// coming to fetch it again.
public enum XHCITRBRead: Equatable, Sendable {
    /// Both reads agreed: the guest has published this TRB.
    case ready(XHCITRB)
    /// The slot belongs to the guest: the cycle bit is not ours, or the
    /// address is outside guest RAM (or not 16 byte aligned).
    case guest
    /// The guest kept writing the slot for every attempt, so the 16 bytes never
    /// formed a consistent snapshot.
    case torn
}

/// Reads one TRB out of guest RAM as a consistent snapshot (xHCI 1.2 §4.9.1).
///
/// Software fills a transfer ring slot's parameter and status dwords and then
/// writes the control dword, whose cycle bit hands the TRB to the controller.
/// Reading the body first therefore races a producer that is refilling the same
/// slot: the control dword can already be the new one — a Transfer Descriptor's
/// flags repeat from use to use, so the value including the cycle bit is often
/// identical — while the body still belongs to the previous transfer. Windows
/// reuses one transfer ring for every SCSI command, so the loop hits this often,
/// and a torn body shows up as a buffer pointer of 0 (Data Buffer Error, "the
/// file or directory is corrupt") or as a plausible pointer into the middle of
/// guest RAM (silent corruption of whatever lives there).
///
/// The whole 16 bytes are therefore read twice and only a pair that matches is
/// used; a producer that is still writing makes the pair differ and the attempt
/// repeats. A slot that never settles is reported as `.torn`, so the caller can
/// come back to it on its own rather than wait for a doorbell that is not
/// coming; a slot the guest still owns is `.guest` and needs nothing.
public struct XHCITRBSnapshot: Sendable {
    /// Attempts before the TRB is reported as `torn` and left for a retry.
    public static let attempts = 8

    /// - Parameters:
    ///   - address: 16 byte aligned guest address of the TRB.
    ///   - expectedCycle: the cycle bit the next owned TRB must carry.
    ///   - read: reads all 16 bytes at `address`, or nil outside guest RAM.
    ///   - pause: called between two attempts, so a producer on another thread
    ///     gets a chance to finish the slot it is writing.
    public static func readOutcome(
        address: UInt64,
        expectedCycle: Bool,
        read: (UInt64) -> [UInt8]?,
        pause: () -> Void = { usleep(20) }
    ) -> XHCITRBRead {
        for attempt in 0..<attempts {
            guard let first = read(address), first.count == 16 else { return .guest }
            let trb = XHCITRB(bytes: first)
            // A TRB the guest has not handed over stays with the guest. This is
            // not a torn read: the cycle bit is the ownership token, so stop.
            guard trb.cycle == expectedCycle else { return .guest }
            guard let second = read(address), second.count == 16 else { return .guest }
            if first == second { return .ready(trb) }
            if attempt + 1 < attempts { pause() }
        }
        return .torn
    }

    /// The settled TRB, or nil when the slot belongs to the guest or is still
    /// being written.
    public static func read(
        address: UInt64,
        expectedCycle: Bool,
        read: (UInt64) -> [UInt8]?,
        pause: () -> Void = { usleep(20) }
    ) -> XHCITRB? {
        guard case .ready(let trb) = readOutcome(
            address: address, expectedCycle: expectedCycle, read: read, pause: pause
        ) else { return nil }
        return trb
    }
}

/// Walks a guest produced ring (command or transfer).
///
/// The walker caches the dequeue pointer and the expected cycle state; it only
/// consumes TRBs whose cycle bit matches, so a guest that appends entries at its
/// own pace needs no lock of its own. Link TRBs move the pointer to their
/// parameter and invert the cycle state when Toggle Cycle is set (bit 1).
public struct XHCIRingWalker: Equatable, Sendable {
    /// Guest address of the next TRB to fetch.
    public private(set) var address: UInt64
    /// Cycle state the next TRB must carry to be owned by the controller.
    public private(set) var cycle: Bool

    public init(address: UInt64, cycle: Bool = true) {
        self.address = address
        self.cycle = cycle
    }

    /// Repositions the walker (Set TR Dequeue Pointer, Reset Device, HCRST).
    public mutating func setDequeuePointer(address: UInt64, cycle: Bool) {
        self.address = address
        self.cycle = cycle
    }

    /// Reads the TRB at `address` if the guest has handed it over. Returns nil
    /// when the address is outside guest RAM, the cycle bit still belongs to the
    /// guest, or the guest is in the middle of writing the slot.
    public func peek(memory: GuestMemory) -> XHCITRB? {
        guard case .ready(let trb) = peekOutcome(memory: memory) else { return nil }
        return trb
    }

    /// The full outcome of reading the slot: the settled TRB, a slot that still
    /// belongs to the guest, or one the guest is in the middle of writing.
    public func peekOutcome(memory: GuestMemory) -> XHCITRBRead {
        guard address & 0xF == 0, memory.contains(address, length: 16) else {
            return .guest
        }
        return XHCITRBSnapshot.readOutcome(
            address: address,
            expectedCycle: cycle,
            read: { gpa in
                guard let source = memory.pointer(at: gpa, length: 16) else { return nil }
                return Array(UnsafeRawBufferPointer(start: source, count: 16))
            }
        )
    }


    /// Consumes one TRB and moves to the next position, honouring Link TRBs.
    ///
    /// Pass the TRB that was actually acted upon (`consume`): re-reading the
    /// slot here would race a guest that is refilling it, and a failed second
    /// read would leave the walker on a TRB whose transfer has already been
    /// performed, so the next doorbell would repeat it.
    public mutating func consume(_ trb: XHCITRB) {
        if trb.type == XHCITRBType.link {
            address = trb.parameter & ~UInt64(0xF)
            if trb.toggleCycle {
                cycle.toggle()
            }
        } else {
            address = address &+ 16
        }
    }

    /// Reads and consumes one TRB.
    @discardableResult
    public mutating func step(memory: GuestMemory) -> XHCITRB? {
        guard let trb = peek(memory: memory) else { return nil }
        consume(trb)
        return trb
    }
}

/// The controller produced event ring (xHCI 1.2 §4.9 and §6.5).
///
/// The writer keeps its position across the ERST segments and flips the cycle
/// state only when it wraps past the last segment. Space is measured against the
/// dequeue pointer the guest publishes through ERDP: the ring is full when the
/// next slot is the one the guest has not consumed yet.
public struct XHCIEventRing: Sendable {
    public struct Segment: Equatable, Sendable {
        public var base: UInt64
        /// Number of 16 byte TRBs in the segment.
        public var size: UInt32

        public init(base: UInt64, size: UInt32) {
            self.base = base
            self.size = size
        }
    }

    public private(set) var segments: [Segment]
    public private(set) var segmentIndex: Int
    /// Index of the next TRB inside the current segment.
    public private(set) var offset: Int
    public private(set) var cycle: Bool
    /// Dequeue pointer the guest last wrote to ERDP (xHCI 1.2 §5.5.2.3.3).
    /// The guest may publish any TRB it has finished with, not only the one
    /// after the last event, so this is the lower bound of what is still
    /// unread and never a statement that the whole ring is free.
    public var dequeuePointer: UInt64
    /// Events written but not yet acknowledged through ERDP: the distance from
    /// the dequeue pointer to the write position, counted around the ERST
    /// segments as one ring. A pointer alone cannot tell "full" from "empty"
    /// (both have the write index equal to ERDP), so one slot is always kept
    /// free (§4.9.4): enqueue == dequeue is empty and the slot before it is
    /// full.
    public var outstanding: Int {
        guard let dequeue = linearPosition(of: dequeuePointer) else { return capacity }
        let enqueue = linearPosition(segment: segmentIndex, offset: offset)
        guard capacity > 0 else { return 0 }
        return (enqueue - dequeue + capacity) % capacity
    }

    public init(segments: [Segment], dequeuePointer: UInt64 = 0) {
        self.segments = segments
        self.segmentIndex = 0
        self.offset = 0
        self.cycle = true
        self.dequeuePointer = dequeuePointer != 0 ? dequeuePointer : (segments.first?.base ?? 0)
    }

    /// Guest address of the next event slot.
    public var nextAddress: UInt64 {
        guard segments.indices.contains(segmentIndex) else { return 0 }
        return segments[segmentIndex].base + UInt64(offset) * 16
    }

    /// Number of event slots across every ERST segment.
    public var capacity: Int {
        segments.reduce(0) { $0 + Int($1.size) }
    }

    /// Whether one more event fits. The ring is full once the next slot is the
    /// one the guest has not consumed yet, so the last free slot is the one
    /// before it. An ERDP that names no slot of the ring (zero, or a stale
    /// pointer after ERSTBA was reprogrammed) leaves nothing placeable: the
    /// events wait instead of overwriting what the guest has not read.
    public var hasSpace: Bool {
        capacity > 1 && outstanding < capacity - 1
    }

    /// Writes one event and advances. Returns false (writing nothing) when the
    /// ring is full or the segment lies outside guest RAM.
    @discardableResult
    public mutating func write(_ event: XHCITRB, memory: GuestMemory) -> Bool {
        guard hasSpace else { return false }
        let address = nextAddress
        guard let destination = memory.pointer(at: address, length: 16) else { return false }

        var trb = event
        trb.cycle = cycle
        let bytes = trb.bytes
        bytes.withUnsafeBytes { source in
            destination.copyMemory(from: source.baseAddress!, byteCount: 16)
        }
        advance()
        return true
    }

    /// Index of `address` along the ring's linear order (segment after
    /// segment), or nil when no segment contains it. ERDP only carries the
    /// TRB's address, and the low four bits and the EHB flag are not part of
    /// it, so a slot is matched on its 16 byte boundary.
    private func linearPosition(of address: UInt64) -> Int? {
        let aligned = address & ~UInt64(0xF)
        var base = 0
        for segment in segments {
            guard aligned >= segment.base else {
                base += Int(segment.size)
                continue
            }
            let relative = aligned - segment.base
            guard relative < UInt64(segment.size) * 16, relative & 0xF == 0 else {
                base += Int(segment.size)
                continue
            }
            return base + Int(relative / 16)
        }
        return nil
    }

    private func linearPosition(segment: Int, offset: Int) -> Int {
        var position = offset
        for index in 0..<min(segment, segments.count) {
            position += Int(segments[index].size)
        }
        return position
    }

    private mutating func advance() {
        offset += 1
        guard segments.indices.contains(segmentIndex) else { return }
        guard offset >= Int(segments[segmentIndex].size) else { return }
        offset = 0
        segmentIndex += 1
        if segmentIndex >= segments.count {
            segmentIndex = 0
            cycle.toggle()
        }
    }
}

/// Slot Context (xHCI 1.2 §6.2.2, table 6-4), 32 bytes.
///
/// Field positions:
/// - DW0: route string 19:0, speed 23:20, context entries 31:27.
/// - DW1: max exit latency 15:0, root hub port number 23:16, number of ports 31:24.
/// - DW2: interrupter target 31:22.
/// - DW3: device address 7:0, slot state 31:27.
///
/// The slot state encoding is V4d's own consistent numbering
/// (0 disabled, 1 enabled, 2 addressed, 3 configured); guests read it for
/// diagnostics and never compare it against a specification constant.
public struct XHCISlotContext: Equatable, Sendable {
    public enum State: UInt8, Sendable {
        case disabled = 0
        case enabled = 1
        case addressed = 2
        case configured = 3
    }

    public var routeString: UInt32 = 0
    public var speed: USBSpeed
    public var contextEntries: UInt8
    public var maxExitLatency: UInt16 = 0
    public var rootHubPortNumber: UInt8
    public var interrupterTarget: UInt8 = 0
    public var deviceAddress: UInt8 = 0
    public var state: State = .disabled

    public init(
        speed: USBSpeed,
        contextEntries: UInt8,
        rootHubPortNumber: UInt8,
        deviceAddress: UInt8 = 0,
        state: State = .disabled
    ) {
        self.speed = speed
        self.contextEntries = contextEntries
        self.rootHubPortNumber = rootHubPortNumber
        self.deviceAddress = deviceAddress
        self.state = state
    }

    /// Decodes a 32 byte context; out of range bytes are treated as zero.
    public init(bytes: [UInt8]) {
        func word(_ index: Int) -> UInt32 {
            var value: UInt32 = 0
            for byte in 0..<4 {
                let position = index * 4 + byte
                if position < bytes.count {
                    value |= UInt32(bytes[position]) << (8 * UInt32(byte))
                }
            }
            return value
        }

        let dw0 = word(0)
        let dw1 = word(1)
        let dw2 = word(2)
        let dw3 = word(3)

        routeString = dw0 & 0x000F_FFFF
        speed = USBSpeed(rawValue: UInt8((dw0 >> 20) & 0x0F)) ?? .highSpeed
        contextEntries = UInt8((dw0 >> 27) & 0x1F)
        maxExitLatency = UInt16(truncatingIfNeeded: dw1 & 0xFFFF)
        rootHubPortNumber = UInt8(truncatingIfNeeded: (dw1 >> 16) & 0xFF)
        interrupterTarget = UInt8(truncatingIfNeeded: (dw2 >> 22) & 0xFF)
        deviceAddress = UInt8(truncatingIfNeeded: dw3 & 0xFF)
        state = State(rawValue: UInt8((dw3 >> 27) & 0x1F)) ?? .disabled
    }

    public var bytes: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 32)
        var dw0 = routeString & 0x000F_FFFF
        dw0 |= UInt32(speed.rawValue & 0x0F) << 20
        dw0 |= UInt32(contextEntries & 0x1F) << 27
        let dw1 = UInt32(maxExitLatency) | (UInt32(rootHubPortNumber) << 16)
        let dw2 = UInt32(interrupterTarget) << 22
        var dw3 = UInt32(deviceAddress)
        dw3 |= UInt32(state.rawValue & 0x1F) << 27

        for (index, value) in [dw0, dw1, dw2, dw3].enumerated() {
            for byte in 0..<4 {
                bytes[index * 4 + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(byte)))
            }
        }
        return bytes
    }

    /// The "Context Entries" value that covers every endpoint up to `dci`.
    public static func contextEntries(forHighestDCI dci: Int) -> UInt8 {
        UInt8(min(max(dci, 1), 31))
    }
}

/// Endpoint Context (xHCI 1.2 §6.2.3, table 6-5), 32 bytes.
///
/// Field positions:
/// - DW0: endpoint state 2:0, mult 9:8, max primary streams 14:10, LSA 15,
///   interval 23:16.
/// - DW1: CErr 2:1, endpoint type 5:3, max burst size 15:8, max packet size 31:16.
/// - DW2: dequeue cycle state bit 0, TR dequeue pointer 31:4.
/// - DW3: TR dequeue pointer 63:32.
/// - DW4: average TRB length 15:0.
public struct XHCIEndpointContext: Equatable, Sendable {
    public enum State: UInt8, Sendable {
        case disabled = 0
        case running = 1
        case halted = 2
        case stopped = 3
    }

    /// xHCI endpoint type numbers (table 6-5), already in their field encoding.
    public enum Kind: UInt8, Sendable {
        case isochronousOut = 1
        case bulkOut = 2
        case interruptOut = 3
        case control = 4
        case isochronousIn = 5
        case bulkIn = 6
        case interruptIn = 7

        /// Maps the `USBEndpoint` transfer type and direction.
        public init(transferType: UInt8, isIn: Bool) {
            switch transferType {
            case 1: self = isIn ? .isochronousIn : .isochronousOut
            case 2: self = isIn ? .bulkIn : .bulkOut
            default: self = isIn ? .interruptIn : .interruptOut
            }
        }

        public var isIn: Bool {
            switch self {
            case .isochronousIn, .bulkIn, .interruptIn: return true
            default: return false
            }
        }
    }

    public var state: State = .disabled
    public var kind: Kind = .control
    public var maxPacketSize: UInt16 = 64
    public var interval: UInt8 = 0
    public var errorCount: UInt8 = 3
    public var maxBurstSize: UInt8 = 0
    /// TR Dequeue Pointer without the low four bits.
    public var dequeuePointer: UInt64 = 0
    public var dequeueCycleState: Bool = true
    public var averageTRBLength: UInt16 = 8

    public init() {}

    public init(bytes: [UInt8]) {
        func word(_ index: Int) -> UInt32 {
            var value: UInt32 = 0
            for byte in 0..<4 {
                let position = index * 4 + byte
                if position < bytes.count {
                    value |= UInt32(bytes[position]) << (8 * UInt32(byte))
                }
            }
            return value
        }

        let dw0 = word(0)
        let dw1 = word(1)
        let dw2 = word(2)
        let dw3 = word(3)
        let dw4 = word(4)

        state = State(rawValue: UInt8(dw0 & 0x07)) ?? .disabled
        interval = UInt8(truncatingIfNeeded: (dw0 >> 16) & 0xFF)
        errorCount = UInt8(truncatingIfNeeded: (dw1 >> 1) & 0x03)
        kind = Kind(rawValue: UInt8((dw1 >> 3) & 0x07)) ?? .control
        maxBurstSize = UInt8(truncatingIfNeeded: (dw1 >> 8) & 0xFF)
        maxPacketSize = UInt16(truncatingIfNeeded: dw1 >> 16)
        dequeueCycleState = dw2 & 1 != 0
        dequeuePointer = (UInt64(dw2) & ~UInt64(0xF)) | (UInt64(dw3) << 32)
        averageTRBLength = UInt16(truncatingIfNeeded: dw4 & 0xFFFF)
    }

    public var bytes: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 32)
        var dw0 = UInt32(state.rawValue & 0x07)
        dw0 |= UInt32(interval) << 16
        var dw1 = UInt32(errorCount & 0x03) << 1
        dw1 |= UInt32(kind.rawValue & 0x07) << 3
        dw1 |= UInt32(maxBurstSize) << 8
        dw1 |= UInt32(maxPacketSize) << 16
        let pointer = dequeuePointer | (dequeueCycleState ? 1 : 0)
        let dw2 = UInt32(truncatingIfNeeded: pointer & 0xFFFF_FFFF)
        let dw3 = UInt32(truncatingIfNeeded: pointer >> 32)
        let dw4 = UInt32(averageTRBLength)

        for (index, value) in [dw0, dw1, dw2, dw3, dw4].enumerated() {
            for byte in 0..<4 {
                bytes[index * 4 + byte] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(byte)))
            }
        }
        return bytes
    }
}

/// Convenience for the little endian byte accesses the ring code needs.
extension GuestMemory {
    /// Reads a single byte, or 0 outside the region.
    func readByte(_ gpa: UInt64) -> UInt8 {
        guard let pointer = pointer(at: gpa, length: 1) else { return 0 }
        return pointer.load(as: UInt8.self)
    }
}

private extension Array where Element == UInt8 {
    init(littleEndian value: UInt16) {
        self = [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }
}
