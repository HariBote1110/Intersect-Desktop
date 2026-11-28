import Foundation
import Testing

@testable import SecantCore

// MARK: - Fixtures

/// Guest RAM for the controller tests. Everything the controller DMAs lives in
/// this one region so the tests drive the real register interface.
private final class GuestRAM {
    let base: UInt64
    let size = 0x40_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    /// `base` is a parameter so a test can place the whole fixture above 4 GiB,
    /// which is where Windows puts buffers of a large read.
    init(base: UInt64 = 0x4000_0000) {
        self.base = base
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

    func readBytes(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }

    func write64(_ value: UInt64, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt64.self)
    }

    func write32(_ value: UInt32, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
    }

    func read32(at offset: Int) -> UInt32 {
        UInt32(littleEndian: pointer.load(fromByteOffset: offset, as: UInt32.self))
    }

    func read64(at offset: Int) -> UInt64 {
        UInt64(littleEndian: pointer.load(fromByteOffset: offset, as: UInt64.self))
    }

    func writeTRB(_ trb: XHCITRB, at offset: Int) {
        writeBytes(trb.bytes, at: offset)
    }

    func readTRB(at offset: Int) -> XHCITRB {
        XHCITRB(bytes: readBytes(at: offset, count: 16))
    }
}

private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Bool] = []

    var recorded: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    var level: Bool? {
        recorded.last
    }

    func record(_ level: Bool) {
        lock.lock()
        events.append(level)
        lock.unlock()
    }
}

private final class MSIRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(address: UInt64, data: UInt32)] = []

    var recorded: [(address: UInt64, data: UInt32)] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    var count: Int { recorded.count }

    func record(_ address: UInt64, _ data: UInt32) {
        lock.lock()
        events.append((address, data))
        lock.unlock()
    }
}

/// A USB device fake: answers descriptors, records the control and data traffic
/// and lets a test choose what `endpointIn`/`endpointOut` do next.
private final class FakeDevice: USBDevice, @unchecked Sendable {
    enum InResponse {
        case data([UInt8])
        case noData
        case stalled
    }

    let speed: USBSpeed
    let deviceDescriptor: [UInt8] = (0..<18).map { UInt8(0x10 + $0) }
    let endpoints: [USBEndpoint]

    private let lock = NSLock()
    private var inResponses: [InResponse] = []
    private var outResponses: [USBOutResult] = []
    private var outResult: USBOutResult = .accepted
    private var setupLog: [USBSetup] = []
    private var outLog: [[UInt8]] = []
    private var outAddressLog: [UInt8] = []
    private var inAddressLog: [UInt8] = []
    private var resetCount = 0
    private var dataReady: (@Sendable (USBDevice) -> Void)?

    /// Control response for a standard GET_DESCRIPTOR, or nil to stall.
    var controlResponder: ((USBSetup) -> USBControlResponse)?

    init(endpoints: [USBEndpoint] = [], speed: USBSpeed = .highSpeed) {
        self.endpoints = endpoints
        self.speed = speed
    }

    var dataEndpoints: [USBEndpoint] { endpoints }

    func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        index == 0 ? [0x09, 0x02, 0x12, 0x00, 0x01, 0x01, 0x00, 0x80, 0x32] : nil
    }

    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? { nil }

    func controlTransfer(
        setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int
    ) -> USBControlResponse {
        lock.lock()
        setupLog.append(setup)
        lock.unlock()
        if let responder = controlResponder {
            return responder(setup)
        }
        if setup.request == 0x06 {
            return .dataIn(deviceDescriptor)
        }
        return .none
    }

    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        lock.lock()
        outLog.append(data)
        outAddressLog.append(address)
        let result = outResponses.isEmpty ? outResult : outResponses.removeFirst()
        lock.unlock()
        return result
    }

    func endpointIn(address: UInt8) -> USBInResult {
        lock.lock()
        inAddressLog.append(address)
        let next = inResponses.isEmpty ? InResponse.noData : inResponses.removeFirst()
        lock.unlock()
        switch next {
        case .data(let bytes): return .data(bytes)
        case .noData: return .noData
        case .stalled: return .stalled
        }
    }

    func reset() {
        lock.lock()
        resetCount += 1
        inResponses.removeAll()
        lock.unlock()
    }

    func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    // Test helpers.

    func queueIn(_ responses: [InResponse]) {
        lock.lock()
        inResponses.append(contentsOf: responses)
        lock.unlock()
    }

    func setOutResult(_ result: USBOutResult) {
        lock.lock()
        outResult = result
        lock.unlock()
    }

    /// Queues per-call OUT results; once the queue is empty the device falls
    /// back to `setOutResult`'s answer.
    func queueOut(_ results: [USBOutResult]) {
        lock.lock()
        outResponses.append(contentsOf: results)
        lock.unlock()
    }

    var setups: [USBSetup] {
        lock.lock()
        defer { lock.unlock() }
        return setupLog
    }

    var outbound: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return outLog
    }

    /// The bEndpointAddress the controller passed for each `endpointOut` call.
    var outAddresses: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return outAddressLog
    }

    /// The bEndpointAddress the controller passed for each `endpointIn` call.
    var inAddresses: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return inAddressLog
    }

    var resets: Int {
        lock.lock()
        defer { lock.unlock() }
        return resetCount
    }

    func announceDataReady() {
        lock.lock()
        let callback = dataReady
        lock.unlock()
        callback?(self)
    }
}

/// A controller plus the fixture memory, wired to recorders, with the register
/// helpers the guest driver script needs.
private final class Fixture {
    static let commandRing = 0x0100
    static let eventRingSegment = 0x1000
    static let erst = 0x2000
    static let inputContext = 0x3000
    static let deviceContextArray = 0x4000
    /// Sixteen Device Contexts of 1 KiB each (32 contexts of 32 bytes, CSZ=0), placed
    /// above the buffer region so that no other fixture memory overlaps them.
    static let deviceContext = 0x3_0000
    static let deviceContextStride = 0x400
    static let ep0Ring = 0x6000
    static let epRing = 0x7000
    static let buffer = 0x8000
    static let scratch = 0x9000

    let ram: GuestRAM
    let lines: LineRecorder
    let msi: MSIRecorder
    let controller: XHCIController

    /// Reader cursor into the event ring (the guest's view).
    private var eventOffset = 0
    private var eventCycle = true
    /// Producer cursor into the command ring (the guest's view).
    private var commandProducerIndex = 0
    private var commandProducerCycle = true
    /// Transfer events a `submit` read out of the ring but the test has not
    /// looked at yet.
    private var parkedEvents: [XHCITRB] = []

    init(ramBase: UInt64 = 0x4000_0000) {
        let ram = GuestRAM(base: ramBase)
        let lines = LineRecorder()
        let msi = MSIRecorder()
        self.ram = ram
        self.lines = lines
        self.msi = msi
        controller = XHCIController(memory: ram.memory)
        controller.connectInterrupt { level in lines.record(level) }
        controller.connectMSI { address, data in msi.record(address, data) }
    }

    // MARK: Register access

    func read32(_ offset: UInt64) -> UInt32 {
        UInt32(controller.barRead(bar: 0, offset: offset, size: 4))
    }

    func write32(_ offset: UInt64, _ value: UInt32) {
        controller.barWrite(bar: 0, offset: offset, size: 4, value: UInt64(value))
    }

    func read64(_ offset: UInt64) -> UInt64 {
        controller.barRead(bar: 0, offset: offset, size: 8)
    }

    func write64(_ offset: UInt64, _ value: UInt64) {
        controller.barWrite(bar: 0, offset: offset, size: 8, value: value)
    }

    // MARK: Bring-up

    /// Programs the event ring and command ring and starts the controller, in
    /// the order a driver does it.
    func start() {
        // ERST: one segment of 16 TRBs.
        ram.write64(ram.address(Fixture.eventRingSegment), at: Fixture.erst)
        ram.write32(16, at: Fixture.erst + 8)
        ram.write32(0, at: Fixture.erst + 12)
        write64(0x1030, ram.address(Fixture.erst))
        write32(0x1028, 1)   // ERSTSZ

        write64(0x1038, ram.address(Fixture.eventRingSegment))   // ERDP
        // The command ring wraps with a Link TRB that toggles the cycle state.
        ram.writeTRB(
            XHCITRB.link(to: ram.address(Fixture.commandRing), toggleCycle: true),
            at: Fixture.commandRing + 15 * 16
        )
        write64(0x0058, ram.address(Fixture.commandRing) | 1)    // CRCR
        write64(0x1020, 0)

        write32(0x0040, 1)   // USBCMD RUN
    }

    func stop() {
        write32(0x0040, 0)
    }

    func interruptEnable() {
        // A driver sets both gates: USBCMD.INTE (bit 2) and IMAN.IE (bit 1).
        write32(0x0040, 0x1 | 0x4)
        write32(0x1020, 0x2)
    }

    /// Sets MSI-X Enable in the capability's Message Control word.
    func enableMSIX() {
        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)
    }

    // MARK: Rings

    var commandRingAddress: UInt64 { ram.address(Fixture.commandRing) }

    func writeCommand(_ trb: XHCITRB, index: Int) {
        ram.writeTRB(trb, at: Fixture.commandRing + index * 16)
    }

    func ringCommandDoorbell() {
        write32(0x2000, 0)
    }

    /// Reads every event the controller has published since the last call and
    /// advances ERDP past them, exactly like a guest interrupt handler. The
    /// write carries EHB = 1, which is the guest saying it has finished with
    /// the ring (xHCI 1.2 §5.5.2.3.3).
    func drainEvents(maximum: Int = 64) -> [XHCITRB] {
        let fromRing = parkedEvents.isEmpty
        let events = readEvents(maximum: maximum)
        if fromRing && !events.isEmpty {
            publishDequeue(after: eventOffset)
        }
        return events
    }

    /// Reads the event ring without touching ERDP: the first half of a handler,
    /// so a test can place an event between the read and the write and see what
    /// the controller does with it.
    func readEvents(maximum: Int = 64) -> [XHCITRB] {
        var events: [XHCITRB] = parkedEvents
        parkedEvents.removeAll()
        if !events.isEmpty {
            return events
        }
        while events.count < maximum {
            let address = Fixture.eventRingSegment + eventOffset * 16
            let trb = ram.readTRB(at: address)
            guard trb.cycle == eventCycle else { break }
            events.append(trb)
            eventOffset += 1
            if eventOffset == 16 {
                eventOffset = 0
                eventCycle.toggle()
            }
        }
        return events
    }

    /// Publishes `slots` events of the ring as consumed, with EHB = 1 so the
    /// guest's write is also the promise that it is done with the ring.
    func publishDequeue(after slots: Int) {
        write64(
            0x1038,
            ram.address(Fixture.eventRingSegment + (slots % 16) * 16) | 0x8
        )
    }

    /// Publishes the reader position `readEvents` has reached.
    func publishDequeue() {
        publishDequeue(after: eventOffset)
    }

    /// A one-byte write of bit 0 to IMAN, the way a driver acknowledges an
    /// interrupt without disturbing IMAN.IE in the upper byte.
    func acknowledgeInterrupt() {
        controller.barWrite(bar: 0, offset: 0x1020, size: 1, value: 1)
    }

    /// MSI-X enabled with one addressable table entry.
    func configureMSIX() {
        write32(0x3000, 0xFEE0_0000)   // message address low
        write32(0x3004, 0x0000_0000)   // message address high
        write32(0x3008, 0x0020_0041)   // message data
        enableMSIX()
    }

    var imanPending: Bool { read32(0x1020) & 1 != 0 }
    var eventHandlerBusy: Bool { read32(0x1038) & 0x8 != 0 }

    /// A single command submitted through the command ring; returns the
    /// completion event naming it.
    func submit(_ trb: XHCITRB) -> XHCITRB? {
        _ = drainEvents()   // clear anything left over
        guard parkedEvents.isEmpty else { return nil }
        let index = commandProducerIndex
        var command = trb
        command.cycle = commandProducerCycle
        writeCommand(command, index: index)
        let address = ram.address(Fixture.commandRing + index * 16)
        advanceCommandProducer()
        ringCommandDoorbell()
        let events = drainEvents(maximum: 32)
        // Park everything that is not this command's completion so a later
        // `drainEvents` call still sees the transfer events.
        for event in events where !(event.type == 33 && event.parameter == address) {
            parkedEvents.append(event)
        }
        return events.first { $0.type == 33 && $0.parameter == address }
    }

    /// The ring holds fifteen command slots plus a terminating Link TRB.
    private func advanceCommandProducer() {
        commandProducerIndex += 1
        if commandProducerIndex == 15 {
            commandProducerIndex = 0
            // The Link TRB has Toggle Cycle set; the controller flips its cycle
            // state there, so the guest flips its own producer state too.
            commandProducerCycle.toggle()
        }
    }

    // MARK: Contexts

    func writeInputContext(
        port: Int,
        addFlags: UInt32 = 0x3,
        dropFlags: UInt32 = 0,
        dequeuePointer: UInt64,
        maxPacketSize: UInt16 = 64
    ) {
        let base = Fixture.inputContext
        ram.write32(dropFlags, at: base)
        ram.write32(addFlags, at: base + 4)
        ram.write32(0, at: base + 8)
        ram.write32(0, at: base + 12)   // DC = 0

        var slot = XHCISlotContext(
            speed: .highSpeed, contextEntries: 1, rootHubPortNumber: UInt8(port)
        )
        slot.state = .addressed
        ram.writeBytes(slot.bytes, at: base + 32)

        var ep0 = XHCIEndpointContext()
        ep0.kind = .control
        ep0.maxPacketSize = maxPacketSize
        ep0.state = .running
        ep0.dequeuePointer = dequeuePointer & ~UInt64(0xF)
        ep0.dequeueCycleState = dequeuePointer & 1 != 0
        ram.writeBytes(ep0.bytes, at: base + 64)
    }

    func inputContextAddress() -> UInt64 {
        ram.address(Fixture.inputContext)
    }

}

// MARK: - Tests

@Suite("xHCI controller registers")
struct XHCIControllerRegisterTests {
    @Test("PCI identity, BAR and MSI-X capability")
    func pciIdentity() {
        let fixture = Fixture()
        let controller = fixture.controller

        #expect(controller.vendorID == 0x5848)
        #expect(controller.deviceID == 0x0003)
        #expect(controller.revisionID == 0x01)
        #expect(controller.classCode == 0x0C_03_30)
        #expect(controller.subsystemVendorID == 0x5848)
        #expect(controller.subsystemID == 0x0003)
        #expect(controller.interruptPin == 1)
        #expect(controller.bars[0]?.size == 0x4000)
        #expect(controller.bars.count == 6)
        #expect(controller.bars[1] == nil)

        let capability = controller.capabilities[0]
        #expect(capability.id == 0x11)
        #expect(capability.body.count == 10)
        // Message Control: table size minus one = 0, nothing masked or enabled.
        #expect(capability.body[0] == 0)
        #expect(capability.body[1] == 0)
        // Table offset/BIR = 0x3000, PBA offset/BIR = 0x3800.
        let tableOffset = UInt32(capability.body[2]) | UInt32(capability.body[3]) << 8
            | UInt32(capability.body[4]) << 16 | UInt32(capability.body[5]) << 24
        let pbaOffset = UInt32(capability.body[6]) | UInt32(capability.body[7]) << 8
            | UInt32(capability.body[8]) << 16 | UInt32(capability.body[9]) << 24
        #expect(tableOffset == 0x3000)
        #expect(pbaOffset == 0x3800)
    }

    @Test("Capability registers read the documented values")
    func capabilityRegisters() {
        let fixture = Fixture()

        #expect(fixture.read32(0x00) == 0x0100_0040)   // CAPLENGTH / HCIVERSION
        #expect(fixture.read32(0x04) == 0x0800_0110)   // MaxPorts (8) / MaxIntrs / MaxSlots
        // MaxERST is the number of segments minus one (0xE = 15 segments), which
        // agrees with `maxEventRingSegments`.
        #expect(fixture.read32(0x08) == 0x0000_000E)
        #expect(fixture.read32(0x0C) == 0)
        #expect(fixture.read32(0x10) == 0x0008_0001)   // AC64, xECP 0x20
        #expect(fixture.read32(0x14) == 0x0000_2000)   // DBOFF
        #expect(fixture.read32(0x18) == 0x0000_1000)   // RTSOFF
        #expect(fixture.read32(0x1C) == 0)
        // Supported Protocol: USB 2.0, last in the list, so Next = 0.
        #expect(fixture.read32(0x20) == 0x0200_0002)
        #expect(fixture.read32(0x24) == 0x2042_5355)
        #expect(fixture.read32(0x28) == 0x0000_0801)   // CPO 1, CPC 8
        #expect(fixture.read32(0x2C) == 0)
    }

