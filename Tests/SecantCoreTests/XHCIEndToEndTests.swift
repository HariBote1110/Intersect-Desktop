import Foundation
import Testing

@testable import SecantCore

// A complete guest side xHCI driver written against the register interface: it
// sets up the event ring and command ring, enumerates devices the way Linux's
// xhci-hcd and edk2's XhciDxe do (Enable Slot, Address Device, GET_DESCRIPTOR,
// SET_CONFIGURATION, Configure Endpoint) and then moves bulk and interrupt data.
//
// The devices are fakes defined here, because the real HID and mass storage
// classes live in other files and are not needed to prove the controller's
// behaviour.

// MARK: - Fixtures

private final class GuestRAM {
    let base: UInt64 = 0x4000_0000
    let size = 0x80_0000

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

    func readBytes(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }

    func write32(_ value: UInt32, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
    }

    func write64(_ value: UInt64, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt64.self)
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

private final class MSIRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(address: UInt64, data: UInt32)] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count
    }

    func record(_ address: UInt64, _ data: UInt32) {
        lock.lock()
        events.append((address, data))
        lock.unlock()
    }
}

/// A keyboard shaped fake: a HID descriptor set, an interrupt IN queue and a
/// data-ready callback.
private final class FakeKeyboard: USBDevice, @unchecked Sendable {
    let speed: USBSpeed = .highSpeed

    private let lock = NSLock()
    private var queue: [[UInt8]] = []
    private var dataReady: (@Sendable (USBDevice) -> Void)?
    private var configuration = 0

    let deviceDescriptor: [UInt8] = [
        0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
        0x27, 0x06, 0x01, 0x00, 0x00, 0x01, 0x01, 0x02,
        0x00, 0x01,
    ]

    let configurationBundle: [UInt8] = [
        0x09, 0x02, 0x22, 0x00, 0x01, 0x01, 0x00, 0xA0, 0x32,
        0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x01, 0x01, 0x00,
        0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x3F, 0x00,
        0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x0A,
    ]

    var dataEndpoints: [USBEndpoint] {
        [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)]
    }

    func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        index == 0 ? configurationBundle : nil
    }

    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? { nil }

    func controlTransfer(
        setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int
    ) -> USBControlResponse {
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            switch UInt8(truncatingIfNeeded: setup.value >> 8) {
            case 1: return .dataIn(deviceDescriptor)
            case 2: return .dataIn(configurationBundle)
            default: return .stall
            }
        case (0x00, 0x05):   // SET_ADDRESS, accepted and ignored
            return .none
        case (0x00, 0x09):   // SET_CONFIGURATION
            lock.lock()
            configuration = Int(setup.value & 0xFF)
            lock.unlock()
            return .none
        case (0x21, 0x0A):   // SET_IDLE
            return .none
        default:
            return .stall
        }
    }

    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult { .stalled }

    func endpointIn(address: UInt8) -> USBInResult {
        lock.lock()
        let next = queue.isEmpty ? nil : queue.removeFirst()
        lock.unlock()
        guard let next else { return .noData }
        return .data(next)
    }

    func reset() {
        lock.lock()
        queue.removeAll()
        configuration = 0
        lock.unlock()
    }

    func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    /// Appends a boot report and announces it, as the host UI would.
    func press(_ report: [UInt8]) {
        lock.lock()
        queue.append(report)
        let callback = dataReady
        lock.unlock()
        callback?(self)
    }

    var currentConfiguration: Int {
        lock.lock()
        defer { lock.unlock() }
        return configuration
    }
}

/// A BOT CD-ROM shaped fake: two bulk endpoints, a CBW/CSW exchange and a
/// media payload the test controls.
private final class FakeMassStorage: USBDevice, @unchecked Sendable {
    let speed: USBSpeed = .highSpeed

    /// Data the next IN token returns, or empty for a NAK.
    private let lock = NSLock()
    private var inbound: [[UInt8]] = []
    private var outbound: [[UInt8]] = []
    private var outboundAddresses: [UInt8] = []
    private var inboundAddresses: [UInt8] = []
    private var dataReady: (@Sendable (USBDevice) -> Void)?
    private var expectDataIn = false
    private var media: [UInt8]
    private var stallNextIn = false

    init(media: [UInt8]) {
        self.media = media
    }

    let deviceDescriptor: [UInt8] = [
        0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x40,
        0x48, 0x58, 0x03, 0x00, 0x00, 0x01, 0x01, 0x02,
        0x00, 0x01,
    ]

    let configurationBundle: [UInt8] = [
        0x09, 0x02, 0x20, 0x00, 0x01, 0x01, 0x00, 0x80, 0x32,
        0x09, 0x04, 0x00, 0x00, 0x02, 0x08, 0x06, 0x50, 0x00,
        0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00,
        0x07, 0x05, 0x81, 0x02, 0x00, 0x02, 0x00,
    ]

    var dataEndpoints: [USBEndpoint] {
        [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0),
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0),
        ]
    }

    func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        index == 0 ? configurationBundle : nil
    }

    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? { nil }

    func controlTransfer(
        setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int
    ) -> USBControlResponse {
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            switch UInt8(truncatingIfNeeded: setup.value >> 8) {
            case 1: return .dataIn(deviceDescriptor)
            case 2: return .dataIn(configurationBundle)
            default: return .stall
            }
        case (0x00, 0x09), (0x00, 0x05):
            return .none
        case (0x21, 0xFF):   // Bulk-Only Mass Storage Reset
            lock.lock()
            inbound.removeAll()
            outbound.removeAll()
            expectDataIn = false
            stallNextIn = false
            lock.unlock()
            return .none
        case (0xA1, 0xFE):   // Get Max LUN
            return .dataIn([0])
        default:
            return .stall
        }
    }

    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        lock.lock()
        outbound.append(data)
        outboundAddresses.append(address)
        // A 31 byte command block wrapper asks for a data-in phase.
        if data.count == 31, data.first == 0x55 {
            let length = Int(data[8]) | Int(data[9]) << 8 | Int(data[10]) << 16
                | Int(data[11]) << 24
            if length > 0 {
                expectDataIn = true
                // A read returns the media from LBA 0, as many bytes as the
                // command asked for and no more than the media holds.
                inbound.append(Array(media.prefix(min(media.count, length))))
                // The command status wrapper follows the data.
                var csw = Array("USBS".utf8)
                csw.append(contentsOf: Array(data[4..<8]))   // the tag
                csw.append(contentsOf: [0, 0, 0, 0])         // residue
                csw.append(0)                                // status: passed
                inbound.append(csw)
            }
        }
        lock.unlock()
        return .accepted
    }

    func endpointIn(address: UInt8) -> USBInResult {
        lock.lock()
        defer { lock.unlock() }
        inboundAddresses.append(address)
        if stallNextIn {
            stallNextIn = false
            return .stalled
        }
        guard !inbound.isEmpty else { return .noData }
        return .data(inbound.removeFirst())
    }

    func reset() {
        lock.lock()
        inbound.removeAll()
        outbound.removeAll()
        expectDataIn = false
        lock.unlock()
    }

    func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    func announce() {
        lock.lock()
        let callback = dataReady
        lock.unlock()
        callback?(self)
    }

    func failNextIn() {
        lock.lock()
        stallNextIn = true
        lock.unlock()
    }

    /// Queues one payload for the next IN token, as a device with data does.
    func queueInbound(_ bytes: [UInt8]) {
        lock.lock()
        inbound.append(bytes)
        lock.unlock()
    }

    var received: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return outbound
    }

    /// The bEndpointAddress the controller used for each bulk OUT packet.
    var receivedAddresses: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return outboundAddresses
    }

    var readAddresses: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return inboundAddresses
    }
}