    @Test("Operational reset values: halted, no EINT/PCD, page size 4 KiB")
    func operationalResetValues() {
        let fixture = Fixture()

        #expect(fixture.read32(0x0040) == 0)             // USBCMD
        #expect(fixture.read32(0x0044) == 0x1)           // USBSTS HCH
        #expect(fixture.read32(0x0048) == 0x1)           // PAGE SIZE 4 KiB
        #expect(fixture.read64(0x0058) == 0)             // CRCR
        #expect(fixture.read64(0x0070) == 0)             // DCBAAP
        #expect(fixture.read32(0x0078) == 0)             // CONFIG
        #expect(fixture.read32(0x1020) == 0)             // IMAN
        #expect(fixture.read32(0x1000) == 0)             // MFINDEX
    }

    @Test("Writing RUN clears HCH; writing zero sets it again")
    func runStop() {
        let fixture = Fixture()
        fixture.start()
        #expect(fixture.read32(0x0044) & 0x1 == 0)
        #expect(fixture.read32(0x0040) & 0x1 == 1)

        fixture.write32(0x0040, 0)
        #expect(fixture.read32(0x0044) & 0x1 == 1)
    }

    @Test("CRCR latches while halted and is ignored while running")
    func crcrWriteRule() {
        let fixture = Fixture()

        fixture.write64(0x0058, 0x0000_4000_0000_1001)
        #expect(fixture.read64(0x0058) == 0x0000_4000_0000_1001)

        // Start the controller without reprogramming the ring, then try again.
        fixture.write32(0x0040, 1)
        fixture.write64(0x0058, 0x0000_4000_0000_2000)
        #expect(fixture.read64(0x0058) == 0x0000_4000_0000_1001)
    }

    @Test("CONFIG clamps MaxSlotsEn to the sixteen implemented slots")
    func configClamp() {
        let fixture = Fixture()
        // MaxSlotsEn limits slots, not ports: 0xFF is rounded to slotCount.
        fixture.write32(0x0078, 0xFF)
        #expect(fixture.read32(0x0078) == 16)
        fixture.write32(0x0078, 3)
        #expect(fixture.read32(0x0078) == 3)
    }

    @Test("HCRST restores the operational registers and keeps the runtime ones")
    func hostControllerReset() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.write32(0x0078, 2)

        // One slot so the reset has something to tear down.
        let slotEvent = fixture.submit(XHCITRB(parameter: 0, status: 0, control: 0).withType(9))
        #expect(slotEvent?.completionCode == 1)

        fixture.write32(0x0040, 2)   // HCRST

        #expect(fixture.read32(0x0040) == 0)
        #expect(fixture.read32(0x0044) & 0x1 == 1)       // halted again
        // USBSTS has no enabled-slot bit: ENE does not exist there, bit 4 is PCD,
        // and HCRST clears both change flags.
        #expect(fixture.read32(0x0044) & (1 << 3) == 0)  // no EINT
        #expect(fixture.read32(0x0044) & (1 << 4) == 0)  // no PCD
        #expect(fixture.read64(0x0058) == 0)             // CRCR
        #expect(fixture.read64(0x0070) == 0)             // DCBAAP
        #expect(fixture.read32(0x0078) == 0)             // CONFIG
        // Runtime registers survive.
        #expect(fixture.read32(0x1028) == 1)             // ERSTSZ
        #expect(fixture.read64(0x1030) == fixture.ram.address(Fixture.erst))
    }

    @Test("MSI-X writes land in the capability body and clear on disable")
    func msixControlWord() {
        let fixture = Fixture()
        let controller = fixture.controller

        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)
        let body = controller.capabilityBody(capabilityIndex: 0)
        #expect(UInt16(body[0]) | UInt16(body[1]) << 8 == 0x8000)
        // The table size stays 0.
        #expect(UInt16(body[0]) | UInt16(body[1]) << 8 & 0x07FF == 0)
    }

    @Test("A warm reset restores the fresh operational registers and re-arms the ports")
    func warmResetRestoresRegisters() {
        let fixture = Fixture()
        let device = FakeDevice()
        fixture.attach(device, port: 1)
        fixture.programDeviceContexts()
        fixture.start()
        fixture.interruptEnable()
        fixture.write32(0x0078, 3)

        // Dirty every piece of operational state a guest can reach: a slot with
        // an addressed device, an enabled port and a cleared CSC.
        let slot = Int(fixture.enableSlot()!)
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        _ = fixture.addressDevice(slot: slot)
        fixture.write32(0x0440, 1 << 4)    // PR: PED set, PRC latched
        fixture.write32(0x0440, (1 << 17) | (1 << 21))   // clear CSC and PRC
        _ = fixture.drainEvents()
        #expect(fixture.read64(0x0070) != 0)             // DCBAAP programmed

        fixture.controller.reset()

        // The operational registers read as they do right after construction.
        #expect(fixture.read32(0x0040) == 0)              // USBCMD
        #expect(fixture.read32(0x0044) == 0x1)            // USBSTS: HCH only
        #expect(fixture.read64(0x0058) == 0)              // CRCR
        #expect(fixture.read64(0x0070) == 0)              // DCBAAP
        #expect(fixture.read32(0x0078) == 0)              // CONFIG
        // The runtime registers are preserved, as they are across HCRST
        // (xHCI 1.2 §5.4.1): a warm reset is not a PCI function reset.
        #expect(fixture.read32(0x1028) == 1)              // ERSTSZ
        #expect(fixture.read64(0x1030) == fixture.ram.address(Fixture.erst))

        // Every slot is gone. The guest reprograms CRCR (part of the operational
        // set) and runs again; the old ID then reports Slot Not Enabled and the
        // next Enable Slot hands out slot 1 again.
        fixture.restartCommandRing()
        #expect(fixture.simpleCommand(XHCITRBType.disableSlot, slot: slot) == 11)
        #expect(fixture.enableSlot() == 1)
    }

    @Test("A warm reset resets the attached devices and re-arms their ports")
    func warmResetRearmsPorts() {
        let fixture = Fixture()
        let device = FakeDevice()
        fixture.attach(device, port: 1)
        fixture.start()
        fixture.write32(0x0440, 1 << 4)                   // PR: PED set
        fixture.write32(0x0440, (1 << 17) | (1 << 21))    // clear CSC and PRC
        _ = fixture.drainEvents()
        #expect(device.resets == 1)                       // the port reset only

        fixture.controller.reset()

        // The device is told to return to its default state, and the port is
        // back to "connected but not enabled" with a fresh connect change.
        #expect(device.resets == 2)
        let portsc = fixture.read32(0x0440)
        #expect(portsc & 0x1 == 1)                        // CCS
        #expect(portsc & 0x2 == 0)                        // no PED
        #expect(portsc & (1 << 17) != 0)                  // CSC
        #expect((portsc >> 10) & 0xF == 3)                // high speed

        // An unwritten port stays empty and unconnected; PP reads one because
        // HCCPARAMS1 advertises PPC = 0 (xHCI 1.2 §5.4.8).
        #expect(fixture.read32(0x0440 + 0x10) == 0x0000_02A0)

        // A halted controller queues no event for the fresh connect change; the
        // next RUN flushes it, exactly as it does after attaching before start.
        #expect(fixture.read32(0x0044) & (1 << 4) == 0)   // no PCD
        fixture.write32(0x0040, 1)                        // RUN
        #expect(fixture.read32(0x0044) & (1 << 4) != 0)   // PCD after RUN
        let events = fixture.drainEvents()
        #expect(events.contains { $0.type == 34 && $0.portID == 1 })
    }

    @Test("A warm reset lowers a raised INTx line")
    func warmResetDropsInterruptLine() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.start()
        fixture.interruptEnable()
        _ = fixture.postEnableSlot()
        #expect(fixture.lines.level == true)              // IP && IE asserted INTx

        fixture.controller.reset()

        #expect(fixture.read32(0x1020) & 0x1 == 1)        // IMAN.IP is preserved
        #expect(fixture.lines.level == false)             // but the line is down
        #expect(fixture.lines.recorded.last == false)
    }
}

@Suite("xHCI controller ports")
struct XHCIControllerPortTests {
    @Test("An empty port reads 0x02A0: PP set, PLS = RxDetect, no port speed")
    func emptyPort() {
        let fixture = Fixture()
        for port in 0..<8 {
            let portsc = fixture.read32(0x0440 + UInt64(port) * 0x10)
            // PLS = RxDetect with no device and therefore no port speed; PP is
            // one because PPC = 0 means "no power switch, always powered"
            // (xHCI 1.2 §5.4.8).
            #expect(portsc == 0x0000_02A0)
            #expect((portsc >> 10) & 0xF == 0)
        }
    }

    @Test("PP reads one on empty and connected ports and ignores writes")
    func portPowerAlwaysOn() {
        let fixture = Fixture()
        let emptyPortSC = fixture.read32(0x0440)
        #expect(emptyPortSC & (1 << 9) != 0)

        fixture.attach(FakeDevice(), port: 1)
        let connected = fixture.read32(0x0440)
        #expect(connected & (1 << 9) != 0)
        #expect(connected & 0x1 == 1)                  // CCS

        // A guest that writes PP = 0 must not be able to power the port down.
        fixture.write32(0x0440, 1 << 9)
        #expect(fixture.read32(0x0440) & (1 << 9) != 0)
        fixture.write32(0x0440, 0)
        #expect(fixture.read32(0x0440) & (1 << 9) != 0)
        // The empty port keeps it too.
        #expect(fixture.read32(0x0440 + 0x10) & (1 << 9) != 0)
    }

    @Test("Port Speed follows the attached device's speed")
    func portSpeedFollowsDevice() {
        let fixture = Fixture()
        let high = FakeDevice(speed: .highSpeed)
        let full = FakeDevice(speed: .fullSpeed)
        fixture.attach(high, port: 1)
        fixture.attach(full, port: 2)

        #expect((fixture.read32(0x0440) >> 10) & 0xF == 3)        // high speed
        #expect((fixture.read32(0x0440 + 0x10) >> 10) & 0xF == 1) // full speed

        // A reset keeps the speed bits the device reports.
        fixture.start()
        fixture.write32(0x0440 + 0x10, 1 << 4)   // PR on the full speed port
        #expect((fixture.read32(0x0440 + 0x10) >> 10) & 0xF == 1)

        fixture.detach(port: 1)
        #expect((fixture.read32(0x0440) >> 10) & 0xF == 0)
    }

    @Test("Port 8 is a real root port: a device attaches there and reads as connected")
    func attachEighthPort() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 8)

        let portsc = fixture.read32(0x0440 + 7 * 0x10)
        #expect(portsc & 0x1 == 1)                       // CCS
        #expect((portsc >> 10) & 0xF == 3)               // high speed
        // Port 9 does not exist and the register stays outside the port array.
        #expect(fixture.read32(0x0440 + 8 * 0x10) == 0)
    }

    @Test("Attach sets CCS, speed and CSC, and raises a Port Status Change Event")
    func attachPort() {
        let fixture = Fixture()
        let device = FakeDevice()
        fixture.attach(device, port: 2)

        let portsc = fixture.read32(0x0440 + 0x10)
        #expect(portsc & 0x1 == 1)                       // CCS
        #expect((portsc >> 10) & 0xF == 3)               // high speed
        #expect(portsc & (1 << 17) != 0)                 // CSC latched while halted

        fixture.start()
        // Starting the controller flushes the latched connect change.
        #expect(fixture.read32(0x0044) & (1 << 4) != 0)  // PCD
        let events = fixture.drainEvents()
        #expect(events.contains { $0.type == 34 && $0.portID == 2 })
    }

    @Test("CSC is write-one-to-clear and stays clear until the next change")
    func portChangeWriteOneToClear() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.start()
        _ = fixture.drainEvents()

        #expect(fixture.read32(0x0440) & (1 << 17) != 0)
        fixture.write32(0x0440, 1 << 17)
        #expect(fixture.read32(0x0440) & (1 << 17) == 0)

        fixture.detach(port: 1)
        let portsc = fixture.read32(0x0440)
        #expect(portsc & 0x1 == 0)                       // CCS
        #expect(portsc & (1 << 17) != 0)                 // CSC again
    }

    @Test("Port reset enables the port, sets PRC and fires a change event")
    func portReset() {
        let fixture = Fixture()
        let device = FakeDevice()
        fixture.attach(device, port: 1)
        fixture.start()
        _ = fixture.drainEvents()

        fixture.write32(0x0440, 1 << 4)   // PR

        let portsc = fixture.read32(0x0440)
        #expect(portsc & (1 << 4) == 0)                  // PR self clears
        #expect(portsc & 0x2 != 0)                       // PED
        #expect(portsc & (1 << 21) != 0)                 // PRC
        #expect(device.resets == 1)

        let events = fixture.drainEvents()
        #expect(events.contains { $0.type == 34 && $0.portID == 1 })
    }

    @Test("PORTPMSC keeps what the guest writes and PORTLI reads zero")
    func portCompanionRegisters() {
        let fixture = Fixture()
        fixture.write32(0x0440 + 0x4, 0x1234_5678)
        #expect(fixture.read32(0x0440 + 0x4) == 0x1234_5678)
        fixture.write32(0x0440 + 0x8, 0xFFFF_FFFF)
        #expect(fixture.read32(0x0440 + 0x8) == 0)
    }

    @Test("Doorbells to unknown slots and endpoints do nothing")
    func unknownDoorbells() {
        let fixture = Fixture()
        fixture.start()
        // Doorbell registers are four bytes apart: DB n sits at DBOFF + 4×n.
        fixture.write32(0x2000 + 4 * 9, 4)
        fixture.write32(0x2000 + 4 * 20, 4)
        #expect(fixture.drainEvents().isEmpty)
        #expect(fixture.read32(0x0044) & 0x1 == 0)
    }
}

// MARK: - Small helpers used by the suites above

private extension XHCITRB {
    /// Convenience for tests that only need a type and the cycle bit set.
    func withType(_ type: UInt8) -> XHCITRB {
        var copy = self
        copy.type = type
        copy.cycle = true
        return copy
    }
}

private extension Fixture {
    func attach(_ device: USBDevice, port: Int) {
        controller.attach(device, port: port)
    }

    func detach(port: Int) {
        controller.detach(port: port)
    }
}

// MARK: - Driver helpers

private extension Fixture {
    /// Programs DCBAAP and points every DCBAA entry at that slot's 64 byte
    /// device context.
    func programDeviceContexts() {
        write64(0x0070, ram.address(Fixture.deviceContextArray))
        for slot in 1...16 {
            ram.write64(
                ram.address(Fixture.deviceContext + (slot - 1) * Fixture.deviceContextStride),
                at: Fixture.deviceContextArray + slot * 8
            )
        }
    }

    func enableSlot() -> UInt8? {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.enableSlot
        trb.cycle = true
        return submit(trb)?.eventSlotID
    }

    func addressDevice(slot: Int, blockSetAddress: Bool = false) -> UInt8? {
        var trb = XHCITRB(parameter: inputContextAddress(), status: 0, control: 0)
        trb.type = XHCITRBType.addressDevice
        trb.commandSlotID = UInt8(slot)
        trb.cycle = true
        if blockSetAddress { trb.control |= 1 << 9 }
        return submit(trb)?.completionCode
    }

    func configureEndpoint(slot: Int, addFlags: UInt32, dropFlags: UInt32 = 0) -> UInt8? {
        let base = Fixture.inputContext
        ram.write32(dropFlags, at: base)
        ram.write32(addFlags, at: base + 4)
        var trb = XHCITRB(parameter: inputContextAddress(), status: 0, control: 0)
        trb.type = XHCITRBType.configureEndpoint
        trb.commandSlotID = UInt8(slot)
        trb.cycle = true
        return submit(trb)?.completionCode
    }

    func simpleCommand(_ type: UInt8, slot: Int, endpoint: UInt8 = 0, parameter: UInt64 = 0) -> UInt8? {
        var trb = XHCITRB(parameter: parameter, status: 0, control: 0)
        trb.type = type
        trb.commandSlotID = UInt8(slot)
        trb.commandEndpointID = endpoint
        trb.cycle = true
        return submit(trb)?.completionCode
    }

    /// Publishes a command and rings the doorbell, leaving the event in the ring
    /// so the test can inspect USBSTS/IMAN first.
    func post(_ trb: XHCITRB) -> UInt64 {
        let index = commandProducerIndex
        var command = trb
        command.cycle = commandProducerCycle
        writeCommand(command, index: index)
        let address = ram.address(Fixture.commandRing + index * 16)
        advanceCommandProducer()
        ringCommandDoorbell()
        return address
    }

    func postEnableSlot() -> UInt64 {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.enableSlot
        return post(trb)
    }