// MARK: - The guest driver

private final class Driver {
    static let commandRing = 0x0100
    static let commandRingSize = 16
    static let eventSegment = 0x1000
    static let eventSegmentSize = 64
    static let erst = 0x2000
    static let inputContext = 0x3000
    static let dcbaa = 0x4000
    static let deviceContexts = 0x5000
    /// One 1 KiB Device Context per slot (32 contexts of 32 bytes, CSZ=0), so a
    /// slot's write-back never reaches the next slot's contexts.
    static let deviceContextStride = 0x400
    /// Every slot owns an EP0 ring of its own, as a real driver would give it:
    /// they live above the data rings so the two never overlap.
    static let ep0Ring = 0x30000
    static let ep0RingStride = 0x1000
    /// Transfer rings hold fifteen TRBs and a terminating Link TRB.
    static let ringSize = 16
    static let bulkRing = 0x14000
    static let interruptRing = 0x16000
    static let buffer = 0x20000
    /// MSI-X table entry 0 within BAR 0.
    static let msixTable: UInt64 = 0x3000

    let ram = GuestRAM()
    let msi = MSIRecorder()
    let controller: XHCIController

    private var commandIndex = 0
    private var commandCycle = true
    private var eventIndex = 0
    private var eventCycle = true
    /// Events that the last command completion drain removed from the ring, so a
    /// test can still inspect the side effects a command shares the ring with.
    private var deferredEvents: [XHCITRB] = []
    /// Per-ring producer position and cycle, keyed by slot and DCI: every slot
    /// owns its EP0 ring, and every endpoint of every slot owns a transfer ring.
    private struct RingKey: Hashable {
        let slot: Int
        let dci: Int
    }
    private var ringIndex: [RingKey: Int] = [:]
    private var ringCycle: [RingKey: Bool] = [:]
    /// Slots whose EP0 ring has been laid out with its terminating Link TRB.
    private var provisionedEP0Rings: Set<Int> = []
    /// Per-endpoint ring base, filled in by Configure Endpoint.
    private var endpointRings: [RingKey: Int] = [:]

    init() {
        let ram = self.ram
        let recorder = self.msi
        controller = XHCIController(memory: ram.memory)
        controller.connectMSI { address, data in recorder.record(address, data) }
    }

    // MARK: Registers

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

    func start() {
        ram.write64(ram.address(Driver.eventSegment), at: Driver.erst)
        ram.write32(UInt32(Driver.eventSegmentSize), at: Driver.erst + 8)
        ram.write32(0, at: Driver.erst + 12)
        write64(0x1030, ram.address(Driver.erst))
        write32(0x1028, 1)
        write64(0x1038, ram.address(Driver.eventSegment))

        ram.writeTRB(
            XHCITRB.link(to: ram.address(Driver.commandRing), toggleCycle: true),
            at: Driver.commandRing + (Driver.commandRingSize - 1) * 16
        )
        write64(0x0058, ram.address(Driver.commandRing) | 1)

        // EP0 rings are provisioned per slot when the slot is addressed.
        write64(0x0070, ram.address(Driver.dcbaa))
        for slot in 1...16 {
            ram.write64(
                ram.address(Driver.deviceContexts + (slot - 1) * Driver.deviceContextStride),
                at: Driver.dcbaa + slot * 8
            )
        }

        write32(0x0040, 1 | 4)      // RUN and INTE
        write32(0x1020, 0x2)        // IMAN.IE
        // MSI-X table entry 0 lives in BAR 0: message address then data.
        write64(Driver.msixTable, 0xFEE0_0000)
        write32(Driver.msixTable + 8, 0x0000_0040)
        write32(Driver.msixTable + 12, 0)
        enableMSIX()
    }