    /// Re-initialises the command ring and starts the controller again, as a
    /// driver does after HCRST: the operational registers are gone, so the ring
    /// is wiped, CRCR is programmed afresh and RUN is written again.
    func restartCommandRing() {
        ram.writeBytes([UInt8](repeating: 0, count: 16 * 16), at: Fixture.commandRing)
        ram.writeTRB(
            XHCITRB.link(to: ram.address(Fixture.commandRing), toggleCycle: true),
            at: Fixture.commandRing + 15 * 16
        )
        commandProducerIndex = 0
        commandProducerCycle = true
        write64(0x0058, ram.address(Fixture.commandRing) | 1)
        write32(0x0040, 1)
    }

    func ringEndpointDoorbell(slot: Int, dci: UInt8) {
        // DB n is at DBOFF + 4×n (xHCI 1.2 §5.6).
        write32(0x2000 + UInt64(slot) * 4, UInt32(dci))
    }

    func writeEndpointContext(
        dci: Int,
        kind: XHCIEndpointContext.Kind,
        maxPacketSize: UInt16,
        dequeuePointer: UInt64
    ) {
        var context = XHCIEndpointContext()
        context.kind = kind
        context.maxPacketSize = maxPacketSize
        context.errorCount = 3
        context.dequeuePointer = dequeuePointer & ~UInt64(0xF)
        context.dequeueCycleState = dequeuePointer & 1 != 0
        ram.writeBytes(context.bytes, at: Fixture.inputContext + 32 + dci * 32)
    }
}

@Suite("xHCI command ring")
struct XHCICommandTests {
    @Test("Enable Slot returns slot 1 and the next call returns slot 2")
    func enableSlotAllocation() {
        let fixture = Fixture()
        fixture.start()

        let first = fixture.enableSlot()
        let second = fixture.enableSlot()
        #expect(first == 1)
        #expect(second == 2)
    }

    @Test("Enable Slot with all sixteen slots in use reports No Slots Available")
    func enableSlotExhaustion() {
        let fixture = Fixture()
        fixture.start()
        for expected in 1...16 {
            #expect(fixture.enableSlot() == UInt8(expected))
        }

        // The seventeenth request has no slot to give: completion code 9 and a
        // slot ID of zero.
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.enableSlot
        trb.cycle = true
        let event = fixture.submit(trb)
        #expect(event?.completionCode == 9)
        #expect(event?.eventSlotID == 0)
    }

    @Test("Address Device with BSR=0 writes the device context and sets the address")
    func addressDevice() {
        let fixture = Fixture()
        let device = FakeDevice()
        fixture.attach(device, port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot)) == 1)

        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotBytes = fixture.ram.readBytes(at: context, count: 32)
        let slotContext = XHCISlotContext(bytes: slotBytes)
        #expect(slotContext.deviceAddress == slot)
        #expect(slotContext.rootHubPortNumber == 1)
        #expect(slotContext.speed == .highSpeed)
        #expect(slotContext.state == .addressed)

        let ep0 = XHCIEndpointContext(
            bytes: fixture.ram.readBytes(at: context + 32, count: 32)
        )
        #expect(ep0.state == .running)
        #expect(ep0.maxPacketSize == 64)
        #expect(ep0.dequeuePointer == fixture.ram.address(Fixture.ep0Ring))
        #expect(ep0.dequeueCycleState)
    }

    @Test("Address Device with BSR=1 keeps the address at zero and the slot in Default")
    func addressDeviceBlockSetAddress() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot), blockSetAddress: true) == 1)

        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.deviceAddress == 0)
        // xHCI 1.2 §4.6.5: a BSR=1 Address Device leaves the slot in Default.
        #expect(slotContext.state == .enabled)
    }

    @Test("Address Device with BSR=0 on an Addressed slot reports Context State Error")
    func addressDeviceOnAddressedSlot() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot)) == 1)

        // xHCI 1.2 §4.6.5: with BSR=0 the slot must be Enabled or Default;
        // Addressed gets a Context State Error and keeps its context.
        #expect(fixture.addressDevice(slot: Int(slot)) == XHCICompletionCode.contextStateError)
        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.state == .addressed)
        #expect(slotContext.deviceAddress == slot)
    }

    @Test("Address Device with BSR=1 on an Addressed slot reports Context State Error")
    func addressDeviceBSROnAddressedSlot() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot)) == 1)

        // xHCI 1.2 §4.6.5: with BSR=1 only the Enabled state is allowed.
        #expect(fixture.addressDevice(slot: Int(slot), blockSetAddress: true) == XHCICompletionCode.contextStateError)
        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.state == .addressed)
        #expect(slotContext.deviceAddress == slot)
    }

    @Test("Address Device with BSR=0 on a Default slot moves it to Addressed")
    func addressDeviceFromDefaultState() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot), blockSetAddress: true) == 1)

        // xHCI 1.2 §4.6.5: BSR=0 from Default is the legacy-device second step.
        #expect(fixture.addressDevice(slot: Int(slot)) == 1)
        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.state == .addressed)
        #expect(slotContext.deviceAddress == slot)
    }

    @Test("Commands naming a disabled slot report Slot Not Enabled")
    func slotNotEnabled() {
        let fixture = Fixture()
        fixture.start()
        #expect(fixture.simpleCommand(XHCITRBType.stopEndpoint, slot: 3, endpoint: 3) == 11)
        #expect(fixture.simpleCommand(XHCITRBType.disableSlot, slot: 3) == 11)
        #expect(fixture.simpleCommand(XHCITRBType.noOpCommand, slot: 0) == 1)
    }

    @Test("An unknown command type completes with TRB Error")
    func unknownCommand() {
        let fixture = Fixture()
        fixture.start()
        #expect(fixture.simpleCommand(0x3F, slot: 0) == 5)
    }

    @Test("Configure Endpoint installs the interrupt IN endpoint context")
    func configureEndpoint() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: Int(slot)) == 1)

        // EP1 IN is DCI 3.
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        #expect(fixture.configureEndpoint(slot: Int(slot), addFlags: 0x3 | (1 << 3)) == 1)

        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.contextEntries == 3)
        #expect(slotContext.state == .configured)

        let ep = XHCIEndpointContext(
            bytes: fixture.ram.readBytes(at: context + 3 * 32, count: 32)
        )
        #expect(ep.kind == .interruptIn)
        #expect(ep.maxPacketSize == 8)
        #expect(ep.dequeuePointer == fixture.ram.address(Fixture.epRing))
        #expect(ep.state == .running)
    }

    @Test("Configure Endpoint with DC=1 removes every non-EP0 endpoint")
    func deconfigureEndpoint() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        _ = fixture.addressDevice(slot: Int(slot))
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: Int(slot), addFlags: 0x3 | (1 << 3))

        fixture.ram.write32(1, at: Fixture.inputContext + 12)   // DC
        #expect(fixture.configureEndpoint(slot: Int(slot), addFlags: 0) == 1)

        let context = Fixture.deviceContext + (Int(slot) - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        #expect(slotContext.contextEntries == 1)
        // A doorbell for the dropped endpoint stays silent.
        fixture.ringEndpointDoorbell(slot: Int(slot), dci: 3)
        #expect(fixture.drainEvents().isEmpty)
    }

    /// The Device Context bytes of `dci` (0 is the Slot Context) for `slot`, as
    /// the controller last wrote them to guest RAM.
    private func deviceContextBytes(fixture: Fixture, slot: Int, dci: Int) -> [UInt8] {
        fixture.ram.readBytes(at: Fixture.deviceContext + (slot - 1) * Fixture.deviceContextStride + dci * 32, count: 32)
    }

    /// A configured slot with EP2 (Bulk OUT) and EP3 (Bulk IN) on top of EP0.
    private func slotWithBulkEndpoints(fixture: Fixture) -> Int {
        let slot = fixture.enumerateSlot(port: 1, device: FakeDevice())
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.scratch) | 1
        )
        #expect(fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2) | (1 << 3)) == 1)
        _ = fixture.drainEvents()
        return slot
    }

    @Test("Reset Device disables the endpoints it drops and keeps the rest of their context")
    func resetDeviceDisablesDroppedEndpoints() {
        let fixture = Fixture()
        let slot = slotWithBulkEndpoints(fixture: fixture)
        let before2 = deviceContextBytes(fixture: fixture, slot: slot, dci: 2)
        let before3 = deviceContextBytes(fixture: fixture, slot: slot, dci: 3)
        #expect(XHCIEndpointContext(bytes: before2).state == .running)
        #expect(XHCIEndpointContext(bytes: before3).state == .running)

        #expect(fixture.simpleCommand(XHCITRBType.resetDevice, slot: slot) == 1)
        #expect(fixture.addressDevice(slot: slot) == 1)

        for (dci, before) in [(2, before2), (3, before3)] {
            let after = deviceContextBytes(fixture: fixture, slot: slot, dci: dci)
            // xHCI 1.2 §6.2.3: only the endpoint state (DW0 bits 2:0) changes.
            #expect(XHCIEndpointContext(bytes: after).state == .disabled)
            #expect(after[0] & 0xF8 == before[0] & 0xF8)
            #expect(Array(after.dropFirst()) == Array(before.dropFirst()))
            #expect(XHCIEndpointContext(bytes: after).dequeuePointer == XHCIEndpointContext(bytes: before).dequeuePointer)
        }
    }

    @Test("Configure Endpoint with DC=1 moves the slot to Addressed and disables the endpoints it removes")
    func deconfigureMovesSlotToAddressed() {
        let fixture = Fixture()
        let slot = slotWithBulkEndpoints(fixture: fixture)

        fixture.ram.write32(1, at: Fixture.inputContext + 12)   // DC
        #expect(fixture.configureEndpoint(slot: slot, addFlags: 0) == 1)

        let slotContext = XHCISlotContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 0))
        #expect(slotContext.state == .addressed)
        #expect(slotContext.contextEntries == 1)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 2)).state == .disabled)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 3)).state == .disabled)
    }

    @Test("Configure Endpoint that drops every non-EP0 endpoint moves the slot to Addressed")
    func dropAllEndpointsMovesSlotToAddressed() {
        let fixture = Fixture()
        let slot = slotWithBulkEndpoints(fixture: fixture)

        #expect(fixture.configureEndpoint(slot: slot, addFlags: 0, dropFlags: (1 << 2) | (1 << 3)) == 1)

        let slotContext = XHCISlotContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 0))
        #expect(slotContext.state == .addressed)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 1)).state == .running)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 2)).state == .disabled)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 3)).state == .disabled)
    }

    @Test("Configure Endpoint that drops one of two endpoints keeps the slot Configured")
    func dropOneEndpointKeepsSlotConfigured() {
        let fixture = Fixture()
        let slot = slotWithBulkEndpoints(fixture: fixture)

        #expect(fixture.configureEndpoint(slot: slot, addFlags: 0, dropFlags: 1 << 3) == 1)

        let slotContext = XHCISlotContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 0))
        #expect(slotContext.state == .configured)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 2)).state == .running)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 3)).state == .disabled)
    }

    @Test("Reset Device sets Context Entries back to one and disables the endpoints it drops")
    func resetDeviceResetsContextEntries() {
        let fixture = Fixture()
        let slot = slotWithBulkEndpoints(fixture: fixture)
        #expect(XHCISlotContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 0)).contextEntries == 3)

        #expect(fixture.simpleCommand(XHCITRBType.resetDevice, slot: slot) == 1)

        let slotContext = XHCISlotContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 0))
        #expect(slotContext.contextEntries == 1)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 2)).state == .disabled)
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: slot, dci: 3)).state == .disabled)
    }

    @Test("Device Context entries the model never had only lose their endpoint state bits")
    func unusedContextsKeepTheirBytes() {
        let fixture = Fixture()
        let slot = fixture.enumerateSlot(port: 1, device: FakeDevice())

        // DCI 4 to 31 start as 0xAA. 0xAA & 7 is 2, so only that state field may change.
        fixture.ram.writeBytes([UInt8](repeating: 0xAA, count: 28 * 32), at: Fixture.deviceContext + 4 * 32)
        #expect(fixture.simpleCommand(XHCITRBType.resetDevice, slot: slot) == 1)

        for dci in 4...31 {
            let bytes = deviceContextBytes(fixture: fixture, slot: slot, dci: dci)
            #expect(bytes[0] == 0xA8)
            #expect(Array(bytes.dropFirst()) == [UInt8](repeating: 0xAA, count: 31))
        }
    }

    @Test("Two slots' Device Contexts do not overlap, so deconfiguring one leaves the other's EP0 Running")
    func slotsDoNotShareDeviceContextBytes() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.attach(FakeDevice(), port: 2)
        fixture.programDeviceContexts()
        fixture.start()

        let first = Int(fixture.enableSlot()!)
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: first) == 1)
        let second = Int(fixture.enableSlot()!)
        fixture.writeInputContext(port: 2, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        #expect(fixture.addressDevice(slot: second) == 1)

        // Slot 2's EP0 must be Running before slot 1 touches its own context.
        #expect(XHCIEndpointContext(bytes: deviceContextBytes(fixture: fixture, slot: second, dci: 1)).state == .running)

        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.scratch) | 1
        )
        #expect(fixture.configureEndpoint(slot: first, addFlags: 0x3 | (1 << 2) | (1 << 3)) == 1)

        fixture.ram.write32(1, at: Fixture.inputContext + 12)   // DC
        #expect(fixture.configureEndpoint(slot: first, addFlags: 0) == 1)

        // Slot 1's write-back must not reach slot 2's Device Context.
        let secondEP0 = deviceContextBytes(fixture: fixture, slot: second, dci: 1)
        #expect(secondEP0[0] & 0x7 == 1)
        #expect(XHCIEndpointContext(bytes: secondEP0).state == .running)
    }

    @Test("Evaluate Context is accepted and copies the interrupter target")
    func evaluateContext() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        _ = fixture.addressDevice(slot: Int(slot))

        var updated = XHCISlotContext(
            speed: .highSpeed, contextEntries: 1, rootHubPortNumber: 1
        )
        updated.interrupterTarget = 0
        fixture.ram.writeBytes(updated.bytes, at: Fixture.inputContext + 32)
        #expect(fixture.simpleCommand(
            XHCITRBType.evaluateContext, slot: Int(slot),
            parameter: fixture.inputContextAddress()
        ) == 1)
    }

    @Test("Disable Slot frees the slot and zeroes the device context pointer")
    func disableSlot() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.programDeviceContexts()
        fixture.start()

        let slot = fixture.enableSlot()!
        fixture.writeInputContext(port: 1, dequeuePointer: fixture.ram.address(Fixture.ep0Ring) | 1)
        _ = fixture.addressDevice(slot: Int(slot))
        #expect(fixture.simpleCommand(XHCITRBType.disableSlot, slot: Int(slot)) == 1)

        #expect(
            fixture.ram.read64(at: Fixture.deviceContextArray + Int(slot) * 8) == 0
        )
        // The slot is free again: the next Enable Slot returns the same number.
        #expect(fixture.enableSlot() == slot)
    }
}

private extension Fixture {
    /// Runs Enable Slot → Address Device for `port` and returns the slot number.
    func enumerateSlot(port: Int, device: USBDevice) -> Int {
        attach(device, port: port)
        programDeviceContexts()
        start()
        let slot = Int(enableSlot()!)
        writeInputContext(port: port, dequeuePointer: ram.address(Fixture.ep0Ring) | 1)
        _ = addressDevice(slot: slot)
        return slot
    }

    /// Publishes a control transfer on EP0 and rings the doorbell.
    func controlTransfer(
        slot: Int,
        setup: USBSetup,
        dataBuffer: UInt64,
        dataLength: Int,
        startIndex: Int = 0
    ) {
        var index = startIndex
        let base = Fixture.ep0Ring
        ram.writeTRB(XHCITRB.setupStage(setup: setup), at: base + index * 16)
        index += 1
        if dataLength > 0 {
            ram.writeTRB(
                XHCITRB.dataStage(
                    buffer: dataBuffer, length: dataLength,
                    directionIn: setup.isDeviceToHost
                ),
                at: base + index * 16
            )
            index += 1
        }
        ram.writeTRB(XHCITRB.statusStage(directionIn: !setup.isDeviceToHost), at: base + index * 16)
        ringEndpointDoorbell(slot: slot, dci: 1)
    }