    func enableMSIX() {
        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)
    }

    /// Restores the operational programming that HCRST clears: DCBAAP, CRCR and
    /// RUN. A real driver does this before posting commands again, because the
    /// reset returns those registers to zero.
    func restart() {
        ram.writeTRB(
            XHCITRB.link(to: ram.address(Driver.commandRing), toggleCycle: true),
            at: Driver.commandRing + (Driver.commandRingSize - 1) * 16
        )
        commandIndex = 0
        commandCycle = true
        write64(0x0070, ram.address(Driver.dcbaa))
        for slot in 1...16 {
            ram.write64(
                ram.address(Driver.deviceContexts + (slot - 1) * Driver.deviceContextStride),
                at: Driver.dcbaa + slot * 8
            )
        }
        write64(0x0058, ram.address(Driver.commandRing) | 1)
        write32(0x0040, 1 | 4)      // RUN and INTE
        write32(0x1020, 0x2)        // IMAN.IE
    }

    // MARK: Commands

    private func post(_ trb: XHCITRB) -> UInt64 {
        let index = commandIndex
        var command = trb
        command.cycle = commandCycle
        ram.writeTRB(command, at: Driver.commandRing + index * 16)
        let address = ram.address(Driver.commandRing + index * 16)
        commandIndex += 1
        if commandIndex == Driver.commandRingSize - 1 {
            commandIndex = 0
            commandCycle.toggle()
        }
        write32(0x2000, 0)
        return address
    }

    /// Rings the command doorbell and returns the matching Command Completion
    /// Event. Any other event the ring handed back is kept for the next
    /// `drainEvents` instead of being dropped.
    private func awaitCompletion(_ address: UInt64) -> XHCITRB? {
        var match: XHCITRB?
        for event in drainEvents() {
            if match == nil, event.type == 33, event.parameter == address {
                match = event
            } else {
                deferredEvents.append(event)
            }
        }
        return match
    }

    func command(_ trb: XHCITRB) -> XHCITRB? {
        awaitCompletion(post(trb))
    }

    func enableSlot() -> Int? {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.enableSlot
        guard let event = command(trb), event.completionCode == 1 else { return nil }
        return Int(event.eventSlotID)
    }

    func disableSlot(_ slot: Int) -> UInt8? {
        var trb = XHCITRB(parameter: 0, status: 0, control: 0)
        trb.type = XHCITRBType.disableSlot
        trb.commandSlotID = UInt8(slot)
        return command(trb)?.completionCode
    }

    func addressDevice(slot: Int, port: Int, ring: UInt64) -> UInt8? {
        writeInputContext(port: port, dequeuePointer: ring | 1, addFlags: 0x3)
        var trb = XHCITRB(parameter: ram.address(Driver.inputContext), status: 0, control: 0)
        trb.type = XHCITRBType.addressDevice
        trb.commandSlotID = UInt8(slot)
        return command(trb)?.completionCode
    }

    func configureEndpoint(slot: Int, endpoints: [USBEndpoint], ringBase: Int) -> UInt8? {
        var addFlags: UInt32 = 0x3
        var seen = 0
        for endpoint in endpoints {
            let dci = endpointDCI(endpoint.address)
            // One ring per endpoint, spaced 0x1000 bytes apart from the base the
            // caller chose: this driver keeps every endpoint on its own ring.
            let ring = ringBase + seen * 0x1000
            seen += 1
            endpointRings[RingKey(slot: slot, dci: dci)] = ring
            // Terminate the ring with a Link TRB back to itself, toggling the
            // cycle state so the guest producer and controller stay in step.
            ram.writeTRB(
                XHCITRB.link(to: ram.address(ring), toggleCycle: true),
                at: ring + (Driver.ringSize - 1) * 16
            )
            writeEndpointContext(
                dci: dci, kind: XHCIEndpointContext.Kind(
                    transferType: endpoint.transferType, isIn: endpoint.address & 0x80 != 0
                ),
                maxPacketSize: endpoint.maxPacketSize,
                interval: endpoint.interval,
                dequeuePointer: ram.address(ring) | 1
            )
            addFlags |= UInt32(1) << UInt32(dci)
        }
        ram.write32(0, at: Driver.inputContext)
        ram.write32(addFlags, at: Driver.inputContext + 4)
        var trb = XHCITRB(parameter: ram.address(Driver.inputContext), status: 0, control: 0)
        trb.type = XHCITRBType.configureEndpoint
        trb.commandSlotID = UInt8(slot)
        return command(trb)?.completionCode
    }

    func endpointCommand(
        _ type: UInt8, slot: Int, dci: Int, parameter: UInt64 = 0
    ) -> UInt8? {
        var trb = XHCITRB(parameter: parameter, status: 0, control: 0)
        trb.type = type
        trb.commandSlotID = UInt8(slot)
        trb.commandEndpointID = UInt8(dci)
        return command(trb)?.completionCode
    }

    // MARK: Contexts

    func writeInputContext(
        port: Int, dequeuePointer: UInt64, addFlags: UInt32
    ) {
        ram.write32(0, at: Driver.inputContext)
        ram.write32(addFlags, at: Driver.inputContext + 4)
        var slot = XHCISlotContext(
            speed: .highSpeed, contextEntries: 1, rootHubPortNumber: UInt8(port)
        )
        slot.state = .addressed
        ram.writeBytes(slot.bytes, at: Driver.inputContext + 32)

        var ep0 = XHCIEndpointContext()
        ep0.kind = .control
        ep0.maxPacketSize = 64
        ep0.state = .running
        ep0.dequeuePointer = dequeuePointer & ~UInt64(0xF)
        ep0.dequeueCycleState = dequeuePointer & 1 != 0
        ram.writeBytes(ep0.bytes, at: Driver.inputContext + 64)
    }

    func writeEndpointContext(
        dci: Int,
        kind: XHCIEndpointContext.Kind,
        maxPacketSize: UInt16,
        interval: UInt8,
        dequeuePointer: UInt64
    ) {
        var context = XHCIEndpointContext()
        context.kind = kind
        context.maxPacketSize = maxPacketSize
        context.interval = interval
        context.errorCount = 3
        context.dequeuePointer = dequeuePointer & ~UInt64(0xF)
        context.dequeueCycleState = dequeuePointer & 1 != 0
        context.averageTRBLength = kind.isIn ? 8 : 3072
        ram.writeBytes(context.bytes, at: Driver.inputContext + 32 + dci * 32)
    }

    func deviceContext(slot: Int) -> (slot: XHCISlotContext, ep0: XHCIEndpointContext) {
        let base = Driver.deviceContexts + (slot - 1) * Driver.deviceContextStride
        return (
            XHCISlotContext(bytes: ram.readBytes(at: base, count: 32)),
            XHCIEndpointContext(bytes: ram.readBytes(at: base + 32, count: 32))
        )
    }

    func endpointContext(slot: Int, dci: Int) -> XHCIEndpointContext {
        let base = Driver.deviceContexts + (slot - 1) * Driver.deviceContextStride + dci * 32
        return XHCIEndpointContext(bytes: ram.readBytes(at: base, count: 32))
    }

    func endpointDCI(_ address: UInt8) -> Int {
        let number = Int(address & 0x0F)
        // xHCI 1.2 §4.5.1: DCI = 2 × endpoint number + direction (1 = IN).
        // DCI 1 is EP0, so EP1 OUT is 2, EP1 IN is 3, EP2 OUT is 4.
        return number * 2 + (address & 0x80 != 0 ? 1 : 0)
    }

    // MARK: Transfers

    /// The EP0 ring address of a slot, provisioned with its terminating Link
    /// TRB the first time the slot needs it.
    func ep0Ring(for slot: Int) -> UInt64 {
        let base = Driver.ep0Ring + (slot - 1) * Driver.ep0RingStride
        if !provisionedEP0Rings.contains(slot) {
            provisionedEP0Rings.insert(slot)
            ram.writeTRB(
                XHCITRB.link(to: ram.address(base), toggleCycle: true),
                at: base + (Driver.ringSize - 1) * 16
            )
        }
        return ram.address(base)
    }

    /// Publishes a control transfer on EP0 and returns its Transfer Event.
    func controlTransfer(slot: Int, setup: USBSetup, dataLength: Int) -> XHCITRB? {
        let buffer = ram.address(Driver.buffer)
        publish(XHCITRB.setupStage(setup: setup), slot: slot, dci: 1)
        if dataLength > 0 {
            publish(
                XHCITRB.dataStage(
                    buffer: buffer, length: dataLength, directionIn: setup.isDeviceToHost
                ),
                slot: slot, dci: 1
            )
        }
        publish(XHCITRB.statusStage(directionIn: !setup.isDeviceToHost), slot: slot, dci: 1)
        write32(0x2000 + UInt64(slot) * 4, 1)
        let events = drainEvents()
        return events.first { $0.type == 32 && $0.eventEndpointID == 1 }
    }

    /// Publishes a control transfer the way edk2's `XhcCreateTransferTrb` does —
    /// IOC set on the Setup, Data and Status Stage TRBs alike — and returns the
    /// TRB addresses it used together with every event it produced, in order.
    func controlTransferReportingEachStage(
        slot: Int, setup: USBSetup, dataLength: Int
    ) -> (addresses: [UInt64], events: [XHCITRB]) {
        var addresses: [UInt64] = []

        var setupTRB = XHCITRB.setupStage(setup: setup)
        setupTRB.interruptOnCompletion = true
        addresses.append(publishAddress(slot: slot, dci: 1))
        publish(setupTRB, slot: slot, dci: 1)
        if dataLength > 0 {
            var dataTRB = XHCITRB.dataStage(
                buffer: ram.address(Driver.buffer), length: dataLength,
                directionIn: setup.isDeviceToHost
            )
            dataTRB.interruptOnCompletion = true
            addresses.append(publishAddress(slot: slot, dci: 1))
            publish(dataTRB, slot: slot, dci: 1)
        }
        var statusTRB = XHCITRB.statusStage(directionIn: !setup.isDeviceToHost)
        statusTRB.interruptOnCompletion = true
        addresses.append(publishAddress(slot: slot, dci: 1))
        publish(statusTRB, slot: slot, dci: 1)
        write32(0x2000 + UInt64(slot) * 4, 1)
        let events = drainEvents().filter { $0.type == 32 && $0.eventEndpointID == 1 }
        return (addresses, events)
    }

    /// The guest address the next TRB published on a ring will occupy.
    private func publishAddress(slot: Int, dci: Int) -> UInt64 {
        let key = RingKey(slot: slot, dci: dci)
        guard let base = ringBase(slot: slot, dci: dci) else { return 0 }
        return ram.address(base + ringIndex[key, default: 0] * 16)
    }

    /// Queues one Normal TRB on a data endpoint and returns the Transfer Event,
    /// or nil when the controller kept it pending.
    func transfer(
        slot: Int, dci: Int, bufferOffset: Int, length: Int,
        chain: Bool = false, interruptOnCompletion: Bool = true
    ) -> XHCITRB? {
        publish(
            XHCITRB.normal(
                buffer: ram.address(bufferOffset), length: length, chain: chain,
                interruptOnCompletion: interruptOnCompletion
            ),
            slot: slot, dci: dci
        )
        write32(0x2000 + UInt64(slot) * 4, UInt32(dci))
        return drainEvents().first { $0.type == 32 && $0.eventEndpointID == UInt8(dci) }
    }

    /// Publishes a TRB without expecting a completion (the NAK path).
    func postTransfer(
        slot: Int, dci: Int, bufferOffset: Int, length: Int, chain: Bool = false
    ) {
        publish(
            XHCITRB.normal(buffer: ram.address(bufferOffset), length: length, chain: chain),
            slot: slot, dci: dci
        )
        write32(0x2000 + UInt64(slot) * 4, UInt32(dci))
    }

    /// Appends a TRB to an endpoint's ring at its producer position. Each ring
    /// holds `ringSize` slots, the last of which is a terminating Link TRB that
    /// the producer skips and the cycle state flips on the way past, exactly as
    /// a real guest driver maintains its rings.
    private func publish(_ trb: XHCITRB, slot: Int, dci: Int) {
        let key = RingKey(slot: slot, dci: dci)
        guard let base = ringBase(slot: slot, dci: dci) else {
            preconditionFailure("no ring configured for slot \(slot) DCI \(dci)")
        }
        let index = ringIndex[key, default: 0]
        var published = trb
        published.cycle = ringCycle[key, default: true]
        ram.writeTRB(published, at: base + index * 16)
        var next = index + 1
        if next == Driver.ringSize - 1 {
            next = 0
            ringCycle[key] = !(ringCycle[key, default: true])
        }
        ringIndex[key] = next
    }

    private func ringBase(slot: Int, dci: Int) -> Int? {
        // Only DCI 1 is EP0; DCI 2 is EP1 OUT with a ring of its own.
        if dci == 1 {
            return Driver.ep0Ring + (slot - 1) * Driver.ep0RingStride
        }
        return endpointRings[RingKey(slot: slot, dci: dci)]
    }

    // MARK: Events

    /// Reads the events the controller has placed on the event ring. Events that
    /// arrived before a command's own completion but were removed from the ring
    /// by `awaitCompletion` come out first, in order.
    func drainEvents(maximum: Int = 64) -> [XHCITRB] {
        var events = deferredEvents
        deferredEvents.removeAll()
        while events.count < maximum {
            let address = Driver.eventSegment + eventIndex * 16
            let trb = ram.readTRB(at: address)
            guard trb.cycle == eventCycle else { break }
            events.append(trb)
            eventIndex += 1
            if eventIndex == Driver.eventSegmentSize {
                eventIndex = 0
                eventCycle.toggle()
            }
        }
        if !events.isEmpty {
            // The guest says it is done with the ring by writing EHB = 1 with
            // the dequeue pointer (xHCI 1.2 §5.5.2.3.3). IMAN.IP is not
            // touched here: only IMAN clears it (§5.5.2.1).
            write64(0x1038, ram.address(Driver.eventSegment + eventIndex * 16) | 0x8)
        }
        return events
    }

    var pendingInterrupt: Bool {
        read32(0x1020) & 1 != 0
    }
}

// MARK: - Enumerating one device

private extension Driver {
    /// The full enumeration sequence for one device on `port`, returning the
    /// slot number.
    func enumerate(_ device: USBDevice, port: Int, ringBase: Int) -> Int? {
        controller.attach(device, port: port)
        guard let slot = enableSlot() else {
            return nil
        }
        let addressed = addressDevice(slot: slot, port: port, ring: ep0Ring(for: slot))
        guard addressed == 1 else {
            return nil
        }

        // SET_ADDRESS: xHCI owns the address, the guest still sends the request.
        let setAddress = USBSetup(
            requestType: 0x00, request: 0x05, value: UInt16(slot), index: 0, length: 0
        )
        let setAddressEvent = controlTransfer(slot: slot, setup: setAddress, dataLength: 0)
        guard setAddressEvent?.completionCode == 1 else {
            return nil
        }

        // GET_DESCRIPTOR(Device) into a 64 byte data stage: 18 bytes come back.
        let getDevice = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
        )
        guard let descriptorEvent = controlTransfer(
            slot: slot, setup: getDevice, dataLength: 64
        ) else {
            return nil
        }
        guard descriptorEvent.completionCode == XHCICompletionCode.shortPacket else {
            return nil
        }
        if ram.readBytes(at: Driver.buffer, count: 18) != device.deviceDescriptor {
            return nil
        }