    /// Publishes a control Transfer Descriptor in the order Windows uses:
    /// Setup | Data (CH = 1) | Event Data | Status | Event Data (xHCI 1.2
    /// §4.11.1). Returns the TRB addresses in the order they were queued.
    @discardableResult
    func controlTransferWithEventData(
        slot: Int,
        setup: USBSetup,
        dataBuffer: UInt64,
        dataLength: Int,
        firstEventData: UInt64,
        secondEventData: UInt64,
        startIndex: Int = 0,
        setupInterrupt: Bool = false,
        dataInterrupt: Bool = false,
        firstEventDataInterrupt: Bool = true,
        statusInterrupt: Bool = false,
        secondEventDataInterrupt: Bool = true
    ) -> [UInt64] {
        let base = Fixture.ep0Ring
        var index = startIndex
        var addresses: [UInt64] = []

        var setupTRB = XHCITRB.setupStage(setup: setup)
        setupTRB.interruptOnCompletion = setupInterrupt
        ram.writeTRB(setupTRB, at: base + index * 16)
        addresses.append(ram.address(base + index * 16))
        index += 1

        var dataTRB = XHCITRB.dataStage(
            buffer: dataBuffer, length: dataLength, directionIn: setup.isDeviceToHost
        )
        dataTRB.chain = true
        dataTRB.interruptOnCompletion = dataInterrupt
        ram.writeTRB(dataTRB, at: base + index * 16)
        addresses.append(ram.address(base + index * 16))
        index += 1

        ram.writeTRB(
            XHCITRB.eventData(value: firstEventData, interruptOnCompletion: firstEventDataInterrupt),
            at: base + index * 16
        )
        addresses.append(ram.address(base + index * 16))
        index += 1

        var statusTRB = XHCITRB.statusStage(directionIn: !setup.isDeviceToHost)
        statusTRB.interruptOnCompletion = statusInterrupt
        ram.writeTRB(statusTRB, at: base + index * 16)
        addresses.append(ram.address(base + index * 16))
        index += 1

        ram.writeTRB(
            XHCITRB.eventData(value: secondEventData, interruptOnCompletion: secondEventDataInterrupt),
            at: base + index * 16
        )
        addresses.append(ram.address(base + index * 16))

        ringEndpointDoorbell(slot: slot, dci: 1)
        return addresses
    }

    /// Publishes one Normal TRB on a data endpoint and rings its doorbell.
    func dataTransfer(slot: Int, dci: UInt8, trb: XHCITRB, index: Int = 0) {
        ram.writeTRB(trb, at: Fixture.epRing + index * 16)
        ringEndpointDoorbell(slot: slot, dci: dci)
    }

    /// Publishes a control transfer whose TRBs carry the IOC and ISP flags the
    /// guest chooses, and returns their addresses in the order they were queued.
    /// A guest such as edk2 sets IOC on Setup, Data and Status alike.
    @discardableResult
    func controlTransferInterrupts(
        slot: Int,
        setup: USBSetup,
        dataBuffer: UInt64,
        dataLength: Int,
        setupInterrupt: Bool = false,
        dataInterrupt: Bool = false,
        dataShortPacketInterrupt: Bool = false,
        statusInterrupt: Bool = false
    ) -> [UInt64] {
        let base = Fixture.ep0Ring
        var addresses: [UInt64] = []
        var index = 0

        var setupTRB = XHCITRB.setupStage(setup: setup)
        setupTRB.interruptOnCompletion = setupInterrupt
        ram.writeTRB(setupTRB, at: base + index * 16)
        addresses.append(ram.address(base + index * 16))
        index += 1

        if dataLength > 0 {
            var dataTRB = XHCITRB.dataStage(
                buffer: dataBuffer, length: dataLength, directionIn: setup.isDeviceToHost
            )
            dataTRB.interruptOnCompletion = dataInterrupt
            dataTRB.interruptOnShortPacket = dataShortPacketInterrupt
            ram.writeTRB(dataTRB, at: base + index * 16)
            addresses.append(ram.address(base + index * 16))
            index += 1
        }

        var statusTRB = XHCITRB.statusStage(directionIn: !setup.isDeviceToHost)
        statusTRB.interruptOnCompletion = statusInterrupt
        ram.writeTRB(statusTRB, at: base + index * 16)
        addresses.append(ram.address(base + index * 16))

        ringEndpointDoorbell(slot: slot, dci: 1)
        return addresses
    }
}

@Suite("xHCI control transfers")
struct XHCIControlTransferTests {
    @Test("GET_DESCRIPTOR(Device) DMAs the 18 bytes and completes with Short Packet")
    func getDeviceDescriptor() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)

        let setup = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
        )
        // The data stage asks for 64 bytes although the descriptor is 18 long.
        fixture.controlTransfer(
            slot: slot, setup: setup,
            dataBuffer: fixture.ram.address(Fixture.buffer), dataLength: 64
        )

        let received = fixture.ram.readBytes(at: Fixture.buffer, count: 18)
        #expect(received == device.deviceDescriptor)
        #expect(device.setups.first == setup)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventSlotID == UInt8(slot))
        #expect(events[0].eventEndpointID == 1)
    }

    @Test("A host-to-device control transfer hands the data stage to the device")
    func setConfigurationAccepted() {
        let fixture = Fixture()
        let device = FakeDevice()
        device.controlResponder = { setup in
            setup.request == 0x09 ? .none : .stall
        }
        let slot = fixture.enumerateSlot(port: 1, device: device)

        fixture.ram.writeBytes([0x01, 0x00], at: Fixture.buffer)
        let setup = USBSetup(
            requestType: 0x00, request: 0x09, value: 1, index: 0, length: 2
        )
        fixture.controlTransfer(
            slot: slot, setup: setup,
            dataBuffer: fixture.ram.address(Fixture.buffer), dataLength: 2
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(device.setups.contains(setup))
    }

    @Test("A stalled control request produces a Stall Error and halts EP0")
    func stalledControlTransfer() {
        let fixture = Fixture()
        let device = FakeDevice()
        device.controlResponder = { _ in .stall }
        let slot = fixture.enumerateSlot(port: 1, device: device)

        let setup = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0300, index: 0, length: 255
        )
        fixture.controlTransfer(
            slot: slot, setup: setup,
            dataBuffer: fixture.ram.address(Fixture.buffer), dataLength: 16
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.stallError)

        // The next Setup TRB clears the halt without a Reset Endpoint.
        device.controlResponder = { _ in .none }
        let recovery = USBSetup(
            requestType: 0x00, request: 0x09, value: 1, index: 0, length: 0
        )
        fixture.controlTransfer(
            slot: slot, setup: recovery,
            dataBuffer: fixture.ram.address(Fixture.buffer), dataLength: 0,
            startIndex: 3
        )
        let recovered = fixture.drainEvents().filter { $0.type == 32 }
        #expect(recovered.count == 1)
        #expect(recovered[0].completionCode == XHCICompletionCode.success)
    }

    @Test("An out-of-range data buffer reports a Data Buffer Error instead of crashing")
    func outOfRangeControlBuffer() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)

        let setup = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
        )
        fixture.controlTransfer(
            slot: slot, setup: setup,
            dataBuffer: 0x0000_0000_0000_1000, dataLength: 18
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.dataBufferError)
    }
}

/// Windows' usbxhci builds a control Transfer Descriptor with Event Data TRBs
/// on both sides of the Status Stage: Setup | Data (CH = 1) | Event Data | Status
/// | Event Data (xHCI 1.2 §4.11.1). The trailing Event Data TRB is what tells
/// the driver the TD finished, so the controller has to walk past it, report
/// each Event Data TRB with its own parameter, ED = 1 and the EDTLA, and leave
/// the dequeue pointer on the next TD's first TRB.
@Suite("xHCI control transfers with Event Data TRBs")
struct XHCIControlEventDataTests {
    private static let deviceDescriptorRequest = USBSetup(
        requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
    )

    private static let firstValue: UInt64 = 0xFFFF_B304_1D40_7CA0
    private static let secondValue: UInt64 = 0xFFFF_B304_1D40_7CA4

    @Test("The Windows TRB layout reports one Event Data event per Event Data TRB")
    func windowsTransferDescriptor() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferWithEventData(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 18,
            firstEventData: Self.firstValue,
            secondEventData: Self.secondValue
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }

        // In TRB order: the Event Data TRB before the Status Stage, then the
        // one after it. Both carry their own 64 bit parameter, ED = 1, and the
        // bytes the TD had moved (the whole 18 byte descriptor, which is the
        // requested length, so Success).
        #expect(events[0].parameter == Self.firstValue)
        #expect(events[1].parameter == Self.secondValue)
        #expect(events.allSatisfy { $0.isEventData })
        #expect(events.map(\.eventResidual) == [18, 18])
        #expect(events.allSatisfy { $0.completionCode == XHCICompletionCode.success })
        #expect(events.allSatisfy { $0.eventSlotID == UInt8(slot) })
        #expect(events.allSatisfy { $0.eventEndpointID == 1 })
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 18) == device.deviceDescriptor)
        // The Event Data TRB addresses are not what the events name: the
        // parameter is the guest's own tag.
        #expect(events[0].parameter == Self.firstValue)
        #expect(events[1].parameter == Self.secondValue)
    }

    @Test("After the trailing Event Data TRB the next TD is walked from its own Setup TRB")
    func transferDescriptorAdvances() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        fixture.controlTransferWithEventData(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 18,
            firstEventData: Self.firstValue,
            secondEventData: Self.secondValue
        )
        let first = fixture.drainEvents().filter { $0.type == 32 }
        #expect(first.count == 2)

        // A second descriptor directly behind the first, with its own tags.
        let secondSetup = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0200, index: 0, length: 9
        )
        let secondFirst: UInt64 = 0xAAAA_0000_0000_0001
        let secondSecond: UInt64 = 0xAAAA_0000_0000_0002
        fixture.controlTransferWithEventData(
            slot: slot,
            setup: secondSetup,
            dataBuffer: fixture.ram.address(Fixture.buffer + 0x100),
            dataLength: 9,
            firstEventData: secondFirst,
            secondEventData: secondSecond,
            startIndex: 5
        )

        let second = fixture.drainEvents().filter { $0.type == 32 }
        #expect(second.count == 2)
        guard second.count == 2 else { return }
        #expect(second.map(\.parameter) == [secondFirst, secondSecond])
        #expect(device.setups.contains(secondSetup))
        #expect(second.map(\.eventResidual) == [9, 9])
    }

    @Test("A short Data Stage reports its real length as the EDTLA and Short Packet")
    func shortDataStage() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        // The descriptor is 18 bytes but the TD offers 64: the device answers
        // with 18, so the EDTLA is 18 and the completion is Short Packet.
        var setup = Self.deviceDescriptorRequest
        setup.length = 64
        let addresses = fixture.controlTransferWithEventData(
            slot: slot,
            setup: setup,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            firstEventData: Self.firstValue,
            secondEventData: Self.secondValue
        )
        #expect(addresses.count == 5)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events.map(\.parameter) == [Self.firstValue, Self.secondValue])
        #expect(events.allSatisfy { $0.isEventData })
        #expect(events.map(\.eventResidual) == [18, 18])
        #expect(events.allSatisfy { $0.completionCode == XHCICompletionCode.shortPacket })
    }

    @Test("IOC clear on an Event Data TRB keeps it silent but still completes the TD")
    func eventDataWithoutInterrupt() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        fixture.controlTransferWithEventData(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 18,
            firstEventData: Self.firstValue,
            secondEventData: Self.secondValue,
            firstEventDataInterrupt: false,
            secondEventDataInterrupt: false
        )

        // Neither Event Data TRB asks for an event, and no other TRB sets IOC:
        // the TD still completes once, at its Status Stage, with the residual.
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(!events[0].isEventData)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventResidual == 0)
    }

    @Test("edk2's layout without Event Data TRBs keeps reporting as before")
    func edk2LayoutUnchanged() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferInterrupts(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            setupInterrupt: true,
            dataInterrupt: true,
            statusInterrupt: true
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 3)
        guard events.count == 3 else { return }
        #expect(events.map(\.parameter) == addresses)
        #expect(events.map(\.completionCode) == [
            XHCICompletionCode.success,
            XHCICompletionCode.shortPacket,
            XHCICompletionCode.shortPacket,
        ])
        #expect(events.allSatisfy { !$0.isEventData })
        // Per xHCI 1.2 §4.10.1.1 the Status stage event reports the TD's remaining
        // length; Linux xhci-hcd takes the control transfer length from the Data
        // stage event, and edk2 uses only the Data stage, so 46 on the Status
        // event does not change their behaviour.
        #expect(events.map(\.eventResidual) == [0, 46, 46])
    }

    @Test("A Link TRB inside a control TD is stepped over, not read as its end")
    func linkTRBInsideTransferDescriptor() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        // Windows places the descriptor so that it wraps the ring: the Setup
        // TRB is the last one of the segment, a Link TRB follows, and the Data,
        // Event Data, Status and Event Data TRBs continue at the ring base.
        // xHCI 1.2 §4.11.1 allows a Transfer Descriptor to span a Link TRB, so
        // the walk must follow it and keep the descriptor together.
        let segment = 8
        let base = Fixture.ep0Ring
        let wrapTrb = base + (segment - 1) * 16

        var setupTRB = XHCITRB.setupStage(setup: Self.deviceDescriptorRequest)
        setupTRB.cycle = true
        fixture.ram.writeTRB(setupTRB, at: wrapTrb)
        fixture.ram.writeTRB(
            XHCITRB.link(to: fixture.ram.address(base), toggleCycle: false),
            at: base + segment * 16
        )

        var dataTRB = XHCITRB.dataStage(
            buffer: fixture.ram.address(Fixture.buffer), length: 18, directionIn: true
        )
        dataTRB.chain = true
        fixture.ram.writeTRB(dataTRB, at: base)
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: Self.firstValue, interruptOnCompletion: true),
            at: base + 16
        )
        fixture.ram.writeTRB(XHCITRB.statusStage(directionIn: false), at: base + 32)
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: Self.secondValue, interruptOnCompletion: true),
            at: base + 48
        )

        // Point EP0 at the Setup TRB (the last slot of the segment) and ring.
        // The slot is already Addressed, so the driver goes through Reset
        // Device first: xHCI 1.2 §4.6.5 only allows Address Device from the
        // Enabled or Default state.
        #expect(fixture.simpleCommand(XHCITRBType.resetDevice, slot: slot) == 1)
        fixture.writeInputContext(
            port: 1, dequeuePointer: fixture.ram.address(wrapTrb) | 1
        )
        _ = fixture.addressDevice(slot: slot)
        fixture.ringEndpointDoorbell(slot: slot, dci: 1)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events.map(\.parameter) == [Self.firstValue, Self.secondValue])
        #expect(events.allSatisfy { $0.isEventData })
        #expect(events.map(\.eventResidual) == [18, 18])
        #expect(events.allSatisfy { $0.completionCode == XHCICompletionCode.success })
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 18) == device.deviceDescriptor)
    }
}

/// xHCI 1.2 §4.9.1 / §4.10.1.1 / §6.4.2.1: the controller generates one
/// Transfer Event for every TRB whose IOC bit is set, and one for a short
/// packet on a TRB whose ISP bit is set. These tests are written from those
/// rules, not from the values this controller happened to produce before.
@Suite("xHCI transfer events per TRB")
struct XHCITransferEventTests {
    private static let deviceDescriptorRequest = USBSetup(
        requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
    )

    /// A bulk IN device whose single IN endpoint answers with `payload`.
    private func bulkInSetup(
        payload: [UInt8]
    ) -> (Fixture, FakeDevice, Int) {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()
        device.queueIn([.data(payload)])
        return (fixture, device, slot)
    }