        // GET_DESCRIPTOR(Configuration): the bundle length comes from byte 2.
        let getConfiguration = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0200, index: 0, length: 255
        )
        let configPrefix = controlTransfer(
            slot: slot, setup: getConfiguration, dataLength: 255
        )
        guard configPrefix?.completionCode == XHCICompletionCode.shortPacket else {
            return nil
        }
        let bundle = ram.readBytes(at: Driver.buffer, count: 9)
        let total = Int(bundle[2]) | Int(bundle[3]) << 8
        let fullConfig = controlTransfer(
            slot: slot, setup: getConfiguration, dataLength: total
        )
        guard total > 0, fullConfig?.completionCode == 1,
              ram.readBytes(at: Driver.buffer, count: total) == device.configurationDescriptor(0)
        else {
            return nil
        }

        let setConfiguration = USBSetup(
            requestType: 0x00, request: 0x09, value: 1, index: 0, length: 0
        )
        let setConfigurationEvent = controlTransfer(
            slot: slot, setup: setConfiguration, dataLength: 0
        )
        guard setConfigurationEvent?.completionCode == 1 else {
            return nil
        }

        let configured = configureEndpoint(
            slot: slot, endpoints: device.dataEndpoints, ringBase: ringBase
        )
        guard configured == 1 else {
            return nil
        }

        return slot
    }
}

// MARK: - Tests

@Suite("xHCI end to end")
struct XHCIEndToEndTests {
    @Test("Keyboard enumeration, then interrupt IN from noData to completion")
    func keyboardFlow() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()