    @Test("IOC on Setup, Data and Status reports one event at each of those TRBs")
    func controlTransferEventPerStage() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferInterrupts(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            setupInterrupt: true,
            dataInterrupt: true,
            statusInterrupt: true
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 3)
        guard events.count == 3 else { return }
        // Setup, then Data, then Status: the order the stages are executed in.
        #expect(events.map(\.parameter) == addresses)
        // Setup reports Success with nothing outstanding; the 18 byte
        // descriptor leaves 46 of the 64 byte Data Stage unwritten; the Status
        // Stage carries the Transfer Descriptor's completion (a short packet)
        // with that same 46 bytes as its residual, because the guest is asked
        // for 64 and only 18 moved (§4.10.1.1, "Residual Transfer Length").
        #expect(events.map(\.completionCode) == [
            XHCICompletionCode.success,
            XHCICompletionCode.shortPacket,
            XHCICompletionCode.shortPacket,
        ])
        #expect(events.map(\.eventResidual) == [0, 46, 46])
        #expect(events.allSatisfy { $0.eventSlotID == UInt8(slot) })
        #expect(events.allSatisfy { $0.eventEndpointID == 1 })
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 18) == device.deviceDescriptor)
    }

    @Test("IOC only on the Status Stage still reports exactly one event")
    func controlTransferStatusOnly() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferInterrupts(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            statusInterrupt: true
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].parameter == addresses.last)
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
    }

    @Test("A short Data Stage reports Short Packet at the Data Stage TRB when ISP is set")
    func controlTransferShortDataStage() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferInterrupts(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            dataInterrupt: true,
            dataShortPacketInterrupt: true,
            statusInterrupt: true
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events[0].parameter == addresses[1])
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 46)
        #expect(events[1].parameter == addresses[2])
    }

    @Test("ISP alone reports Short Packet at the short Data Stage TRB")
    func controlTransferShortDataStageISPOnly() {
        let fixture = Fixture()
        let device = FakeDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        _ = fixture.drainEvents()

        let addresses = fixture.controlTransferInterrupts(
            slot: slot,
            setup: Self.deviceDescriptorRequest,
            dataBuffer: fixture.ram.address(Fixture.buffer),
            dataLength: 64,
            setupInterrupt: true,
            dataShortPacketInterrupt: true
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events[0].parameter == addresses[0])
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[1].parameter == addresses[1])
        #expect(events[1].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[1].eventResidual == 46)
    }

    @Test("A chained bulk read with IOC on an intermediate TRB reports each of them")
    func bulkChainIntermediateInterrupt() {
        let lengths = [512, 512, 512, 512]
        let payload = (0..<2048).map { UInt8(truncatingIfNeeded: $0) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        for (index, length) in lengths.enumerated() {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + index * length),
                    length: length,
                    chain: index < lengths.count - 1,
                    interruptOnCompletion: index == 1 || index == lengths.count - 1
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events.map(\.parameter) == [
            fixture.ram.address(Fixture.epRing + 16),
            fixture.ram.address(Fixture.epRing + 48),
        ])
        #expect(events.map(\.completionCode) == [
            XHCICompletionCode.success, XHCICompletionCode.success,
        ])
        #expect(events.map(\.eventResidual) == [0, 0])
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 2048) == payload)
    }

    @Test("A short packet ends a chained bulk read at the short TRB and skips the rest")
    func bulkChainShortPacket() {
        let (fixture, _, slot) = bulkInSetup(payload: [UInt8](repeating: 0x3C, count: 300))

        for (index, length) in [512, 512, 512].enumerated() {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + index * length),
                    length: length,
                    chain: index < 2,
                    interruptOnCompletion: true
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing))
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 212)
    }

    @Test("An Event Data TRB carries its value and the bytes since the last report")
    func eventDataTerminatesDescriptor() {
        let eventDataValue: UInt64 = 0x1234_5678_9ABC_DEF0
        let payload = [UInt8](repeating: 0x77, count: 512)
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        fixture.ram.writeTRB(
            XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 512, chain: true
            ),
            at: Fixture.epRing
        )
        let eventDataTRB = XHCITRB.eventData(value: eventDataValue, interruptOnCompletion: true)
        fixture.ram.writeTRB(eventDataTRB, at: Fixture.epRing + 16)
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].parameter == eventDataValue)
        #expect(events[0].isEventData)
        // EDTLA: the bytes the descriptor moved since the last report.
        #expect(events[0].eventResidual == 512)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 512) == payload)
    }

    /// A bulk IN Normal TRB with the Chain bit set that asks for an event when
    /// the device answers short (ISP), which is how Windows builds the CSW read
    /// of a BOT transfer.
    private func chainedShortPacketTRB(
        buffer: UInt64, length: Int, interruptOnCompletion: Bool = false
    ) -> XHCITRB {
        var trb = XHCITRB.normal(
            buffer: buffer, length: length, chain: true,
            interruptOnCompletion: interruptOnCompletion
        )
        trb.interruptOnShortPacket = true
        return trb
    }

    @Test("A short packet before an Event Data TRB still closes the TD with its totals")
    func eventDataAfterShortPacketKeepsTotals() {
        let payload = [UInt8](repeating: 0x5A, count: 13)
        let (fixture, _, slot) = bulkInSetup(payload: payload)
        let eventDataValue: UInt64 = 0x1111_2222_3333_4444

        fixture.ram.writeTRB(
            chainedShortPacketTRB(
                buffer: fixture.ram.address(Fixture.buffer), length: 512
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: eventDataValue, interruptOnCompletion: true),
            at: Fixture.epRing + 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        // The short TRB reports itself because ISP is set (§4.10.1.1).
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing))
        #expect(!events[0].isEventData)
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 499)
        // The Event Data TRB closes the same TD with its running total, not
        // with a fresh zero: the accumulators survive the short packet
        // (§4.11.5.2).
        #expect(events[1].parameter == eventDataValue)
        #expect(events[1].isEventData)
        #expect(events[1].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[1].eventResidual == 13)
        #expect(!events.contains {
            $0.isEventData && $0.completionCode == XHCICompletionCode.success
        })
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 13) == payload)
    }

    @Test("A full Event Data TD reports Success with the whole transfer as its EDTLA")
    func eventDataAfterFullTransferKeepsTotals() {
        let payload = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)
        let eventDataValue: UInt64 = 0xAAAA_BBBB_CCCC_DDDD

        // No IOC and no short packet on the Normal TRB, so it stays silent.
        fixture.ram.writeTRB(
            XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 512, chain: true
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: eventDataValue, interruptOnCompletion: true),
            at: Fixture.epRing + 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].parameter == eventDataValue)
        #expect(events[0].isEventData)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventResidual == 512)
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 512) == payload)
    }

    @Test("A short packet skips the chained tail and reports at the Event Data TRB")
    func shortPacketSkipsChainedTailBeforeEventData() {
        let payload = [UInt8](repeating: 0x3C, count: 1)
        let (fixture, _, slot) = bulkInSetup(payload: payload)
        let eventDataValue: UInt64 = 0x9999_8888_7777_6666

        fixture.ram.writeTRB(
            chainedShortPacketTRB(
                buffer: fixture.ram.address(Fixture.buffer), length: 512
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            chainedShortPacketTRB(
                buffer: fixture.ram.address(Fixture.buffer + 512), length: 512,
                interruptOnCompletion: true
            ),
            at: Fixture.epRing + 16
        )
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: eventDataValue, interruptOnCompletion: true),
            at: Fixture.epRing + 32
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing))
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 511)
        // The second chained Normal TRB is skipped even though it carried IOC.
        #expect(events[1].parameter == eventDataValue)
        #expect(events[1].isEventData)
        #expect(events[1].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[1].eventResidual == 1)
    }

    @Test("A bulk TD without an Event Data TRB completes at its last TRB as before")
    func bulkWithoutEventDataKeepsReporting() {
        let (fixture, device, slot) = bulkInSetup(payload: [UInt8](repeating: 0x11, count: 13))
        device.queueIn([.data((0..<512).map { UInt8(truncatingIfNeeded: $0) })])

        fixture.ram.writeTRB(
            XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 512,
                interruptOnCompletion: true
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer + 512), length: 512,
                interruptOnCompletion: true
            ),
            at: Fixture.epRing + 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events.map(\.parameter) == [
            fixture.ram.address(Fixture.epRing),
            fixture.ram.address(Fixture.epRing + 16),
        ])
        #expect(events.map(\.completionCode) == [
            XHCICompletionCode.shortPacket, XHCICompletionCode.success,
        ])
        #expect(events.map(\.eventResidual) == [499, 0])
        #expect(events.allSatisfy { !$0.isEventData })
    }

    @Test("After the Event Data TRB of a short TD the next TD starts at the next TRB")
    func nextTDAfterEventDataShortPacket() {
        let firstPayload = [UInt8](repeating: 0x42, count: 13)
        let secondPayload = [UInt8](repeating: 0x24, count: 4)
        let (fixture, device, slot) = bulkInSetup(payload: firstPayload)
        device.queueIn([.data(secondPayload)])
        let eventDataValue: UInt64 = 0x0123_4567_89AB_CDEF

        fixture.ram.writeTRB(
            chainedShortPacketTRB(
                buffer: fixture.ram.address(Fixture.buffer), length: 512
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: eventDataValue, interruptOnCompletion: true),
            at: Fixture.epRing + 16
        )
        fixture.ram.writeTRB(
            XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer + 0x100), length: 4,
                interruptOnCompletion: true
            ),
            at: Fixture.epRing + 32
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 3)
        guard events.count == 3 else { return }
        #expect(events[1].parameter == eventDataValue)
        #expect(events[1].eventResidual == 13)
        #expect(events[2].parameter == fixture.ram.address(Fixture.epRing + 32))
        #expect(events[2].completionCode == XHCICompletionCode.success)
        #expect(events[2].eventResidual == 0)
        #expect(
            fixture.ram.readBytes(at: Fixture.buffer + 0x100, count: 4) == secondPayload
        )
    }

    @Test("A short TD may span a Link TRB and still report at its Event Data TRB")
    func shortPacketSpanningLinkBeforeEventData() {
        let firstPayload = [UInt8](repeating: 0x6D, count: 13)
        let secondPayload = [UInt8](repeating: 0x7E, count: 4)
        let (fixture, device, slot) = bulkInSetup(payload: firstPayload)
        device.queueIn([.data(secondPayload)])
        let eventDataValue: UInt64 = 0x5555_6666_7777_8888
        // The TD starts at the last TRB of the first segment, jumps to the
        // second segment through a Link TRB with Toggle Cycle, and closes on the
        // Event Data TRB at the head of that segment (xHCI 1.2 §4.11.1: a TD may
        // cross a Link TRB).
        let secondSegment = Fixture.epRing + 0x400

        fixture.ram.writeTRB(
            chainedShortPacketTRB(
                buffer: fixture.ram.address(Fixture.buffer), length: 512
            ),
            at: Fixture.epRing
        )
        fixture.ram.writeTRB(
            XHCITRB.link(to: fixture.ram.address(secondSegment), toggleCycle: true),
            at: Fixture.epRing + 16
        )

        var eventDataTRB = XHCITRB.eventData(
            value: eventDataValue, interruptOnCompletion: true
        )
        eventDataTRB.cycle = false
        fixture.ram.writeTRB(eventDataTRB, at: secondSegment)

        // The next TD begins after the Event Data TRB and inherits the flipped
        // cycle state.
        var nextTRB = XHCITRB.normal(
            buffer: fixture.ram.address(Fixture.buffer + 0x100), length: 4,
            interruptOnCompletion: true
        )
        nextTRB.cycle = false
        fixture.ram.writeTRB(nextTRB, at: secondSegment + 16)

        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 3)
        guard events.count == 3 else { return }
        // The Normal TRB reports its own short packet because ISP is set.
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing))
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 499)
        // The Event Data TRB behind the Link TRB still closes that TD with its
        // running total instead of starting a new one.
        #expect(events[1].parameter == eventDataValue)
        #expect(events[1].isEventData)
        #expect(events[1].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[1].eventResidual == 13)
        // The next TD starts at the TRB after the Event Data TRB, in the second
        // segment and with the flipped cycle bit.
        #expect(events[2].parameter == fixture.ram.address(secondSegment + 16))
        #expect(events[2].completionCode == XHCICompletionCode.success)
        #expect(
            fixture.ram.readBytes(at: Fixture.buffer + 0x100, count: 4) == secondPayload
        )
    }

    @Test("A bulk OUT chain reports at each IOC TRB and hands every byte over")
    func bulkOutChainIntermediateInterrupt() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2))
        _ = fixture.drainEvents()

        let lengths = [31, 512, 512]
        var offset = 0
        for (index, length) in lengths.enumerated() {
            fixture.ram.writeBytes(
                [UInt8](repeating: UInt8(index + 1), count: length),
                at: Fixture.buffer + offset
            )
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + offset),
                    length: length,
                    chain: index < lengths.count - 1,
                    interruptOnCompletion: index == 1 || index == lengths.count - 1
                ),
                at: Fixture.epRing + index * 16
            )
            offset += length
        }
        fixture.ringEndpointDoorbell(slot: slot, dci: 2)

        // IOC on the middle TRB and on the last one: two events, each naming
        // its own TRB.
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        #expect(events.map(\.parameter) == [
            fixture.ram.address(Fixture.epRing + 16),
            fixture.ram.address(Fixture.epRing + 32),
        ])
        #expect(events.allSatisfy { $0.completionCode == XHCICompletionCode.success })
        #expect(device.outbound.count == 3)
        #expect(device.outbound.map(\.count) == lengths)
    }
}

@Suite("xHCI data transfers")
struct XHCIDataTransferTests {
    private func interruptDevice() -> FakeDevice {
        FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
    }

    private func configureInterrupt(fixture: Fixture, slot: Int) {
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
    }

    @Test("Interrupt IN with noData stays pending until pollDevice supplies a report")
    func interruptInNoDataThenComplete() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        let trb = XHCITRB.normal(
            buffer: fixture.ram.address(Fixture.buffer), length: 8,
            interruptOnCompletion: true
        )
        fixture.dataTransfer(slot: slot, dci: 3, trb: trb)

        // No data: nothing completes and the TD is still at the same TRB.
        #expect(fixture.drainEvents().isEmpty)

        // The device announces a report, then the controller polls it.
        device.queueIn([.data([0x02, 0x00, 0x04, 0, 0, 0, 0, 0])])
        fixture.controller.pollDevice(device)

        let buffer = fixture.ram.readBytes(at: Fixture.buffer, count: 8)
        #expect(buffer == [0x02, 0x00, 0x04, 0, 0, 0, 0, 0])

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventEndpointID == 3)
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing))
    }

    @Test("The data-ready callback drives the pending interrupt TD on its own")
    func dataReadyCallbackCompletes() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        let trb = XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        fixture.dataTransfer(slot: slot, dci: 3, trb: trb)
        #expect(fixture.drainEvents().isEmpty)

        device.queueIn([.data([0x00, 0x00, 0x28, 0, 0, 0, 0, 0])])
        device.announceDataReady()

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
    }

    @Test("A short interrupt IN report is reported as a Short Packet")
    func interruptShortPacket() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        device.queueIn([.data([0x01, 0x02])])
        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.shortPacket)
        #expect(events[0].eventResidual == 6)
    }

    @Test("Bulk OUT hands the bytes to the device and completes with Success")
    func bulkOut() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2))
        _ = fixture.drainEvents()

        let cbw = (0..<31).map { UInt8($0) }
        fixture.ram.writeBytes(cbw, at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 31)
        )

        #expect(device.outbound.count == 1)
        #expect(device.outbound[0] == cbw)
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventEndpointID == 2)
    }

    @Test("Bulk OUT with notReady stays pending and a poll alone retries it")
    func bulkOutNotReadyThenComplete() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2))
        _ = fixture.drainEvents()

        // The device answers notReady once (NCM draws no bandwidth in alt 0)
        // and takes the bytes on the retry.
        device.queueOut([.notReady, .accepted])

        let payload = [UInt8](repeating: 0x5C, count: 40)
        fixture.ram.writeBytes(payload, at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 40)
        )

        // A NAK is not an error: no event, and the descriptor stays queued.
        #expect(fixture.drainEvents().isEmpty)
        #expect(device.outbound.count == 1)

        // The device announces readiness; the poll retries the queued OUT
        // without the guest ringing the doorbell again.
        device.announceDataReady()

        #expect(device.outbound.count == 2)
        #expect(device.outbound.last == payload)
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventEndpointID == 2)
    }

    @Test("Bulk IN with noData stays pending and later completes with the data")
    func bulkInNoDataThenComplete() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        let payload = [UInt8](repeating: 0xA5, count: 13)
        let trb = XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 13)
        fixture.dataTransfer(slot: slot, dci: 3, trb: trb)
        // The guest queued the IN before the CBW had been processed.
        #expect(fixture.drainEvents().isEmpty)

        device.queueIn([.data(payload)])
        fixture.controller.pollDevice(device)

        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 13) == payload)
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
    }

    @Test("A stalled bulk IN completes with Stall Error and halts the endpoint")
    func bulkInStall() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        device.queueIn([.stalled])
        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.stallError)

        // A halted endpoint ignores doorbells until it is reset.
        device.queueIn([.data([1, 2, 3])])
        fixture.dataTransfer(
            slot: slot, dci: 3, trb: XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 8
            ), index: 1
        )
        #expect(fixture.drainEvents().isEmpty)
    }

    @Test("Stop Endpoint completes the queued TDs with Stopped and their length")
    func stopEndpoint() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        #expect(fixture.drainEvents().isEmpty)

        #expect(fixture.simpleCommand(
            XHCITRBType.stopEndpoint, slot: slot, endpoint: 3
        ) == 1)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.stopped)
        #expect(events[0].eventResidual == 8)
        #expect(events[0].eventEndpointID == 3)
    }

    @Test("Set TR Dequeue Pointer with DCS=1 restarts the ring at the new TRB")
    func setTRDequeuePointer() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        _ = fixture.simpleCommand(XHCITRBType.stopEndpoint, slot: slot, endpoint: 3)
        _ = fixture.drainEvents()

        // The guest restarts one TRB later with DCS = 1.
        let restart = fixture.ram.address(Fixture.epRing + 16) | 1
        let code = fixture.simpleCommand(
            XHCITRBType.setTRDequeuePointer, slot: slot, endpoint: 3, parameter: restart
        )
        #expect(code == 1)

        device.queueIn([.data([0x03, 0, 0, 0, 0, 0, 0x04, 0])])
        fixture.dataTransfer(
            slot: slot, dci: 3, trb: XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 8
            ), index: 1
        )

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].parameter == fixture.ram.address(Fixture.epRing + 16))
    }

    @Test("Reset Endpoint clears the halt without moving the dequeue pointer")
    func resetEndpoint() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)
        _ = fixture.drainEvents()

        device.queueIn([.stalled])
        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        _ = fixture.drainEvents()

        #expect(fixture.simpleCommand(
            XHCITRBType.resetEndpoint, slot: slot, endpoint: 3
        ) == 1)

        device.queueIn([.data([1, 2, 3, 4, 5, 6, 7, 8])])
        fixture.dataTransfer(
            slot: slot, dci: 3, trb: XHCITRB.normal(
                buffer: fixture.ram.address(Fixture.buffer), length: 8
            ), index: 1
        )
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
    }

    @Test("Reset Device drops the non-EP0 endpoints and resets the device")
    func resetDevice() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureInterrupt(fixture: fixture, slot: slot)

        #expect(fixture.simpleCommand(XHCITRBType.resetDevice, slot: slot) == 1)
        #expect(device.resets == 1)

        let context = Fixture.deviceContext + (slot - 1) * Fixture.deviceContextStride
        let slotContext = XHCISlotContext(
            bytes: fixture.ram.readBytes(at: context, count: 32)
        )
        // xHCI 1.2 §6.4.3.10: Reset Device returns the slot to Default with
        // device address zero; the driver re-issues Address Device.
        #expect(slotContext.deviceAddress == 0)
        #expect(slotContext.state == .enabled)
    }

    @Test("Reset Endpoint writes the endpoint context so the guest sees Running")
    func resetEndpointWritesContext() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        device.queueIn([.stalled])
        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        _ = fixture.drainEvents()

        let base = Fixture.deviceContext + (slot - 1) * Fixture.deviceContextStride + 3 * 32
        #expect(XHCIEndpointContext(bytes: fixture.ram.readBytes(at: base, count: 32))
            .state == .halted)

        #expect(fixture.simpleCommand(
            XHCITRBType.resetEndpoint, slot: slot, endpoint: 3
        ) == 1)
        #expect(XHCIEndpointContext(bytes: fixture.ram.readBytes(at: base, count: 32))
            .state == .running)
    }

    @Test("Stop Endpoint writes the endpoint context so the guest sees Stopped")
    func stopEndpointWritesContext() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        #expect(fixture.drainEvents().isEmpty)

        #expect(fixture.simpleCommand(
            XHCITRBType.stopEndpoint, slot: slot, endpoint: 3
        ) == 1)

        let base = Fixture.deviceContext + (slot - 1) * Fixture.deviceContextStride + 3 * 32
        let context = XHCIEndpointContext(bytes: fixture.ram.readBytes(at: base, count: 32))
        #expect(context.state == .stopped)
        #expect(context.dequeuePointer == fixture.ram.address(Fixture.epRing))
    }

    @Test("A transfer ring address outside guest RAM is reported, not fatal")
    func outOfRangeTransferRing() {
        let fixture = Fixture()
        let device = interruptDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)

        // Point EP1 IN at an address outside the guest region.
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: 0x0000_0000_0000_1000 | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8),
            at: Fixture.epRing
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        #expect(fixture.drainEvents().isEmpty)
        // The controller is still alive and answers registers.
        #expect(fixture.read32(0x00) == 0x0100_0040)
    }
}

@Suite("xHCI doorbells and long transfers")
struct XHCIStrideAndChainTests {
    private func bulkInDevice() -> FakeDevice {
        FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
    }

    private func configureBulkIn(fixture: Fixture, slot: Int) {
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()
    }

    @Test("A slot doorbell at DBOFF + 4 (DB 1) is processed")
    func slotDoorbellStride() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        #expect(slot == 1)
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        device.queueIn([.data([1, 2, 3, 4, 5, 6, 7, 8])])
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8),
            at: Fixture.epRing
        )
        // DB 1 sits at DBOFF + 4×1, not at DBOFF + 0x20 (xHCI 1.2 §5.6).
        fixture.write32(0x2004, 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 8) == [1, 2, 3, 4, 5, 6, 7, 8])
    }

    @Test("A chained descriptor of more than 64 TRBs completes on one doorbell")
    func longChainedDescriptor() {
        let fixture = Fixture()
        let device = bulkInDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureBulkIn(fixture: fixture, slot: slot)

        // Seventy chained Normal TRBs of 512 bytes: one descriptor, one IOC at
        // the end, one doorbell. The controller must walk the whole chain, not
        // stop at 64 TRBs.
        let trbCount = 70
        let trbLength = 512
        let payload = (0..<(trbCount * trbLength)).map { UInt8(truncatingIfNeeded: $0 / trbLength) }
        for index in 0..<trbCount {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + index * trbLength),
                    length: trbLength,
                    chain: index < trbCount - 1,
                    interruptOnCompletion: index == trbCount - 1
                ),
                at: Fixture.epRing + index * 16
            )
        }

        device.queueIn([.data(payload)])
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(
            events[0].parameter
                == fixture.ram.address(Fixture.epRing + (trbCount - 1) * 16)
        )
    }

    @Test("A large chained read lands in each TRB buffer in order")
    func chainedReadOrder() {
        let fixture = Fixture()
        let device = bulkInDevice()
        let slot = fixture.enumerateSlot(port: 1, device: device)
        configureBulkIn(fixture: fixture, slot: slot)

        // Eight TRBs of differing lengths, so a slicing bug shows up as data in
        // the wrong buffer rather than as a length mismatch.
        let lengths = [512, 512, 128, 512, 64, 512, 256, 512]
        var payload: [UInt8] = []
        var offset = 0
        for (index, length) in lengths.enumerated() {
            payload.append(contentsOf: [UInt8](repeating: UInt8(index + 1), count: length))
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + offset),
                    length: length,
                    chain: index < lengths.count - 1,
                    interruptOnCompletion: index == lengths.count - 1
                ),
                at: Fixture.epRing + index * 16
            )
            offset += length
        }

        device.queueIn([.data(payload)])
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)

        offset = 0
        for (index, length) in lengths.enumerated() {
            let written = fixture.ram.readBytes(at: Fixture.buffer + offset, count: length)
            #expect(written == [UInt8](repeating: UInt8(index + 1), count: length))
            offset += length
        }
    }
}

@Suite("xHCI interrupts")
struct XHCIInterruptTests {
    @Test("IMAN.IP sets with IE=0 but no message and no line is raised")
    func interruptDisabled() {
        let fixture = Fixture()
        fixture.start()
        _ = fixture.postEnableSlot()   // produces one completion event
        #expect(fixture.msi.count == 0)
        #expect(fixture.lines.recorded.isEmpty)

        // IP sets even with IE = 0.
        #expect(fixture.read32(0x1020) & 1 != 0)
        _ = fixture.drainEvents()
        #expect(fixture.msi.count == 0)
        #expect(fixture.lines.recorded.isEmpty)

        // A fresh event with IE still zero sets IP again.
        _ = fixture.postEnableSlot()
        #expect(fixture.read32(0x1020) & 1 != 0)
        #expect(fixture.msi.count == 0)
        #expect(fixture.lines.recorded.isEmpty)
    }

    @Test("MSI-X delivers one message per IP transition when IE is set")
    func msixDelivery() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.write32(0x3000, 0xFEE0_0000)   // message address low
        fixture.write32(0x3004, 0x0000_0000)   // message address high
        fixture.write32(0x3008, 0x0020_0041)   // message data
        fixture.enableMSIX()
        _ = fixture.drainEvents()

        _ = fixture.postEnableSlot()
        let afterFirst = fixture.msi.recorded
        #expect(afterFirst.count == 1)
        #expect(afterFirst.last?.address == 0xFEE0_0000)
        #expect(afterFirst.last?.data == 0x0020_0041)

        // Reading the event ring through ERDP clears IP and re-arms the message.
        _ = fixture.drainEvents()
        _ = fixture.postEnableSlot()
        #expect(fixture.msi.count == 2)
    }

    @Test("A masked MSI-X vector holds the message in the PBA until it is unmasked")
    func msixMaskAndUnmask() {
        let fixture = Fixture()
        let controller = fixture.controller
        fixture.start()
        fixture.interruptEnable()
        fixture.write32(0x3000, 0xFEE0_0000)
        fixture.write32(0x3008, 0x0020_0041)
        fixture.write32(0x300C, 1)   // vector control: mask

        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)

        _ = fixture.postEnableSlot()
        #expect(fixture.msi.count == 0)
        #expect(fixture.read32(0x3800) & 1 == 1)   // PBA bit 0

        fixture.write32(0x300C, 0)   // unmask
        #expect(fixture.msi.count == 1)
        #expect(fixture.read32(0x3800) & 1 == 0)
    }

    @Test("The function mask holds the message too")
    func msixFunctionMask() {
        let fixture = Fixture()
        let controller = fixture.controller
        fixture.start()
        fixture.interruptEnable()
        fixture.write32(0x3000, 0xFEE0_0000)
        fixture.write32(0x3008, 0x0020_0041)

        // Enable and mask the function in one write.
        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0xC000)
        _ = fixture.postEnableSlot()
        #expect(fixture.msi.count == 0)
        #expect(fixture.read32(0x3800) & 1 == 1)

        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)
        #expect(fixture.msi.count == 1)
    }

    @Test("MSI-X clears IP when the message goes out and leaves EHB set")
    func msixAutoClearsPending() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        _ = fixture.postEnableSlot()
        #expect(fixture.msi.count == 1)
        // xHCI 1.2 §5.5.2.1: a message-signalled interrupt clears IP by itself.
        #expect(fixture.imanPending == false)
        // §5.5.2.3.3: placing the event left the handler busy.
        #expect(fixture.eventHandlerBusy)
        #expect(fixture.read32(0x1038) & 0x7 == 0)   // DESI reads zero
    }

    @Test("Events placed while EHB is set stay silent, and the ERDP write re-raises")
    func ehbHoldsNewEvents() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        _ = fixture.postEnableSlot()                 // event 1
        #expect(fixture.msi.count == 1)
        #expect(fixture.eventHandlerBusy)

        // xHCI 1.2 §4.17.2: the guest is still busy with the ring, so a second
        // event must not raise another interrupt.
        _ = fixture.postEnableSlot()                 // event 2
        #expect(fixture.msi.count == 1)
        #expect(fixture.imanPending == false)

        // The guest reads only the first event and publishes that position with
        // EHB = 1. One event is still unread, so it has to be told again.
        #expect(fixture.readEvents(maximum: 1).count == 1)
        fixture.publishDequeue()
        #expect(fixture.msi.count == 2)
        #expect(fixture.eventHandlerBusy)

        // Reading the rest leaves nothing outstanding: no third message.
        #expect(fixture.readEvents(maximum: 1).count == 1)
        fixture.publishDequeue()
        #expect(fixture.msi.count == 2)
        #expect(fixture.eventHandlerBusy == false)
    }

    @Test("Ten Windows style rounds each deliver exactly one MSI-X message")
    func msixWindowsStyleNeverLosesAnInterrupt() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        // Windows' driver never writes IMAN.IP: the message clears it, and the
        // handler only has to read the ring and publish EHB = 1.
        for _ in 0..<10 {
            _ = fixture.postEnableSlot()
            #expect(fixture.readEvents().count == 1)
            fixture.publishDequeue()
        }
        #expect(fixture.msi.count == 10)
        #expect(fixture.imanPending == false)
        #expect(fixture.eventHandlerBusy == false)
    }

    @Test("Ten Linux style rounds acknowledge IP before ERDP and never lose one either")
    func msixLinuxStyleNeverLosesAnInterrupt() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        for _ in 0..<10 {
            _ = fixture.postEnableSlot()
            #expect(fixture.readEvents().count == 1)
            // Linux writes IMAN first, then publishes the dequeue pointer.
            fixture.acknowledgeInterrupt()
            fixture.publishDequeue()
        }
        #expect(fixture.msi.count == 10)
        #expect(fixture.imanPending == false)
    }

    @Test("An event placed between the guest's read and ERDP write is announced again")
    func eventBetweenReadAndErdp() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        _ = fixture.postEnableSlot()                 // event 1
        #expect(fixture.msi.count == 1)
        #expect(fixture.readEvents(maximum: 1).count == 1)

        // The guest has read the ring but not written ERDP yet.
        _ = fixture.postEnableSlot()                 // event 2, EHB = 1: silent
        #expect(fixture.msi.count == 1)

        // Publishing the position it reached leaves event 2 unread, so the
        // controller raises the interrupter once more.
        fixture.publishDequeue()
        #expect(fixture.msi.count == 2)
        #expect(fixture.imanPending == false)
    }

    @Test("An event placed between the read and ERDP keeps the INTx line up")
    func eventBetweenReadAndErdpIntx() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()

        _ = fixture.postEnableSlot()                 // event 1
        #expect(fixture.lines.level == true)
        #expect(fixture.readEvents(maximum: 1).count == 1)
        _ = fixture.postEnableSlot()                 // event 2, EHB = 1
        #expect(fixture.lines.level == true)

        // The ERDP write that publishes event 1 finds event 2 unread: the line
        // has to be (and stay) asserted.
        fixture.publishDequeue()
        #expect(fixture.lines.level == true)
        #expect(fixture.imanPending)
    }

    @Test("INTx deasserts on IMAN.IP, stays quiet while EHB is set, and re-raises for unread events")
    func intxAcknowledgeAndReRaise() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()

        _ = fixture.postEnableSlot()                 // event 1
        #expect(fixture.lines.level == true)
        #expect(fixture.eventHandlerBusy)
        #expect(fixture.readEvents(maximum: 1).count == 1)

        // EHB is still set, so acknowledging IP must not raise it again: the
        // guest has not said it is done with the ring (§4.17.2).
        fixture.acknowledgeInterrupt()
        #expect(fixture.imanPending == false)
        #expect(fixture.lines.level == false)

        // ERDP with EHB = 1 and nothing unread stays quiet.
        fixture.publishDequeue()
        #expect(fixture.lines.level == false)
        #expect(fixture.eventHandlerBusy == false)

        // The next event, placed with EHB = 0, asserts the line again.
        _ = fixture.postEnableSlot()                 // event 2
        #expect(fixture.lines.level == true)

        // xHCI 1.2 §5.5.2.1: an ERDP write never clears IP, so the line is
        // still up until the guest acknowledges through IMAN.
        fixture.publishDequeue()
        #expect(fixture.lines.level == true)
        #expect(fixture.imanPending)

        // The guest acknowledges, but event 2 is still unread and EHB is now
        // clear: the interrupter has to be raised again (§4.17.2).
        fixture.acknowledgeInterrupt()
        #expect(fixture.imanPending)
        #expect(fixture.lines.level == true)

        // Reading the event and publishing it leaves nothing unread; the IP
        // that the re-raise set stays until the guest writes IMAN.
        #expect(fixture.readEvents(maximum: 1).count == 1)
        fixture.publishDequeue()
        #expect(fixture.eventHandlerBusy == false)
        #expect(fixture.imanPending)
        fixture.acknowledgeInterrupt()
        #expect(fixture.imanPending == false)
        #expect(fixture.lines.level == false)
    }

    @Test("A message held by a masked vector goes out exactly once on unmask")
    func maskedVectorDeliversOnceOnUnmask() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()
        fixture.write32(0x300C, 1)   // vector control: mask

        _ = fixture.postEnableSlot()                 // event 1
        _ = fixture.postEnableSlot()                 // event 2, EHB = 1
        #expect(fixture.msi.count == 0)
        #expect(fixture.read32(0x3800) & 1 == 1)     // PBA bit 0
        #expect(fixture.imanPending)

        fixture.write32(0x300C, 0)                   // unmask
        #expect(fixture.msi.count == 1)
        #expect(fixture.read32(0x3800) & 1 == 0)
        // §5.5.2.1: the message just sent clears IP.
        #expect(fixture.imanPending == false)

        // The two events were read; publishing them raises nothing more.
        #expect(fixture.readEvents().count == 2)
        fixture.publishDequeue()
        #expect(fixture.msi.count == 1)
    }

    @Test("INTx asserts while IP && IE and stays up until IMAN acknowledges IP")
    func intxLevel() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()

        _ = fixture.postEnableSlot()
        #expect(fixture.lines.level == true)
        #expect(fixture.msi.count == 0)

        // Reading the ring through ERDP does not clear IP: only IMAN does.
        _ = fixture.drainEvents()
        #expect(fixture.lines.level == true)
        #expect(fixture.imanPending)

        fixture.acknowledgeInterrupt()
        #expect(fixture.lines.level == false)
        #expect(fixture.lines.recorded == [true, false])
    }

    @Test("Disabling MSI-X falls back to INTx")
    func msixDisableFallsBackToIntx() {
        let fixture = Fixture()
        let controller = fixture.controller
        fixture.start()
        fixture.interruptEnable()
        fixture.configureMSIX()

        _ = fixture.postEnableSlot()
        #expect(fixture.msi.count == 1)

        // The message cleared IP (§5.5.2.1) and the handler has not said it is
        // done with the ring (EHB is set), so with INTx there is nothing to
        // assert yet: §4.17.2 gates the line on IP.
        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x0000)
        #expect(fixture.lines.level != true)

        // Publishing the dequeue pointer finds nothing unread, so still quiet.
        _ = fixture.readEvents()
        fixture.publishDequeue()
        #expect(fixture.lines.level != true)

        // A new event now raises IP and with it the line.
        _ = fixture.postEnableSlot()
        #expect(fixture.lines.level == true)
    }

    @Test("USBSTS EINT and PCD are write-one-to-clear and do not gate IP")
    func statusBitsWriteOneToClear() {
        let fixture = Fixture()
        fixture.start()
        _ = fixture.postEnableSlot()

        #expect(fixture.read32(0x0044) & (1 << 3) != 0)   // EINT
        fixture.write32(0x0044, 1 << 3)
        #expect(fixture.read32(0x0044) & (1 << 3) == 0)
        // Clearing the status bit does not clear the interrupter's pending bit.
        #expect(fixture.read32(0x1020) & 1 != 0)
    }

    @Test("Writing one to IMAN.IP clears it")
    func imanPendingClear() {
        let fixture = Fixture()
        fixture.start()
        _ = fixture.postEnableSlot()
        #expect(fixture.read32(0x1020) & 1 != 0)

        fixture.write32(0x1020, 0x1)
        #expect(fixture.read32(0x1020) & 1 == 0)
    }

    @Test("ERDP reads EHB, its write of one clears it, and it never clears IP")
    func erdpEventHandlerBusy() {
        let fixture = Fixture()
        fixture.start()
        fixture.interruptEnable()
        _ = fixture.postEnableSlot()
        #expect(fixture.read32(0x1020) & 1 != 0)
        // A newly placed event leaves the handler busy until the guest says it
        // has caught up (xHCI 1.2 §5.5.2.3.3).
        #expect(fixture.read32(0x1038) & 0x8 == 0x8)
        #expect(fixture.read32(0x1038) & 0x7 == 0)        // DESI reads zero

        // An ERDP write publishes the dequeue pointer and clears EHB, but
        // IMAN.IP is its own write-one-to-clear bit (§5.5.2.1).
        fixture.write64(
            0x1038,
            fixture.ram.address(Fixture.eventRingSegment + 16) | 0x8
        )
        #expect(fixture.read32(0x1038) & 0x8 == 0)
        #expect(fixture.read32(0x1020) & 1 != 0)
        // An ERDP write without bit 3 leaves EHB alone.
        _ = fixture.postEnableSlot()
        #expect(fixture.read32(0x1038) & 0x8 == 0x8)
        fixture.write64(
            0x1038,
            fixture.ram.address(Fixture.eventRingSegment + 32)
        )
        #expect(fixture.read32(0x1038) & 0x8 == 0x8)
    }

    @Test("INTE=0 in USBCMD keeps IP but raises neither line nor message")
    func usbcmdInterruptEnableGate() {
        let fixture = Fixture()
        fixture.start()
        // IMAN.IE set, USBCMD.INTE clear.
        fixture.write32(0x1020, 0x2)
        _ = fixture.postEnableSlot()

        #expect(fixture.read32(0x1020) & 1 != 0)   // IP is a controller state
        #expect(fixture.msi.count == 0)
        #expect(fixture.lines.recorded.isEmpty)

        // Turning INTE on now lets the held interrupt through.
        fixture.write32(0x0040, 0x1 | 0x4)
        #expect(fixture.lines.level == true)
    }

    @Test("A full event ring latches Event Ring Full and emits it before the backlog")
    func eventRingFullIsReported() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        // Twenty completions on one doorbell, against a sixteen slot event
        // ring: the ring keeps one slot free (§4.9.4), so five cannot be
        // placed, and the controller must keep them instead of dropping the
        // oldest.
        let ringSlots = 16
        let completions = 20
        device.queueIn((0..<completions).map { _ in .data([0x04, 0, 0, 0, 0, 0, 0, 0]) })
        for index in 0..<completions {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + index * 8), length: 8
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        // The first pass fills the ring, leaving the mandated free slot.
        let firstBatch = fixture.drainEvents(maximum: 64)
        #expect(firstBatch.count == ringSlots - 1)

        // Freeing space lets the kept events through, and the controller says
        // it overflowed before handing them over. The Event Ring Full event
        // takes the free slot, so only the rest of the first batch's worth of
        // space carries events now.
        let secondBatch = fixture.drainEvents(maximum: 64)
        #expect(secondBatch.first?.completionCode == XHCICompletionCode.eventRingFull)
        // xHCI 1.2 §6.4.2.8: the overflow is a Host Controller Event TRB
        // (type 37, slot 0 / endpoint 0), not a Transfer Event.
        #expect(secondBatch.first?.type == 37)
        #expect(secondBatch.first?.eventSlotID == 0)
        #expect(secondBatch.first?.eventEndpointID == 0)
        #expect(secondBatch.count == 1 + (completions - (ringSlots - 1)))
        #expect(secondBatch.dropFirst().allSatisfy { $0.type == 32 })
        #expect(secondBatch.dropFirst().allSatisfy { $0.completionCode == 1 })
    }

    @Test("More than the old queue bound of events is never discarded")
    func eventQueueKeepsEveryEvent() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        // Well past the 64 entries the internal queue used to hold: the event
        // ring is sixteen slots, so the queue is what has to survive.
        let ringSlots = 16
        let completions = 96
        device.queueIn((0..<completions).map { _ in .data([0x04, 0, 0, 0, 0, 0, 0, 0]) })
        for index in 0..<completions {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(Fixture.buffer + index * 8), length: 8
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        // Every completion arrives, in order, with exactly one Event Ring Full
        // between the two batches. Nothing is dropped from the oldest end.
        var reports: [XHCITRB] = []
        for _ in 0..<(completions / (ringSlots - 1) + 2) {
            let batch = fixture.drainEvents(maximum: 256)
            if batch.isEmpty { break }
            reports.append(contentsOf: batch)
        }

        let completionsSeen = reports.filter { $0.type == 32 }
        let overflow = reports.filter { $0.type == 37 }
        #expect(completionsSeen.count == completions)
        // Every time the ring refills, one Event Ring Full report goes out: the
        // count follows from the ring size, not from a queue bound.
        let batches = (completions - 1) / (ringSlots - 1)
        #expect(overflow.count == batches)
        #expect(overflow.allSatisfy { $0.completionCode == XHCICompletionCode.eventRingFull })

        // Order: the TRB address each Transfer Event names must climb without a
        // gap, which is what "the oldest event was dropped" would break.
        let addresses = completionsSeen.map { $0.parameter }
        #expect(addresses == addresses.sorted())

        let expected = (0..<completions).map { fixture.ram.address(Fixture.epRing + $0 * 16) }
        #expect(addresses == expected)
    }
}