        let slot = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing)
        #expect(slot == 1)
        guard let slot else { return }

        // The device context carries the address the controller allocated.
        let context = driver.deviceContext(slot: slot)
        #expect(context.slot.deviceAddress == UInt8(slot))
        #expect(context.slot.rootHubPortNumber == 1)
        #expect(context.slot.state == .configured)
        #expect(context.slot.contextEntries == 3)
        #expect(context.ep0.state == .running)

        // EP1 IN is DCI 3 and its context matches the descriptor.
        let ep1 = driver.endpointContext(slot: slot, dci: 3)
        #expect(ep1.kind == .interruptIn)
        #expect(ep1.maxPacketSize == 8)
        #expect(ep1.state == .running)
        #expect(keyboard.currentConfiguration == 1)

        // A queued IN with no report pending stays pending.
        driver.postTransfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer, length: 8
        )
        #expect(driver.drainEvents().isEmpty)
        #expect(driver.pendingInterrupt == false)

        // The UI presses 'a'; the callback completes the TD on the UI thread.
        keyboard.press([0x00, 0x00, 0x04, 0, 0, 0, 0, 0])
        let events = driver.drainEvents()
        #expect(events.count == 1)
        #expect(events.first?.completionCode == XHCICompletionCode.success)
        #expect(events.first?.eventSlotID == UInt8(slot))
        #expect(
            driver.ram.readBytes(at: Driver.buffer, count: 8)
                == [0x00, 0x00, 0x04, 0, 0, 0, 0, 0]
        )
        #expect(driver.msi.count >= 1)
        // A driver that never writes IMAN.IP (Windows does not: the message
        // clears it) still sees the interrupter idle after publishing ERDP.
        #expect(driver.pendingInterrupt == false)
    }

    @Test("Ten interrupt rounds each deliver one MSI-X message without an IMAN write")
    func repeatedInterruptRounds() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()
        guard let slot = driver.enumerate(
            keyboard, port: 1, ringBase: Driver.interruptRing
        ) else {
            Issue.record("enumeration failed")
            return
        }
        _ = driver.drainEvents()
        let baseline = driver.msi.count

        // The Windows shape: an event arrives, the handler reads the ring and
        // publishes EHB = 1, and IMAN.IP is never written by software.
        for round in 0..<10 {
            driver.postTransfer(
                slot: slot, dci: 3, bufferOffset: Driver.buffer, length: 8
            )
            keyboard.press([0x04, 0, 0, 0, 0, 0, 0, UInt8(round)])
            let events = driver.drainEvents()
            #expect(events.filter { $0.type == 32 }.count == 1)
        }
        #expect(driver.msi.count - baseline == 10)
        #expect(driver.pendingInterrupt == false)
        #expect(driver.read32(0x1038) & 0x8 == 0)
    }

    @Test("Bulk CBW, media data and CSW over two bulk endpoints")
    func massStorageFlow() {
        let driver = Driver()
        let media = (0..<2048).map { UInt8($0 & 0xFF) }
        let disk = FakeMassStorage(media: media)
        driver.start()

        let slot = driver.enumerate(disk, port: 3, ringBase: Driver.bulkRing)
        #expect(slot == 1)
        guard let slot else { return }

        // EP1 OUT is DCI 2, EP1 IN is DCI 3.
        #expect(driver.endpointContext(slot: slot, dci: 2).kind == .bulkOut)
        #expect(driver.endpointContext(slot: slot, dci: 3).kind == .bulkIn)

        // CBW: 31 bytes, one 2048 byte read.
        var cbw = Array("USBC".utf8)
        cbw.append(contentsOf: [0x78, 0x56, 0x34, 0x12, 0x00, 0x08, 0x00, 0x00])
        cbw.append(0x80)                      // data-in
        cbw.append(0)                         // LUN
        cbw.append(10)                        // CB length
        cbw.append(contentsOf: [0x28, 0, 0, 0, 0, 0, 0, 0, 0x01, 0])
        // The CDB field is sixteen bytes wide, so the wrapper is 31 bytes.
        cbw.append(contentsOf: [UInt8](repeating: 0, count: 6))
        #expect(cbw.count == 31)
        driver.ram.writeBytes(cbw, at: Driver.buffer)
        let outEvent = driver.transfer(
            slot: slot, dci: 2,
            bufferOffset: Driver.buffer, length: 31
        )
        #expect(outEvent?.completionCode == 1)
        #expect(disk.received.count == 1)
        #expect(disk.received.first == cbw)

        // The data phase was queued before the CBW arrived.
        driver.postTransfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer + 0x1000, length: 2048
        )
        disk.announce()
        let dataEvents = driver.drainEvents()
        #expect(dataEvents.count == 1)
        #expect(dataEvents.first?.completionCode == XHCICompletionCode.success)
        #expect(
            driver.ram.readBytes(at: Driver.buffer + 0x1000, count: 2048) == media
        )

        // The CSW follows on the next IN TD.
        let cswEvent = driver.transfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer + 0x2000, length: 13
        )
        #expect(cswEvent?.completionCode == 1)
        let csw = driver.ram.readBytes(at: Driver.buffer + 0x2000, count: 13)
        #expect(csw.count == 13)
        #expect(Array(csw.prefix(4)) == Array("USBS".utf8))
        #expect(Array(csw[4..<8]) == [0x78, 0x56, 0x34, 0x12])
        #expect(csw[12] == 0)
    }

    @Test("Bulk traffic reaches the device with the endpoint addresses from its descriptors")
    func bulkEndpointAddresses() {
        let driver = Driver()
        let disk = FakeMassStorage(media: (0..<512).map { UInt8($0 & 0xFF) })
        driver.start()

        guard let slot = driver.enumerate(disk, port: 3, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        // CBW on EP1 OUT (DCI 2) must arrive as bEndpointAddress 0x01.
        var cbw = Array("USBC".utf8)
        cbw.append(contentsOf: [1, 0, 0, 0, 0, 0x02, 0x00, 0x00, 0x80, 0, 10])
        cbw.append(contentsOf: [0x28, 0, 0, 0, 0, 0, 0, 0, 0x01, 0, 0, 0, 0])
        cbw.append(contentsOf: [UInt8](repeating: 0, count: 3))
        #expect(cbw.count == 31)
        driver.ram.writeBytes(cbw, at: Driver.buffer + 0x4000)
        _ = driver.transfer(
            slot: slot, dci: 2, bufferOffset: Driver.buffer + 0x4000, length: 31
        )
        #expect(disk.receivedAddresses == [0x01])

        // The data phase is a bulk IN on EP1 IN (DCI 3): bEndpointAddress 0x81.
        disk.queueInbound([UInt8](repeating: 0xC3, count: 512))
        _ = driver.transfer(
            slot: slot, dci: 3, bufferOffset: Driver.buffer, length: 512
        )
        #expect(disk.readAddresses.contains(0x81))
    }

    @Test("A DCI can be dropped and added in one Configure Endpoint and stays live")
    func reAddEndpointInOneCommand() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()

        guard let slot = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing) else {
            Issue.record("enumeration failed")
            return
        }
        driver.drainEvents()

        // Linux reconfigures an interface by dropping and adding the same DCI in
        // a single Configure Endpoint (Add = Drop = bit 3). The endpoint must
        // survive that command and keep working afterwards.
        let secondRing = Driver.interruptRing + 0x2000
        driver.ram.writeTRB(
            XHCITRB.link(to: driver.ram.address(secondRing), toggleCycle: true),
            at: secondRing + (Driver.ringSize - 1) * 16
        )
        driver.writeEndpointContext(
            dci: 3, kind: .interruptIn, maxPacketSize: 8, interval: 10,
            dequeuePointer: driver.ram.address(secondRing) | 1
        )
        driver.ram.write32(1 << 3, at: Driver.inputContext)
        driver.ram.write32(0x3 | (1 << 3), at: Driver.inputContext + 4)
        var trb = XHCITRB(parameter: driver.ram.address(Driver.inputContext), status: 0, control: 0)
        trb.type = XHCITRBType.configureEndpoint
        trb.commandSlotID = UInt8(slot)
        let code = driver.command(trb)?.completionCode
        driver.drainEvents()
        #expect(code == XHCICompletionCode.success)
        #expect(
            driver.endpointContext(slot: slot, dci: 3).state == .running
        )

        // The re-created endpoint completes a fresh interrupt IN on its new ring.
        var report = XHCITRB.normal(
            buffer: driver.ram.address(Driver.buffer), length: 8
        )
        report.cycle = true
        driver.ram.writeTRB(report, at: secondRing)
        keyboard.press([0, 0, 0x05, 0, 0, 0, 0, 0])
        let events = driver.drainEvents()
        #expect(events.contains { $0.type == 32 && $0.completionCode == 1 })
        #expect(
            driver.ram.readBytes(at: Driver.buffer, count: 8) == [0, 0, 0x05, 0, 0, 0, 0, 0]
        )
    }

    @Test("A chained bulk read larger than 4 KiB lands in guest RAM in order")    func chainedBulkRead() {
        let driver = Driver()
        let media = (0..<8192).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let disk = FakeMassStorage(media: media)
        driver.start()

        guard let slot = driver.enumerate(disk, port: 2, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        // Four chained Normal TRBs of 2048 bytes each: one descriptor on the
        // bulk IN ring, which Configure Endpoint placed above the OUT ring.
        let base = Driver.bulkRing + 0x1000
        for index in 0..<4 {
            var trb = XHCITRB.normal(
                buffer: driver.ram.address(Driver.buffer + index * 2048),
                length: 2048,
                chain: index < 3,
                interruptOnCompletion: index == 3
            )
            trb.cycle = true
            driver.ram.writeTRB(trb, at: base + index * 16)
        }

        // CBW first so the device has data to give.
        var cbw = Array("USBC".utf8)
        cbw.append(contentsOf: [1, 0, 0, 0, 0, 0x20, 0x00, 0x00, 0x80, 0, 10])
        cbw.append(contentsOf: [0x28, 0, 0, 0, 0, 0, 0, 0, 0x04, 0, 0, 0, 0])
        cbw.append(contentsOf: [UInt8](repeating: 0, count: 3))
        #expect(cbw.count == 31)
        driver.ram.writeBytes(cbw, at: Driver.buffer + 0x4000)
        _ = driver.transfer(
            slot: slot, dci: 2,
            bufferOffset: Driver.buffer + 0x4000, length: 31
        )

        driver.write32(0x2000 + UInt64(slot) * 4, 3)
        let events = driver.drainEvents()
        // One Transfer Event for the whole chained descriptor.
        #expect(events.count == 1)
        #expect(events.first?.completionCode == XHCICompletionCode.success)
        #expect(
            driver.ram.readBytes(at: Driver.buffer, count: 2048) == Array(media.prefix(2048))
        )
    }

    @Test("Three devices hold three slots and deliver events independently")
    func threeDevices() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        let tablet = FakeKeyboard()
        let disk = FakeMassStorage(media: [UInt8](repeating: 0x5A, count: 2048))
        driver.start()

        let keyboardSlot = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing)
        let tabletSlot = driver.enumerate(tablet, port: 2, ringBase: Driver.interruptRing + 0x1000)
        let diskSlot = driver.enumerate(disk, port: 3, ringBase: Driver.bulkRing)

        #expect(keyboardSlot == 1)
        #expect(tabletSlot == 2)
        #expect(diskSlot == 3)
        // Port numbers are recorded per slot.
        #expect(driver.deviceContext(slot: 1).slot.rootHubPortNumber == 1)
        #expect(driver.deviceContext(slot: 2).slot.rootHubPortNumber == 2)
        #expect(driver.deviceContext(slot: 3).slot.rootHubPortNumber == 3)
        // The four root ports sit at 0x0440 with a 0x10 stride: ports 1..4 are
        // 0x0440, 0x0450, 0x0460 and 0x0470.
        #expect(driver.read32(0x0440) & 0x1 != 0)
        #expect(driver.read32(0x0450) & 0x1 != 0)
        #expect(driver.read32(0x0460) & 0x1 != 0)

        guard let keyboardSlot, let tabletSlot else { return }

        driver.postTransfer(
            slot: keyboardSlot, dci: 3,
            bufferOffset: Driver.buffer, length: 8
        )
        driver.postTransfer(
            slot: tabletSlot, dci: 3,
            bufferOffset: Driver.buffer + 0x100, length: 8
        )
        #expect(driver.drainEvents().isEmpty)

        keyboard.press([0, 0, 0x28, 0, 0, 0, 0, 0])   // Enter
        let first = driver.drainEvents()
        #expect(first.count == 1)
        #expect(first.first?.eventSlotID == UInt8(keyboardSlot))

        tablet.press([0, 0x10, 0x20, 0x30, 0x40, 0, 0, 0])
        let second = driver.drainEvents()
        #expect(second.count == 1)
        #expect(second.first?.eventSlotID == UInt8(tabletSlot))
        #expect(
            driver.ram.readBytes(at: Driver.buffer + 0x100, count: 8)
                == [0, 0x10, 0x20, 0x30, 0x40, 0, 0, 0]
        )
    }

    @Test("A stalled bulk IN recovers with Stop Endpoint, Set TR Dequeue and a reset")
    func bulkStallRecovery() {
        let driver = Driver()
        let disk = FakeMassStorage(media: [UInt8](repeating: 0x11, count: 4096))
        driver.start()

        guard let slot = driver.enumerate(disk, port: 3, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        disk.failNextIn()
        driver.postTransfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer, length: 512
        )
        let stalled = driver.drainEvents()
        #expect(stalled.count == 1)
        #expect(stalled.first?.completionCode == XHCICompletionCode.stallError)

        // Recovery: Stop Endpoint, then Set TR Dequeue Pointer with DCS = 1.
        #expect(driver.endpointCommand(XHCITRBType.stopEndpoint, slot: slot, dci: 3) == 1)
        driver.drainEvents()
        let restart = driver.ram.address(Driver.bulkRing + 0x1000 + 16) | 1
        #expect(driver.endpointCommand(
            XHCITRBType.setTRDequeuePointer, slot: slot, dci: 3, parameter: restart
        ) == 1)

        // A Mass Storage Reset through EP0 leaves the rings alone.
        let reset = USBSetup(
            requestType: 0x21, request: 0xFF, value: 0, index: 0, length: 0
        )
        #expect(driver.controlTransfer(slot: slot, setup: reset, dataLength: 0)?
            .completionCode == 1)

        // The driver re-queues the read it abandoned at the new dequeue pointer,
        // and the device now has the payload ready.
        let payload = [UInt8](repeating: 0x5A, count: 512)
        disk.queueInbound(payload)
        driver.postTransfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer + 0x800, length: 512
        )
        disk.announce()
        driver.write32(0x2000 + UInt64(slot) * 4, 3)
        let recovered = driver.drainEvents()
        #expect(recovered.contains { $0.type == 32 && $0.completionCode == 1 })
        #expect(
            driver.ram.readBytes(at: Driver.buffer + 0x800, count: 512) == payload
        )
    }

    @Test("Disable Slot after use frees the slot and stops its transfers")
    func disableSlotTeardown() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()

        guard let slot = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing) else {
            Issue.record("enumeration failed")
            return
        }
        driver.postTransfer(
            slot: slot, dci: 3,
            bufferOffset: Driver.buffer, length: 8
        )
        #expect(driver.drainEvents().isEmpty)

        #expect(driver.disableSlot(slot) == 1)
        let events = driver.drainEvents()
        #expect(events.contains { $0.type == 32 && $0.completionCode == XHCICompletionCode.stopped })
        #expect(driver.ram.read64(at: Driver.dcbaa + slot * 8) == 0)

        // A doorbell for the dead slot is silent.
        keyboard.press([0, 0, 4, 0, 0, 0, 0, 0])
        driver.write32(0x2000 + UInt64(slot) * 4, 3)
        #expect(driver.drainEvents().isEmpty)
    }

    @Test("A guest ring pointer outside RAM never crashes the controller")
    func hostileGuestMemory() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()

        guard let slot = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing) else {
            Issue.record("enumeration failed")
            return
        }

        // Point EP1 IN at an unmapped address and ring its doorbell.
        driver.ram.writeBytes(
            [UInt8](repeating: 0, count: 32), at: Driver.inputContext + 32 + 3 * 32
        )
        var context = XHCIEndpointContext()
        context.kind = .interruptIn
        context.maxPacketSize = 8
        context.dequeuePointer = 0x0000_0000_0000_0000
        context.dequeueCycleState = true
        driver.ram.writeBytes(context.bytes, at: Driver.inputContext + 32 + 3 * 32)
        driver.ram.write32(0x3 | (1 << 3), at: Driver.inputContext + 4)
        driver.ram.write32(0, at: Driver.inputContext)
        var trb = XHCITRB(parameter: driver.ram.address(Driver.inputContext), status: 0, control: 0)
        trb.type = XHCITRBType.configureEndpoint
        trb.commandSlotID = UInt8(slot)
        _ = driver.command(trb)

        driver.write32(0x2000 + UInt64(slot) * 4, 3)
        keyboard.press([0, 0, 4, 0, 0, 0, 0, 0])
        #expect(driver.read32(0x00) == 0x0100_0040)
        #expect(driver.read32(0x0044) & 0x1 == 0)

        // A CRCR pointing outside RAM is equally harmless.
        driver.disableSlot(slot)
        driver.write32(0x0040, 0)
        driver.write64(0x0058, 0x0000_0010_0000_0000 | 1)
        driver.write32(0x0040, 1)
        driver.write32(0x2000, 0)
        #expect(driver.read32(0x0044) & 0x1 == 0)
    }

    @Test("HCRST keeps the attached devices and re-delivers the connect change")
    func hostResetWithDevices() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()
        _ = driver.enumerate(keyboard, port: 1, ringBase: Driver.interruptRing)
        driver.drainEvents()

        driver.write32(0x0040, 2)   // HCRST
        #expect(driver.read32(0x0044) & 0x1 == 1)              // halted
        #expect(driver.read32(0x0440) & 0x1 != 0)              // device still attached
        #expect(driver.read32(0x0440) & 0x2 == 0)              // port disabled again
        #expect(driver.read32(0x0440) & (1 << 17) != 0)        // CSC latched

        // Starting again delivers the latched change. HCRST zeroed CRCR and
        // DCBAAP, so the driver restores them the way Linux's xhci_reset does,
        // then starts the controller.
        driver.restart()
        let events = driver.drainEvents()
        #expect(events.contains { $0.type == 34 && $0.portID == 1 })
        #expect(driver.enableSlot() == 1)
    }

    @Test("edk2's StartDone/EndDone check sees an event for the Setup and the Status TRB")
    func edk2StyleControlTransfer() {
        let driver = Driver()
        let keyboard = FakeKeyboard()
        driver.start()

        // The first request a UEFI driver makes, right after Address Device:
        // GET_DESCRIPTOR(Device) with IOC on all three stage TRBs, so the EP0
        // ring is still empty and the transfer fits between two Link TRBs.
        driver.controller.attach(keyboard, port: 1)
        guard let slot = driver.enableSlot(),
              driver.addressDevice(slot: slot, port: 1, ring: driver.ep0Ring(for: slot)) == 1
        else {
            Issue.record("addressing failed")
            return
        }
        driver.drainEvents()

        // XhcCheckUrbResult only finishes an URB when it has seen both its
        // TrbStart (Setup) and TrbEnd (Status) in the event stream, so edk2
        // sets IOC on every control stage TRB.
        let getDevice = USBSetup(
            requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18
        )
        let request = driver.controlTransferReportingEachStage(
            slot: slot, setup: getDevice, dataLength: 64
        )

        #expect(request.events.count == 3)
        #expect(request.events.map(\.parameter) == request.addresses)
        #expect(request.events.first?.completionCode == XHCICompletionCode.success)
        #expect(request.events.last?.eventSlotID == UInt8(slot))
        #expect(
            driver.ram.readBytes(at: Driver.buffer, count: 18) == keyboard.deviceDescriptor
        )

        // A Setup-only request (no Data Stage) still reports both of its TRBs.
        let setConfiguration = USBSetup(
            requestType: 0x00, request: 0x09, value: 1, index: 0, length: 0
        )
        let statusOnly = driver.controlTransferReportingEachStage(
            slot: slot, setup: setConfiguration, dataLength: 0
        )
        #expect(statusOnly.events.count == 2)
        #expect(statusOnly.events.map(\.parameter) == statusOnly.addresses)
        #expect(statusOnly.events.allSatisfy { $0.completionCode == XHCICompletionCode.success })
    }
}

// MARK: - Immediate data (IDT)

/// A control device that records the host-to-device data stages it receives.
/// Its descriptors are enough for `Driver.enumerate`.
private final class ControlOutSink: USBDevice, @unchecked Sendable {
    let speed: USBSpeed = .highSpeed

    private let lock = NSLock()
    private var controlOuts: [[UInt8]] = []

    let deviceDescriptor: [UInt8] = [
        0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
        0x27, 0x06, 0x01, 0x00, 0x00, 0x01, 0x01, 0x02,
        0x00, 0x01,
    ]

    let configurationBundle: [UInt8] = [
        0x09, 0x02, 0x12, 0x00, 0x01, 0x01, 0x00, 0x80, 0x32,
        0x09, 0x04, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    ]

    var dataEndpoints: [USBEndpoint] { [] }

    /// The data bytes of every class OUT control request, in arrival order.
    var received: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return controlOuts
    }

    func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        index == 0 ? configurationBundle : nil
    }

    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? { nil }

    func controlTransfer(
        setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int
    ) -> USBControlResponse {
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            switch UInt8(truncatingIfNeeded: setup.value >> 8) {
            case 1: return .dataIn(deviceDescriptor)
            case 2: return .dataIn(configurationBundle)
            default: return .stall
            }
        case (0x21, _):
            lock.lock()
            controlOuts.append(dataOut)
            lock.unlock()
            return .none
        default:
            return .none
        }
    }

    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult { .stalled }

    func endpointIn(address: UInt8) -> USBInResult { .noData }

    func reset() {}

    func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {}
}