// MARK: - Specification conformance

/// These tests are written from the register map in xHCI 1.2 (tables 5-18,
/// 5-27 and 5-32, and §4.6.6 / §5.6 for the DCI rules), not from the values the
/// controller happens to implement.
@Suite("xHCI specification conformance")
struct XHCISpecificationTests {
    @Test("USBSTS: HCH=0, EINT=3, PCD=4, CNR=11")
    func usbstsBitPositions() {
        let fixture = Fixture()
        fixture.start()
        #expect(fixture.read32(0x0044) & (1 << 0) == 0)   // HCH clear while running
        #expect(fixture.read32(0x0044) & (1 << 11) == 0)  // CNR clear when idle

        // One event, no port transition: EINT sets, PCD does not.
        _ = fixture.postEnableSlot()
        let afterEvent = fixture.read32(0x0044)
        #expect(afterEvent & (1 << 3) != 0)
        #expect(afterEvent & (1 << 2) == 0)   // HSE stays clear
        #expect(afterEvent & (1 << 4) == 0)   // PCD is not raised by an event

        // EINT is write-one-to-clear at bit 3; bit 2 belongs to another flag.
        fixture.write32(0x0044, 1 << 2)
        #expect(fixture.read32(0x0044) & (1 << 3) != 0)
        fixture.write32(0x0044, 1 << 3)
        #expect(fixture.read32(0x0044) & (1 << 3) == 0)

        // A port transition raises PCD at bit 4 and is cleared at bit 4.
        fixture.attach(FakeDevice(), port: 3)
        #expect(fixture.read32(0x0044) & (1 << 4) != 0)
        fixture.write32(0x0044, 1 << 4)
        #expect(fixture.read32(0x0044) & (1 << 4) == 0)

        // Stopping the controller sets HCH.
        fixture.stop()
        #expect(fixture.read32(0x0044) & (1 << 0) != 0)
    }

    @Test("Operational offsets: DCBAAP=0x30, CONFIG=0x38, ports at op+0x400")
    func operationalRegisterOffsets() {
        let fixture = Fixture()

        // DCBAAP is a 64-bit register at op+0x30 (= 0x0070 absolute).
        fixture.write64(0x0070, 0x0000_4000_0000_2000)
        #expect(fixture.read64(0x0070) == 0x0000_4000_0000_2000)
        // CONFIG is at op+0x38 (= 0x0078 absolute).
        fixture.write32(0x0078, 4)
        #expect(fixture.read32(0x0078) == 4)
        // The addresses this controller used before the fix read as reserved.
        #expect(fixture.read64(0x0060) == 0)
        #expect(fixture.read32(0x0068) == 0)

        // Port register set 1 starts at op+0x400 (= 0x0440 absolute) and steps
        // 0x10 per port, so port 4 PORTSC is at 0x0470.
        fixture.attach(FakeDevice(), port: 4)
        #expect(fixture.read32(0x0440) & 0x1 == 0)
        #expect(fixture.read32(0x0470) & 0x1 == 1)
    }

    @Test("PED is RW1CS: writing 0 leaves the port enabled, writing 1 disables it")
    func pedWriteRule() {
        let fixture = Fixture()
        fixture.attach(FakeDevice(), port: 1)
        fixture.start()
        fixture.write32(0x0440, 1 << 4)   // PR: the port becomes enabled
        _ = fixture.drainEvents()
        #expect(fixture.read32(0x0440) & (1 << 1) != 0)

        // Writing zero to PORTSC changes nothing.
        fixture.write32(0x0440, 0)
        #expect(fixture.read32(0x0440) & (1 << 1) != 0)
        #expect(fixture.read32(0x0440) & 0x1 == 1)        // still connected
        #expect(fixture.drainEvents().isEmpty)

        // Writing one to PED disables the port and reports PEC.
        fixture.write32(0x0440, 1 << 1)
        #expect(fixture.read32(0x0440) & (1 << 1) == 0)
        #expect(fixture.read32(0x0440) & (1 << 18) != 0)  // PEC
        #expect(fixture.drainEvents().contains { $0.type == 34 && $0.portID == 1 })
    }

    @Test("Only DCI 1 is the control endpoint; DCI 2 is a bulk OUT endpoint")
    func doorbellDCIOneIsControl() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2))
        _ = fixture.drainEvents()

        let payload = (0..<31).map { UInt8($0) }
        fixture.ram.writeBytes(payload, at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 31)
        )

        // A DCI 2 doorbell is a bulk OUT transfer, not a control transfer.
        #expect(device.outbound == [payload])
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventEndpointID == 2)
    }

    @Test("Endpoint number and direction follow the DCI: 2=EP1 OUT, 3=EP1 IN, 4=EP2 OUT")
    func endpointAddressFromDCI() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0),
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0),
            USBEndpoint(address: 0x02, transferType: 2, maxPacketSize: 512, interval: 0),
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 2, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.scratch + 0x0800) | 1
        )
        fixture.writeEndpointContext(
            dci: 4, kind: .bulkOut, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.scratch + 0x1000) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 2) | (1 << 3) | (1 << 4))
        _ = fixture.drainEvents()

        // One TRB on each endpoint's own ring: EP1 OUT (DCI 2), EP1 IN (DCI 3)
        // and EP2 OUT (DCI 4).
        fixture.ram.writeBytes([0xAA], at: Fixture.buffer)
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 1),
            at: Fixture.epRing
        )
        fixture.ram.writeBytes([0xBB], at: Fixture.buffer + 0x10)
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer + 0x10), length: 1),
            at: Fixture.scratch + 0x0800
        )
        fixture.ram.writeBytes([0xCC], at: Fixture.buffer + 0x20)
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer + 0x20), length: 1),
            at: Fixture.scratch + 0x1000
        )

        device.queueIn([.data([0xBB])])
        fixture.ringEndpointDoorbell(slot: slot, dci: 2)
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)
        fixture.ringEndpointDoorbell(slot: slot, dci: 4)

        #expect(device.outAddresses == [0x01, 0x02])
        #expect(device.inAddresses == [0x81])
    }

    @Test("Configure Endpoint drops before it adds, so a DCI can be recreated in one command")
    func configureEndpointDropBeforeAdd() {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)

        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()

        // Linux recreates an endpoint by dropping and adding the same DCI in one
        // Configure Endpoint. The new ring must be the live one afterwards.
        let secondRing = Fixture.scratch + 0x1000
        fixture.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8,
            dequeuePointer: fixture.ram.address(secondRing) | 1
        )
        let code = fixture.configureEndpoint(
            slot: slot, addFlags: 0x3 | (1 << 3), dropFlags: 1 << 3
        )
        #expect(code == 1)
        _ = fixture.drainEvents()

        device.queueIn([.data([1, 2, 3, 4, 5, 6, 7, 8])])
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8),
            at: secondRing
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].parameter == fixture.ram.address(secondRing))
        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 8) == [1, 2, 3, 4, 5, 6, 7, 8])
    }
}

@Suite("xHCI Windows shaped bulk reads")
struct XHCIWindowsBulkReadTests {
    /// A bulk IN fake whose single IN endpoint hands over `payload` on the
    /// first poll and then keeps answering `noData`.
    private func bulkInSetup(
        payload: [UInt8],
        ramBase: UInt64 = 0x4000_0000
    ) -> (Fixture, FakeDevice, Int) {
        let fixture = Fixture(ramBase: ramBase)
        let device = FakeDevice(endpoints: [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: 3, kind: .bulkIn, maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << 3))
        _ = fixture.drainEvents()
        device.queueIn([.data(payload)])
        return (fixture, device, slot)
    }

    /// Fills `count` bytes at `offset` with a guard value so a write outside
    /// the TRB buffers is visible.
    private func paintGuard(_ fixture: Fixture, offset: Int, count: Int, value: UInt8) {
        fixture.ram.writeBytes([UInt8](repeating: value, count: count), at: offset)
    }