/// A Normal or Data Stage TRB with IDT set: `parameter` is the payload itself.
private func immediateTRB(type: UInt8, parameter: UInt64, length: Int) -> XHCITRB {
    var trb = XHCITRB(parameter: parameter, status: 0, control: 0)
    trb.transferLength = UInt32(length)
    trb.type = type
    trb.immediateData = true
    trb.interruptOnCompletion = true
    return trb
}

private extension Driver {
    /// A host-to-device control transfer whose Data Stage carries its bytes as
    /// Immediate Data. Returns the Transfer Event for the EP0 ring.
    func immediateControlOut(
        slot: Int, setup: USBSetup, parameter: UInt64, length: Int
    ) -> XHCITRB? {
        publish(XHCITRB.setupStage(setup: setup), slot: slot, dci: 1)
        publish(
            immediateTRB(type: XHCITRBType.dataStage, parameter: parameter, length: length),
            slot: slot, dci: 1
        )
        publish(XHCITRB.statusStage(directionIn: true), slot: slot, dci: 1)
        write32(0x2000 + UInt64(slot) * 4, 1)
        return drainEvents().first { $0.type == 32 && $0.eventEndpointID == 1 }
    }

    /// A bulk OUT Normal TRB whose bytes are Immediate Data on `dci`.
    func immediateNormalOut(
        slot: Int, dci: Int, parameter: UInt64, length: Int
    ) -> XHCITRB? {
        publish(
            immediateTRB(type: XHCITRBType.normal, parameter: parameter, length: length),
            slot: slot, dci: dci
        )
        write32(0x2000 + UInt64(slot) * 4, UInt32(dci))
        return drainEvents().first { $0.type == 32 && $0.eventEndpointID == UInt8(dci) }
    }
}

@Suite("xHCI immediate data")
struct XHCIImmediateDataTests {
    /// Windows' 1-byte HID SET_REPORT(Feature) that the tablet receives empty.
    private static let setReport = USBSetup(
        requestType: 0x21, request: 0x09, value: 0x0300, index: 0, length: 1
    )

    @Test("A control Data Stage with IDT delivers its one parameter byte to the device")
    func controlOutOneByte() {
        let driver = Driver()
        let sink = ControlOutSink()
        driver.start()
        guard let slot = driver.enumerate(sink, port: 1, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        let event = driver.immediateControlOut(
            slot: slot, setup: Self.setReport, parameter: 0x05, length: 1
        )
        #expect(event?.completionCode == 1)
        #expect(sink.received == [[0x05]])
    }

    @Test("A control Data Stage with IDT delivers eight little-endian bytes")
    func controlOutEightBytes() {
        let driver = Driver()
        let sink = ControlOutSink()
        driver.start()
        guard let slot = driver.enumerate(sink, port: 1, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        let setup = USBSetup(requestType: 0x21, request: 0x09, value: 0x0300, index: 0, length: 8)
        let event = driver.immediateControlOut(
            slot: slot, setup: setup, parameter: 0x0807_0605_0403_0201, length: 8
        )
        #expect(event?.completionCode == 1)
        #expect(sink.received == [[1, 2, 3, 4, 5, 6, 7, 8]])
    }

    @Test("A bulk OUT Normal TRB with IDT delivers its parameter bytes, not guest memory")
    func bulkOutImmediate() {
        let driver = Driver()
        let disk = FakeMassStorage(media: [])
        driver.start()
        guard let slot = driver.enumerate(disk, port: 3, ringBase: Driver.bulkRing) else {
            Issue.record("enumeration failed")
            return
        }

        let event = driver.immediateNormalOut(
            slot: slot, dci: 2, parameter: 0x0403_0201, length: 4
        )
        #expect(event?.completionCode == 1)
        #expect(disk.received == [[1, 2, 3, 4]])
    }
}