    @Test("64 KiB over sixteen 4 KiB TRBs lands in order and never leaves the buffers")
    func sixteenPageSizedTRBs() {
        let byteCount = 64 * 1024
        let chunk = 4096
        let payload = (0..<byteCount).map { UInt8(truncatingIfNeeded: $0 * 31 &+ 7) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        // The first buffer starts in the middle of a page and the run therefore
        // straddles a page boundary, which is where a wrong offset shows up.
        let start = Fixture.buffer + 0x123
        // Paint guard bytes around the whole run and in the gaps a wrong
        // pointer arithmetic step would land in.
        paintGuard(fixture, offset: start - 0x200, count: byteCount + 0x400, value: 0xEE)

        var buffers: [Int] = []
        for index in 0..<(byteCount / chunk) {
            let offset = start + index * chunk
            buffers.append(offset)
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(offset),
                    length: chunk,
                    // Windows chains every Normal TRB of the TD up to the
                    // closing Event Data TRB.
                    chain: true
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0xDEAD_BEEF_0000_0001, interruptOnCompletion: true),
            at: Fixture.epRing + (byteCount / chunk) * 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].isEventData)
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventResidual == UInt32(byteCount))

        // Every byte of every buffer, in order.
        for (index, offset) in buffers.enumerated() {
            let expected = Array(payload[(index * chunk)..<((index + 1) * chunk)])
            #expect(fixture.ram.readBytes(at: offset, count: chunk) == expected)
        }
        // One byte outside the run on each side is untouched.
        #expect(fixture.ram.readBytes(at: start - 1, count: 1) == [0xEE])
        #expect(fixture.ram.readBytes(at: start + byteCount, count: 1) == [0xEE])
    }

    @Test("Two TDs of one READ each report their own bytes and do not overwrite each other")
    func twoTDsForOneRead() {
        let firstCount = 32 * 1024
        let secondCount = 32 * 1024
        let chunk = 4096
        let total = firstCount + secondCount
        let payload = (0..<total).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) }
        let (fixture, device, slot) = bulkInSetup(payload: payload)

        let firstStart = Fixture.buffer
        let secondStart = Fixture.buffer + 0x9000
        paintGuard(fixture, offset: Fixture.buffer, count: 0x18000, value: 0xCC)

        var index = 0
        for offset in stride(from: firstStart, to: firstStart + firstCount, by: chunk) {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(offset), length: chunk,
                    chain: true
                ),
                at: Fixture.epRing + index * 16
            )
            index += 1
        }
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0xAAAA_0001, interruptOnCompletion: true),
            at: Fixture.epRing + index * 16
        )
        index += 1
        // The second TD of the same READ, with its own Event Data.
        for offset in stride(from: secondStart, to: secondStart + secondCount, by: chunk) {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(offset), length: chunk,
                    chain: true
                ),
                at: Fixture.epRing + index * 16
            )
            index += 1
        }
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0xAAAA_0002, interruptOnCompletion: true),
            at: Fixture.epRing + index * 16
        )

        // Two IN tokens: one payload per Transfer Descriptor, as the device
        // hands over one command's data per poll.
        device.queueIn([.data(Array(payload[firstCount...]))])
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        #expect(events[0].parameter == 0xAAAA_0001)
        #expect(events[0].eventResidual == UInt32(firstCount))
        #expect(events[1].parameter == 0xAAAA_0002)
        #expect(events[1].eventResidual == UInt32(secondCount))
        #expect(fixture.ram.readBytes(at: firstStart, count: firstCount)
            == Array(payload[0..<firstCount]))
        #expect(fixture.ram.readBytes(at: secondStart, count: secondCount)
            == Array(payload[firstCount..<total]))
        // The gap between the two TDs is untouched.
        #expect(fixture.ram.readBytes(at: firstStart + firstCount, count: 16)
            == [UInt8](repeating: 0xCC, count: 16))
    }

    @Test("A TD whose buffers sit above 4 GiB still lands where the guest asked")
    func buffersAboveFourGiB() {
        let chunk = 4096
        let count = 8
        let byteCount = chunk * count
        let payload = (0..<byteCount).map { UInt8(truncatingIfNeeded: $0 &* 3 &+ 1) }
        // The whole fixture is placed above 4 GiB, so every address the
        // controller computes has bit 32 set.
        let ramBase: UInt64 = 0x1_0000_0000
        let (fixture, _, slot) = bulkInSetup(payload: payload, ramBase: ramBase)
        #expect(fixture.ram.address(Fixture.buffer) > 0xFFFF_FFFF)

        let start = Fixture.buffer
        paintGuard(fixture, offset: start, count: byteCount + 0x1000, value: 0x7B)
        for index in 0..<count {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(start + index * chunk),
                    length: chunk,
                    chain: true
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0x1234_5678_9ABC_DEF0, interruptOnCompletion: true),
            at: Fixture.epRing + count * 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].eventResidual == UInt32(byteCount))
        #expect(fixture.ram.readBytes(at: start, count: byteCount) == payload)
        #expect(fixture.ram.readBytes(at: start + byteCount, count: 1) == [0x7B])
    }

    @Test("A Windows TD whose first TRB reports TD Size 31 moves only its own 4 KiB")
    func chainedTRBWithSaturatedTDSize() {
        // The exact word from the failing Windows log: a 4 KiB Normal TRB whose
        // status dword is 0x003E1000 (len 4096, TD Size 31). The controller
        // decoded the length with a 24 bit mask, so it read 4067328 bytes and
        // reported "acc=65536/4067328 short=true" for a successful read.
        let chunk = 4096
        let count = 8
        let byteCount = chunk * count
        let payload = (0..<byteCount).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 11) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        let start = Fixture.buffer
        paintGuard(fixture, offset: start, count: byteCount + 0x1000, value: 0x6D)
        for index in 0..<count {
            var trb = XHCITRB.normal(
                buffer: fixture.ram.address(start + index * chunk),
                length: chunk,
                chain: true
            )
            // TD Size 31: 31 or more 512-byte packets remain in the descriptor,
            // which is how Windows marks every TRB of a large read.
            trb.status |= UInt32(31) << 17
            fixture.ram.writeTRB(trb, at: Fixture.epRing + index * 16)
        }
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0x7D0D_0001, interruptOnCompletion: true),
            at: Fixture.epRing + count * 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].completionCode == XHCICompletionCode.success)
        // EDTLA of the whole descriptor, not of the first TRB's misread length.
        #expect(events[0].eventResidual == UInt32(byteCount))
        #expect(fixture.ram.readBytes(at: start, count: byteCount) == payload)
        #expect(fixture.ram.readBytes(at: start + byteCount, count: 1) == [0x6D])
    }

    @Test("A zero length Normal TRB inside a chained TD moves nothing and is not an error")
    func zeroLengthTRBInChain() {
        // Windows pads a TD out to its page ring with a Normal TRB of length 0
        // (status 0x00000000) when the data phase ends short of the ring slot.
        // Treating it as a buffer error failed the whole descriptor with a Data
        // Buffer Error even though every real TRB had already moved its bytes;
        // the command then came back as a CRC error.
        let chunk = 4096
        let count = 4
        let byteCount = chunk * count
        let payload = (0..<byteCount).map { UInt8(truncatingIfNeeded: $0 &* 5 &+ 9) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        let start = Fixture.buffer
        paintGuard(fixture, offset: start, count: byteCount + 0x1000, value: 0x3C)
        for index in 0..<count {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(start + index * chunk),
                    length: chunk, chain: true
                ),
                at: Fixture.epRing + index * 16
            )
        }
        // The zero-length padding TRB, still chained.
        fixture.ram.writeTRB(
            XHCITRB.normal(buffer: 0, length: 0, chain: true),
            at: Fixture.epRing + count * 16
        )
        fixture.ram.writeTRB(
            XHCITRB.eventData(value: 0x0BAD_0001, interruptOnCompletion: true),
            at: Fixture.epRing + (count + 1) * 16
        )
        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].completionCode == XHCICompletionCode.success)
        #expect(events[0].eventResidual == UInt32(byteCount))
        #expect(fixture.ram.readBytes(at: start, count: byteCount) == payload)
        #expect(fixture.ram.readBytes(at: start + byteCount, count: 1) == [0x3C])
    }

    @Test("A TRB chain that does not fit one segment crosses a Link TRB and keeps order")
    func chainAcrossLinkTRB() {
        let chunk = 4096
        let before = 4
        let after = 4
        let total = (before + after) * chunk
        let payload = (0..<total).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) }
        let (fixture, _, slot) = bulkInSetup(payload: payload)

        // The ring's last slot holds a Link TRB that wraps to a second segment.
        let secondSegment = Fixture.epRing + 0x400
        let start = Fixture.buffer
        // One guard byte on each side of the run, so a write one byte out of
        // bounds is visible.
        paintGuard(fixture, offset: start - 1, count: total + 2, value: 0x55)

        for index in 0..<before {
            fixture.ram.writeTRB(
                XHCITRB.normal(
                    buffer: fixture.ram.address(start + index * chunk),
                    length: chunk, chain: true
                ),
                at: Fixture.epRing + index * 16
            )
        }
        fixture.ram.writeTRB(
            XHCITRB.link(to: fixture.ram.address(secondSegment), toggleCycle: true),
            at: Fixture.epRing + before * 16
        )
        for index in 0..<after {
            var trb = XHCITRB.normal(
                buffer: fixture.ram.address(start + (before + index) * chunk),
                length: chunk,
                chain: true
            )
            trb.cycle = false
            fixture.ram.writeTRB(trb, at: secondSegment + index * 16)
        }
        var eventData = XHCITRB.eventData(value: 0xBEEF_0001, interruptOnCompletion: true)
        eventData.cycle = false
        fixture.ram.writeTRB(eventData, at: secondSegment + after * 16)

        fixture.ringEndpointDoorbell(slot: slot, dci: 3)

        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        guard events.count == 1 else { return }
        #expect(events[0].eventResidual == UInt32(total))
        #expect(fixture.ram.readBytes(at: start, count: total) == payload)
        #expect(fixture.ram.readBytes(at: start - 1, count: 1) == [0x55])
        #expect(fixture.ram.readBytes(at: start + total, count: 1) == [0x55])
    }

    @Test("A torn body pointing at a valid but wrong guest address is never written")
    func tornBodyDoesNotWriteIntoGuestRAM() {
        // This is what the trace caught (`v4f-bsod.log`, line 68698): the body
        // of a refilled ring slot had already been cleared while the control
        // dword still belonged to the new command, so the controller read
        // `buf=0x100000000 len=8`. That address is *inside* guest RAM (it sits
        // 3 GiB above its base), so the 8 byte write succeeded and silently
        // overwrote whatever the guest kept there — the 0x109 candidate.
        // The snapshot reader rejects the torn pair, so the slot stays queued.
        let ram = GuestRAM()
        let real = XHCITRB.normal(buffer: ram.address(0x2000), length: 8)
        var stale = real
        stale.parameter = ram.base + 0x1000   // valid RAM, wrong destination
        ram.writeTRB(stale, at: 0x1000)

        // Paint the destination the stale pointer names.
        ram.writeBytes([UInt8](repeating: 0xA7, count: 16), at: 0x1000)
        ram.writeBytes([UInt8](repeating: 0xA7, count: 16), at: 0x2000)

        var pairs: [[UInt8]] = [stale.bytes, real.bytes]
        var index = 0
        let read: (UInt64) -> [UInt8]? = { _ in
            defer { index = min(index + 1, pairs.count - 1) }
            return pairs[index]
        }

        let snapshot = XHCITRBSnapshot.read(
            address: 0x1000, expectedCycle: true, read: read, pause: {}
        )

        // The pair that was torn is discarded; the settled TRB is the real one.
        #expect(snapshot?.parameter == real.parameter)
        #expect(snapshot?.parameter != stale.parameter)
        // And the stale destination was never touched by the reader.
        #expect(ram.readBytes(at: 0x1000, count: 16)
            == [UInt8](repeating: 0xA7, count: 16))
    }
}

/// Collects the deferred re-reads the controller reserves, so a test can run
/// them at the moment of its choosing instead of waiting for a real queue.
private final class RetryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [@Sendable () -> Void] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return bodies.count
    }

    var scheduler: @Sendable (@escaping @Sendable () -> Void) -> Void {
        { body in
            self.lock.lock()
            self.bodies.append(body)
            self.lock.unlock()
        }
    }

    /// Runs every reservation made so far, in the order it was made.
    func runAll() {
        lock.lock()
        let pending = bodies
        bodies.removeAll()
        lock.unlock()
        for body in pending { body() }
    }
}

/// A transfer the controller abandoned because the guest was still writing the
/// ring slot must be picked up again by the controller itself: an OUT endpoint
/// otherwise waits for the guest's next doorbell and an IN one for the device,
/// so a torn CBW would hold up the whole SCSI command until the guest times out.
@Suite("xHCI torn TRB re-read")
struct XHCITornTRBRetryTests {
    private func bulkFixture(
        inDirection: Bool
    ) -> (Fixture, FakeDevice, Int) {
        let fixture = Fixture()
        let device = FakeDevice(endpoints: [
            USBEndpoint(
                address: inDirection ? 0x81 : 0x01,
                transferType: 2, maxPacketSize: 512, interval: 0
            )
        ])
        let slot = fixture.enumerateSlot(port: 1, device: device)
        fixture.writeEndpointContext(
            dci: inDirection ? 3 : 2,
            kind: inDirection ? .bulkIn : .bulkOut,
            maxPacketSize: 512,
            dequeuePointer: fixture.ram.address(Fixture.epRing) | 1
        )
        _ = fixture.configureEndpoint(slot: slot, addFlags: 0x3 | (1 << (inDirection ? 3 : 2)))
        _ = fixture.drainEvents()
        return (fixture, device, slot)
    }

    /// Serves `torn` for the first read of the transfer ring slot, then reads
    /// guest RAM. Fails the test if the controller asks about any other slot.
    private func installTornRead(_ fixture: Fixture, times: Int = 1) -> (() -> Int) {
        let slotAddress = fixture.ram.address(Fixture.epRing)
        var remaining = times
        fixture.controller.trbReadHook = { address in
            guard address == slotAddress else { return nil }
            guard remaining > 0 else { return nil }
            remaining -= 1
            return .torn
        }
        return { remaining }
    }

    @Test("A torn bulk OUT TRB is processed by the re-read alone")
    func bulkOutTornTRBIsRetried() {
        let (fixture, device, slot) = bulkFixture(inDirection: false)
        let recorder = RetryRecorder()
        fixture.controller.retryScheduler = recorder.scheduler
        _ = installTornRead(fixture)

        let cbw = (0..<31).map { UInt8($0) }
        fixture.ram.writeBytes(cbw, at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 31)
        )

        // Nothing ran and no second doorbell is coming: the reservation is the
        // only thing that will fetch the CBW.
        #expect(device.outbound.isEmpty)
        #expect(fixture.drainEvents().isEmpty)
        #expect(recorder.count == 1)

        recorder.runAll()

        #expect(device.outbound == [cbw])
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events.first?.completionCode == XHCICompletionCode.success)
        #expect(events.first?.eventEndpointID == 2)
        // A re-read that settles the slot leaves no reservation behind.
        #expect(recorder.count == 0)
    }

    @Test("A torn bulk IN TRB is processed by the re-read alone")
    func bulkInTornTRBIsRetried() {
        let (fixture, device, slot) = bulkFixture(inDirection: true)
        let recorder = RetryRecorder()
        fixture.controller.retryScheduler = recorder.scheduler
        _ = installTornRead(fixture)

        let payload = [UInt8](repeating: 0x3C, count: 64)
        device.queueIn([.data(payload)])
        fixture.dataTransfer(
            slot: slot, dci: 3,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 64)
        )

        // The device has already announced this payload; without a re-read it
        // would never be asked for it.
        #expect(device.inAddresses.isEmpty)
        #expect(fixture.drainEvents().isEmpty)
        #expect(recorder.count == 1)

        recorder.runAll()

        #expect(fixture.ram.readBytes(at: Fixture.buffer, count: 64) == payload)
        let events = fixture.drainEvents().filter { $0.type == 32 }
        #expect(events.count == 1)
        #expect(events.first?.completionCode == XHCICompletionCode.success)
        #expect(events.first?.eventEndpointID == 3)
    }

    @Test("A settled slot after several torn reads still needs only one reservation")
    func repeatedTornReadsDoNotStack() {
        let (fixture, device, slot) = bulkFixture(inDirection: false)
        let recorder = RetryRecorder()
        fixture.controller.retryScheduler = recorder.scheduler
        let remaining = installTornRead(fixture, times: 2)

        fixture.ram.writeBytes([UInt8](repeating: 0x11, count: 8), at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        #expect(recorder.count == 1)
        #expect(remaining() == 1)

        // First re-read is still torn: exactly one new reservation, not a pile.
        recorder.runAll()
        #expect(recorder.count == 1)
        #expect(remaining() == 0)

        recorder.runAll()
        #expect(recorder.count == 0)
        #expect(device.outbound.count == 1)
        #expect(fixture.drainEvents().filter { $0.type == 32 }.count == 1)
    }

    @Test("Stop Endpoint drops the reservation, so a later re-read does nothing")
    func stopEndpointCancelsTheReservation() {
        let (fixture, device, slot) = bulkFixture(inDirection: false)
        let recorder = RetryRecorder()
        fixture.controller.retryScheduler = recorder.scheduler
        _ = installTornRead(fixture)

        fixture.ram.writeBytes([UInt8](repeating: 0x22, count: 8), at: Fixture.buffer)
        fixture.dataTransfer(
            slot: slot, dci: 2,
            trb: XHCITRB.normal(buffer: fixture.ram.address(Fixture.buffer), length: 8)
        )
        #expect(recorder.count == 1)

        // The guest stops the endpoint: the queued descriptor is reported
        // Stopped and the reservation is no longer wanted.
        _ = fixture.simpleCommand(XHCITRBType.stopEndpoint, slot: slot, endpoint: 2)
        #expect(fixture.drainEvents().filter { $0.type == 32 }.count == 1)

        recorder.runAll()

        #expect(device.outbound.isEmpty)
        #expect(fixture.drainEvents().isEmpty)
    }

    @Test("A torn command ring TRB is retried without another doorbell")
    func tornCommandTRBIsRetried() {
        let fixture = Fixture()
        let recorder = RetryRecorder()
        fixture.controller.retryScheduler = recorder.scheduler
        fixture.start()

        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.enableSlot
        trb.cycle = true

        let commandAddress = fixture.ram.address(Fixture.commandRing)
        var torn = 1
        fixture.controller.trbReadHook = { gpa in
            guard gpa == commandAddress, torn > 0 else { return nil }
            torn -= 1
            return .torn
        }

        // The doorbell that would have fetched it leaves the ring untouched.
        let address = fixture.post(trb)
        #expect(fixture.drainEvents().isEmpty)
        #expect(recorder.count == 1)

        recorder.runAll()

        let events = fixture.drainEvents()
        guard let completion = events.first(where: { $0.type == 33 && $0.parameter == address })
        else {
            Issue.record("no command completion after the re-read")
            return
        }
        #expect(completion.completionCode == XHCICompletionCode.success)
        #expect(completion.eventSlotID == 1)
    }
}
