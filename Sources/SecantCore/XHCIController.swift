import Foundation

/// xHCI 1.0 host controller on one 32 bit MMIO BAR (xHCI 1.2 chapters 5 and 6).
///
/// The model is deliberately small: eight USB 2 high speed root ports, sixteen
/// slots, one interrupter, 32 byte contexts, no scratchpads, no streams and no
/// hub emulation. It is a `PCIDevice` with a one vector MSI-X capability and an
/// INTx pin, following the same shape as `NVMeController`: a single lock guards
/// all state, and interrupt work is collected into an `Effects` value that is
/// applied after the lock has been released.
///
/// The controller stays ignorant of device classes: everything it knows about
/// the attached hardware comes from the `USBDevice` protocol.
public final class XHCIController: PCIDevice, @unchecked Sendable {
    // MARK: - Public constants

    /// Size of the BAR exposed by the controller.
    public static let barSize: UInt64 = 0x4000
    /// Number of root ports (HCSPARAMS1 MaxPorts).
    public static let portCount = 8
    /// Number of device slots (HCSPARAMS1 MaxSlots).
    public static let slotCount = 16
    /// Number of event ring segment table entries (HCSPARAMS2 MaxERST).
    public static let maxEventRingSegments = 15

    // MARK: - Fixed layout

    private enum Region {
        static let capability: UInt64 = 0x0000
        static let operational: UInt64 = 0x0040
        static let ports: UInt64 = 0x0440
        static let runtime: UInt64 = 0x1000
        static let doorbells: UInt64 = 0x2000
        static let msixTable: UInt64 = 0x3000
        static let pba: UInt64 = 0x3800
    }

    /// Operational register offsets, relative to `Region.operational`.
    private enum Operational {
        static let usbcmd: UInt64 = 0x00
        static let usbsts: UInt64 = 0x04
        static let pagesize: UInt64 = 0x08
        static let dnctrl: UInt64 = 0x14
        static let crcr: UInt64 = 0x18
        static let dcbaap: UInt64 = 0x30
        static let config: UInt64 = 0x38
    }

    /// Runtime register offsets, absolute within the BAR.
    private enum Runtime {
        static let iman: UInt64 = 0x1020
        static let imod: UInt64 = 0x1024
        static let erstsz: UInt64 = 0x1028
        static let erstba: UInt64 = 0x1030
        static let erdp: UInt64 = 0x1038
    }

    private enum CommandBits {
        static let run: UInt32 = 1 << 0
        static let reset: UInt32 = 1 << 1
        static let interruptEnable: UInt32 = 1 << 2
    }

    /// USBSTS bits (xHCI 1.2 table 5-20). The bits this model does not drive
    /// read zero: HSE = 2, SSS/RSS/SRE = 8/9/10, CNR = 11 and HCE = 12.
    private enum StatusBits {
        static let halted: UInt32 = 1 << 0
        static let eventInterrupt: UInt32 = 1 << 3
        static let portChange: UInt32 = 1 << 4
    }

    private enum PortBits {
        static let connectStatus: UInt32 = 1 << 0
        static let enabled: UInt32 = 1 << 1
        static let portReset: UInt32 = 1 << 4
        static let connectChange: UInt32 = 1 << 17
        static let enableChange: UInt32 = 1 << 18
        static let resetChange: UInt32 = 1 << 21
        /// Change bits a guest clears by writing ones.
        static let changeMask: UInt32 = connectChange | enableChange | resetChange
            | (1 << 19) | (1 << 20) | (1 << 22) | (1 << 23)
        /// Port Power. HCCPARAMS1 advertises PPC = 0, which means the port has
        /// no power switch and the controller cannot remove VBUS: xHCI 1.2
        /// §5.4.8 requires PP to read one for every port in that case, whether
        /// or not anything is attached. Windows' usbxhci writes PP = 1 and gives
        /// up on the whole controller when it reads zero back, so this bit is
        /// always driven and a write to it is ignored.
        static let portPower: UInt32 = 1 << 9
        /// Read value of an empty port: PP set, PLS = RxDetect (5) and no port
        /// speed, because nothing is attached.
        static let empty: UInt32 = portPower | 0x0000_00A0
        /// Read value of a connected port before a reset: CCS set, PP set, PLS =
        /// RxDetect. The port speed bits (13:10) are added from the attached
        /// device, so a full speed device reads as full speed.
        static let connected: UInt32 = portPower | 0x0000_00A1

        /// PORTSC Port Speed encoding (xHCI 1.2 table 5-27).
        static func speedBits(_ speed: USBSpeed) -> UInt32 {
            UInt32(speed.rawValue & 0xF) << 10
        }
    }

    private enum InterrupterBits {
        static let pending: UInt32 = 1 << 0
        static let enabled: UInt32 = 1 << 1
    }

    /// Event Ring Dequeue Pointer bits (xHCI 1.2 §5.5.2.3.3).
    private enum EventRingBits {
        /// Event Handler Busy: set when the controller places an event, cleared
        /// by the guest writing one to bit 3 of ERDP (RW1C). While it is set
        /// the controller raises no further interrupt (§4.17.2).
        static let handlerBusy: UInt64 = 1 << 3
        /// Dequeue Segment Index, bits 2:0. Only one segment is ever reported.
        static let dequeueSegmentMask: UInt64 = 0x7
    }

    // MARK: - Nested state

    private final class EndpointState {
        let dci: Int
        var kind: XHCIEndpointContext.Kind
        var endpointNumber: Int
        var maxPacketSize: Int
        var interval: UInt8
        var walker: XHCIRingWalker
        var halted = false
        var stopped = false
        /// First TRB of a Transfer Descriptor that Stop Endpoint abandoned. The
        /// endpoint context reports this as the dequeue pointer, because a
        /// stopped descriptor has not been consumed.
        var stoppedDequeue: UInt64?
        /// Set when the device answered noData (IN) or notReady (OUT): the
        /// descriptor is still queued and `pollDevice` will retry it.
        var awaitingDevice = false
        /// Set when the walker found the next slot still being written and the
        /// controller reserved a re-read. Nothing else will fetch that TRB (an
        /// OUT endpoint waits for its doorbell, an IN one for the device), so
        /// the reservation is what keeps the transfer from stalling until the
        /// guest gives up. One per endpoint: a second torn read does not stack.
        var retryScheduled = false
        /// Bytes the device returned that the current Transfer Descriptor has not
        /// consumed yet. A device hands over a whole payload, while a chained
        /// descriptor is split over several Normal TRBs, so the tail is carried
        /// into the following TRBs (and following descriptors) rather than lost.
        var pendingData: [UInt8] = []
        /// Read cursor into `pendingData`. Advancing it per TRB keeps the large
        /// payload single copy; `trimPending()` reclaims the consumed prefix.
        var pendingOffset = 0

        /// Bytes still waiting for a TRB buffer.
        var pendingCount: Int { pendingData.count - pendingOffset }

        /// Drops the bytes already handed to the guest. Copying the remainder
        /// once per descriptor keeps the walk linear in the payload size.
        func trimPending() {
            if pendingOffset >= pendingData.count {
                pendingData.removeAll(keepingCapacity: true)
                pendingOffset = 0
            } else if pendingOffset > 0 && pendingOffset >= pendingData.count / 2 {
                pendingData.removeFirst(pendingOffset)
                pendingOffset = 0
            }
        }

        func discardPending() {
            pendingData.removeAll(keepingCapacity: true)
            pendingOffset = 0
        }

        // Accumulators for the Transfer Descriptor being walked. A descriptor is
        // one Normal TRB, or a run of them joined by the Chain bit, and it
        // reports at every TRB whose IOC bit is set (xHCI 1.2 §4.10.1.1).
        var inDescriptor = false
        var descriptorLength = 0
        var descriptorTransferred = 0
        var descriptorShort = false
        var descriptorBufferError = false
        /// Bytes the descriptor has moved as of the last Event Data TRB. An
        /// Event Data report carries the bytes since that point as its EDTLA
        /// (xHCI 1.2 §6.4.2.1), and the position advances to the new total.
        var eventDataTransferred = 0
        /// Whether the current descriptor has already produced an event. The
        /// last TRB of a descriptor reports even without IOC when it has not,
        /// so every Transfer Descriptor completes exactly once at the latest.
        var reportedInDescriptor = false

        /// Forgets the partially walked descriptor.
        func resetDescriptor() {
            inDescriptor = false
            descriptorLength = 0
            descriptorTransferred = 0
            descriptorShort = false
            descriptorBufferError = false
            eventDataTransferred = 0
            reportedInDescriptor = false
        }

        init(
            dci: Int,
            kind: XHCIEndpointContext.Kind,
            maxPacketSize: Int,
            interval: UInt8,
            walker: XHCIRingWalker
        ) {
            self.dci = dci
            self.kind = kind
            // xHCI 1.2 §4.5.1: DCI = 2 × endpoint number + direction + 1, so
            // EP n OUT is DCI 2n and EP n IN is DCI 2n+1. DCI 1 is EP0 (control).
            self.endpointNumber = dci == 1 ? 0 : dci / 2
            self.maxPacketSize = maxPacketSize
            self.interval = interval
            self.walker = walker
        }

        /// bEndpointAddress as the device sees it. The DCI decides both halves:
        /// odd DCI is IN, and `dci / 2` is the endpoint number (xHCI 1.2 §4.5.1).
        var isIn: Bool { dci > 1 && dci & 1 == 1 }

        /// bEndpointAddress as the device sees it.
        var endpointAddress: UInt8 {
            UInt8(endpointNumber) | (isIn ? 0x80 : 0x00)
        }
    }

    private final class Slot {
        var enabled = false
        var device: USBDevice?
        var port = 0
        var address: UInt8 = 0
        var context = XHCISlotContext(
            speed: .highSpeed, contextEntries: 1, rootHubPortNumber: 0
        )
        var deviceContextAddress: UInt64 = 0
        var endpoints: [Int: EndpointState] = [:]
    }

    private final class Port {
        var device: USBDevice?
        var changeBits: UInt32 = 0
        var enabled = false
        var portPowerManagement: UInt32 = 0
        var linkPowerManagementControl: UInt32 = 0
    }

    /// Interrupt work collected under the lock and performed after unlocking.
    private struct Effects {
        var line: Bool?
        var messages: [(address: UInt64, data: UInt32)] = []
    }

    private struct MSIXEntry {
        var address: UInt64 = 0
        var data: UInt32 = 0
        var masked = false
    }

    // MARK: - State

    private let memory: GuestMemory
    private let lock = NSLock()

    private var interruptHandler: ((Bool) -> Void)?
    private var msiSignal: ((UInt64, UInt32) -> Void)?
    private var lineActive = false

    // Operational registers.
    private var usbcmd: UInt32 = 0
    private var halted = true
    private var eventInterrupt = false
    private var portChange = false
    private var dnctrl: UInt32 = 0
    private var crcr: UInt64 = 0
    private var dcbaap: UInt64 = 0
    private var config: UInt32 = 0

    // Runtime registers. They survive a host controller reset.
    private var iman: UInt32 = 0
    private var imod: UInt32 = 0
    private var erstsz: UInt32 = 0
    private var erstba: UInt64 = 0
    private var erdp: UInt64 = 0
    /// Event Handler Busy (ERDP bit 3), kept apart from `erdp` because ERDP
    /// only carries the pointer and EHB is a separate read/write-one-to-clear
    /// bit (xHCI 1.2 §5.5.2.3.3).
    private var eventHandlerBusy = false
    private var eventRing: XHCIEventRing?
    private var eventQueue: [XHCITRB] = []
    /// Set when the event ring had no room, so the guest is told with an Event
    /// Ring Full event once space appears.
    private var eventRingFullLatched = false
    /// Safety bound for one doorbell write. The controller drains a ring until
    /// it runs dry, so this never limits ordinary work; it only stops a
    /// livelock caused by a wrong cycle bit (a ring that keeps handing back
    /// owned TRBs). Sixteen thousand TRBs is many times any ring a guest
    /// builds, so a long chained descriptor is never cut short.
    private static let maximumRingWalk = 16384

    private var commandRing = XHCIRingWalker(address: 0, cycle: true)
    /// Set while a re-read of the command ring is reserved for a slot the guest
    /// was still writing. One at a time, like an endpoint's reservation.
    private var commandRetryScheduled = false

    private var ports = (0..<XHCIController.portCount).map { _ in Port() }
    private var slots = (0..<XHCIController.slotCount).map { _ in Slot() }

    // MSI-X capability state: one vector, table size minus one is zero.
    private var msixControl: UInt16 = 0
    private var msixTable = [MSIXEntry()]
    private var pendingVectors: UInt32 = 0

    // MARK: - Init and PCI identity

    public init(memory: GuestMemory) {
        self.memory = memory
    }

    public var vendorID: UInt16 { 0x5848 }
    public var deviceID: UInt16 { 0x0003 }
    public var revisionID: UInt8 { 0x01 }
    /// Base class 0x0C (serial bus), subclass 0x03 (USB), interface 0x30 (xHCI).
    public var classCode: UInt32 { 0x0C_03_30 }
    public var subsystemVendorID: UInt16 { 0x5848 }
    public var subsystemID: UInt16 { 0x0003 }
    public var interruptPin: UInt8 { 1 }

    public var bars: [PCIBar?] {
        var bars: [PCIBar?] = [PCIBar(size: Self.barSize)]
        bars.append(contentsOf: Array(repeating: nil, count: 5))
        return bars
    }

    public var capabilities: [PCICapability] {
        lock.lock()
        let body = msixCapabilityBodyLocked()
        lock.unlock()
        return [PCICapability(id: 0x11, body: body)]
    }

    /// Installs the MSI-X delivery callback; `data` is the INTID.
    public func connectMSI(_ signal: @escaping (_ address: UInt64, _ data: UInt32) -> Void) {
        lock.lock()
        msiSignal = signal
        lock.unlock()
    }

    public func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        interruptHandler = setLevel
        lock.unlock()
    }

    /// Where a deferred re-read of a ring slot is run.
    ///
    /// The contract matches `USBMassStorageBOT.notificationExecutor`: run
    /// `body` asynchronously, never synchronously on the caller's thread. The
    /// caller holds the controller's lock when it asks for the re-read, so an
    /// inline call would deadlock. The VMM's executor also takes
    /// `dataAbortLock`, keeping the re-read out of a warm reset.
    ///
    /// Unset by default: a controller nobody drives in the background (most
    /// tests) then behaves as it always did and leaves a torn TRB for the next
    /// doorbell or poll.
    public var retryScheduler: (@Sendable (@escaping @Sendable () -> Void) -> Void)?

    /// Replaces the guest RAM read of a ring slot. Used by tests to hold a slot
    /// in the "still being written" state: return nil to read guest RAM, or the
    /// outcome to report for that address.
    var trbReadHook: ((UInt64) -> XHCITRBRead?)?

    /// Reads the slot the walker points at, honouring `trbReadHook`.
    private func peekLocked(_ walker: XHCIRingWalker) -> XHCITRBRead {
        if let hook = trbReadHook, let outcome = hook(walker.address) {
            return outcome
        }
        return walker.peekOutcome(memory: memory)
    }

    // MARK: - Capability

    private func msixCapabilityBodyLocked() -> [UInt8] {
        var body: [UInt8] = []
        append16(&body, msixControl)
        append32(&body, UInt32(Region.msixTable))
        append32(&body, UInt32(Region.pba))
        return body
    }

    public func capabilityBody(capabilityIndex: Int) -> [UInt8] {
        guard capabilityIndex == 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return msixCapabilityBodyLocked()
    }

    public func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32) {
        guard capabilityIndex == 0, size > 0, offset < 10 else { return }

        var effects = Effects()
        lock.lock()
        let wasEnabled = msixEnabled
        for index in 0..<size {
            let position = offset + index
            guard position < 2 else { break }
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt32(index)))
            applyMSIXControlByte(position, byte)
        }
        if wasEnabled && !msixEnabled {
            // MSI-X gave way to INTx, so held messages are dropped.
            pendingVectors = 0
        }
        effects.messages.append(contentsOf: deliverPendingMessagesLocked())
        updateInterruptLocked(effects: &effects)
        lock.unlock()
        apply(effects)
    }

    private func applyMSIXControlByte(_ position: Int, _ byte: UInt8) {
        switch position {
        case 0:
            // Bits 10:0 are the table size and read only.
            msixControl = (msixControl & 0xFF00) | UInt16(byte)
        case 1:
            let tableSize = msixControl & 0x07FF
            let low = msixControl & 0x00FF
            msixControl = low | (UInt16(byte) << 8) | tableSize
        default:
            break
        }
    }

    // MARK: - Attach and detach

    /// Attaches a device to a root port (1 based). Attaching over an occupied
    /// port detaches the old device first.
    public func attach(_ device: USBDevice, port: Int) {
        guard port >= 1, port <= Self.portCount else { return }
        var effects = Effects()
        lock.lock()
        attachLocked(device, port: port, effects: &effects)
        lock.unlock()
        apply(effects)
    }

    /// Detaches whatever occupies the port (port 0 detaches nothing).
    public func detach(port: Int) {
        guard port >= 1, port <= Self.portCount else { return }
        var effects = Effects()
        lock.lock()
        detachLocked(port: port, effects: &effects)
        lock.unlock()
        apply(effects)
    }

    private func attachLocked(_ device: USBDevice, port: Int, effects: inout Effects) {
        if ports[port - 1].device != nil {
            detachLocked(port: port, effects: &effects)
        }
        let entry = ports[port - 1]
        entry.device = device
        entry.enabled = false
        entry.changeBits |= PortBits.connectChange

        device.setDataReady { [weak self] device in
            self?.pollDevice(device)
        }

        if !halted {
            portChange = true
            enqueueEventLocked(XHCITRB.portStatusChangeEvent(port: UInt8(port)), effects: &effects)
        }
    }

    private func detachLocked(port: Int, effects: inout Effects) {
        let entry = ports[port - 1]
        guard entry.device != nil else { return }
        entry.device?.setDataReady(nil)
        entry.device = nil
        entry.enabled = false
        entry.changeBits |= PortBits.connectChange

        for slot in slots where slot.enabled && slot.port == port {
            completePendingLocked(
                slot: slot,
                code: XHCICompletionCode.stopped,
                effects: &effects
            )
            disableSlotLocked(slot: slot, zeroContext: true, effects: &effects)
        }

        if !halted {
            portChange = true
            enqueueEventLocked(XHCITRB.portStatusChangeEvent(port: UInt8(port)), effects: &effects)
        }
    }

    // MARK: - Polling

    /// Re-polls a device's endpoints after the device announced data. Called
    /// from the host UI thread through the `setDataReady` callback.
    public func pollDevice(_ device: USBDevice) {
        var effects = Effects()
        lock.lock()
        guard !halted else {
            lock.unlock()
            return
        }
        for (index, slot) in slots.enumerated() where slot.enabled && slot.device === device {
            for dci in slot.endpoints.keys.sorted() {
                // The control endpoint (DCI 1) is driven by its own state
                // machine and its ring holds Setup/Data/Status TRBs, which the
                // transfer walker must not touch. A data IN endpoint is always
                // worth a poll; a data OUT endpoint only when it answered
                // notReady, so a descriptor waits for its doorbell otherwise.
                guard let endpoint = slot.endpoints[dci], endpoint.kind != .control else {
                    continue
                }
                guard endpoint.isIn || endpoint.awaitingDevice else { continue }
                processEndpointLocked(
                    slot: slot,
                    slotID: index + 1,
                    endpoint: endpoint,
                    effects: &effects,
                    fromPoll: true
                )
            }
        }
        lock.unlock()
        apply(effects)
    }

    // MARK: - BAR access

    public func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        guard bar == 0, size > 0, offset < Self.barSize else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        var value: UInt64 = 0
        var index = 0
        while index < size {
            let position = offset + UInt64(index)
            let aligned = position & ~UInt64(3)
            let shift = Int(position & 3) * 8
            let take = min(4 - Int(position & 3), size - index)
            let dword = UInt64(readDwordLocked(at: aligned))
            let mask: UInt64 = take >= 4 ? 0xFFFF_FFFF : ((UInt64(1) << (take * 8)) - 1)
            value |= ((dword >> shift) & mask) << (8 * index)
            index += take
        }
        return value
    }

    public func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        guard bar == 0, size > 0, offset < Self.barSize else { return }
        var effects = Effects()
        lock.lock()
        var index = 0
        while index < size {
            let position = offset + UInt64(index)
            let aligned = position & ~UInt64(3)
            let byteOffset = Int(position & 3)
            let take = min(4 - byteOffset, size - index)

            var merged = readDwordLocked(at: aligned)
            var byteMask: UInt32 = 0
            for step in 0..<take {
                let shift = UInt32((byteOffset + step) * 8)
                let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index + step)))
                merged = (merged & ~(UInt32(0xFF) << shift)) | (UInt32(byte) << shift)
                byteMask |= UInt32(0xFF) << shift
            }
            writeDwordLocked(at: aligned, value: merged, byteMask: byteMask, effects: &effects)
            index += take
        }
        lock.unlock()
        apply(effects)
    }

    // MARK: - Register reads

    private func readDwordLocked(at offset: UInt64) -> UInt32 {
        switch offset {
        case Region.capability..<Region.operational:
            return capabilityDwordLocked(at: Int(offset))
        case Region.operational..<Region.ports:
            return operationalDwordLocked(at: offset - Region.operational)
        case Region.ports..<(Region.ports + UInt64(Self.portCount * 0x10)):
            let relative = Int(offset - Region.ports)
            return portDwordLocked(port: relative / 0x10, index: relative % 0x10)
        case Region.runtime..<(Region.runtime + 0x40):
            return runtimeDwordLocked(at: offset - Region.runtime)
        case Region.doorbells..<(Region.doorbells + 0x100):
            return 0
        case Region.msixTable..<Region.pba:
            return msixTableDwordLocked(at: Int(offset - Region.msixTable))
        case Region.pba..<Self.barSize:
            return pbaDwordLocked(at: Int(offset - Region.pba))
        default:
            return 0
        }
    }

    private func capabilityDwordLocked(at offset: Int) -> UInt32 {
        switch offset {
        case 0x00:
            // CAPLENGTH 0x40 in bits 7:0, HCIVERSION 0x0100 in bits 31:16.
            return 0x0100_0040
        case 0x04:
            return UInt32(Self.portCount) << 24 | UInt32(1) << 8 | UInt32(Self.slotCount)
        case 0x08:
            // MaxERST is the number of event ring segments minus one, so 0xE
            // advertises the fifteen segments `maxEventRingSegments` allows.
            // SPR and scratchpad buffers are zero.
            return UInt32(Self.maxEventRingSegments - 1)
        case 0x0C:
            return 0
        case 0x10:
            // AC64, CSZ=0, PPC=0, xECP = 0x20.
            return 0x0008_0001
        case 0x14:
            return UInt32(Region.doorbells)
        case 0x18:
            return UInt32(Region.runtime)
        case 0x1C:
            return 0
        case 0x20:
            // One Supported Protocol capability (USB 2.0), last in the list, so
            // the Next Capability Pointer (bits 15:8) is zero.
            return 0x0200_0002
        case 0x24:
            return 0x2042_5355
        case 0x28:
            // CPO = 1, CPC = portCount (all ports are USB 2).
            return 0x0000_0001 | UInt32(Self.portCount) << 8
        case 0x2C:
            return 0
        default:
            return 0
        }
    }

    private func operationalDwordLocked(at offset: UInt64) -> UInt32 {
        switch offset {
        case Operational.usbcmd:
            return usbcmd & ~CommandBits.reset
        case Operational.usbsts:
            var value: UInt32 = halted ? StatusBits.halted : 0
            if eventInterrupt { value |= StatusBits.eventInterrupt }
            if portChange { value |= StatusBits.portChange }
            // HSE, SSS, RSS, SRE, CNR and HCE are not modelled and read zero.
            return value
        case Operational.pagesize:
            return 1
        case Operational.dnctrl:
            return dnctrl
        case Operational.crcr:
            return UInt32(truncatingIfNeeded: crcr)
        case Operational.crcr + 4:
            return UInt32(truncatingIfNeeded: crcr >> 32)
        case Operational.dcbaap:
            return UInt32(truncatingIfNeeded: dcbaap)
        case Operational.dcbaap + 4:
            return UInt32(truncatingIfNeeded: dcbaap >> 32)
        case Operational.config:
            return config
        default:
            return 0
        }
    }

    private func portDwordLocked(port: Int, index: Int) -> UInt32 {
        let entry = ports[port]
        switch index {
        case 0x0:
            var value: UInt32
            if let device = entry.device {
                value = PortBits.connected | PortBits.speedBits(device.speed)
            } else {
                value = PortBits.empty
            }
            if entry.enabled { value |= PortBits.enabled }
            value |= entry.changeBits
            return value
        case 0x4:
            return entry.portPowerManagement
        case 0x8:
            return 0
        case 0xC:
            return entry.linkPowerManagementControl
        default:
            return 0
        }
    }

    private func runtimeDwordLocked(at offset: UInt64) -> UInt32 {
        switch offset {
        case 0x00:
            return 0
        case 0x20:
            return iman
        case 0x24:
            return imod
        case 0x28:
            return erstsz
        case 0x30:
            return UInt32(truncatingIfNeeded: erstba)
        case 0x34:
            return UInt32(truncatingIfNeeded: erstba >> 32)
        case 0x38:
            var value = UInt32(truncatingIfNeeded: erdp)
                & ~UInt32(EventRingBits.dequeueSegmentMask)
            if eventHandlerBusy { value |= UInt32(EventRingBits.handlerBusy) }
            return value
        case 0x3C:
            return UInt32(truncatingIfNeeded: erdp >> 32)
        default:
            return 0
        }
    }

    private func msixTableDwordLocked(at offset: Int) -> UInt32 {
        let entry = msixTable[0]
        switch offset {
        case 0x0:
            return UInt32(truncatingIfNeeded: entry.address)
        case 0x4:
            return UInt32(truncatingIfNeeded: entry.address >> 32)
        case 0x8:
            return entry.data
        case 0xC:
            return entry.masked ? 1 : 0
        default:
            return 0
        }
    }

    private func pbaDwordLocked(at offset: Int) -> UInt32 {
        offset == 0 && pendingVectors & 1 != 0 ? 1 : 0
    }

    // MARK: - Register writes

    private func writeDwordLocked(
        at offset: UInt64,
        value: UInt32,
        byteMask: UInt32,
        effects: inout Effects
    ) {
        if offset >= Region.doorbells && offset < Region.doorbells + 0x100 {
            handleDoorbellLocked(offset: offset, value: value, effects: &effects)
            return
        }

        switch offset {
        case Region.operational + Operational.usbcmd:
            writeCommandRegisterLocked(value: value, byteMask: byteMask, effects: &effects)

        case Region.operational + Operational.usbsts:
            // EINT, PCD, HSE and HCE are write-one-to-clear.
            if byteMask & 0xFF != 0 {
                if value & StatusBits.eventInterrupt != 0 { eventInterrupt = false }
                if value & StatusBits.portChange != 0 { portChange = false }
            }
            updateInterruptLocked(effects: &effects)

        case Region.operational + Operational.dnctrl:
            dnctrl = value

        case Region.operational + Operational.crcr:
            guard halted else { return }
            let high = UInt32(truncatingIfNeeded: crcr >> 32)
            crcr = (UInt64(high) << 32) | UInt64(value)
            commandRing = XHCIRingWalker(address: crcr & ~UInt64(0x3F), cycle: crcr & 1 != 0)

        case Region.operational + Operational.crcr + 4:
            guard halted else { return }
            let low = UInt32(truncatingIfNeeded: crcr)
            crcr = (UInt64(value) << 32) | UInt64(low)
            commandRing = XHCIRingWalker(address: crcr & ~UInt64(0x3F), cycle: crcr & 1 != 0)

        case Region.operational + Operational.dcbaap:
            dcbaap = (dcbaap & 0xFFFF_FFFF_0000_0000) | UInt64(value)

        case Region.operational + Operational.dcbaap + 4:
            dcbaap = (dcbaap & 0x0000_0000_FFFF_FFFF) | (UInt64(value) << 32)

        case Region.operational + Operational.config:
            // MaxSlotsEn limits slots, not ports (xHCI 1.2 §5.4.7).
            config = min(value & 0xFF, UInt32(Self.slotCount))

        case Region.ports..<(Region.ports + UInt64(Self.portCount * 0x10)):
            let relative = Int(offset - Region.ports)
            handlePortWriteLocked(
                port: relative / 0x10,
                index: relative % 0x10,
                value: value,
                byteMask: byteMask,
                effects: &effects
            )

        case Runtime.iman:
            if byteMask & 0xFF != 0 && value & InterrupterBits.pending != 0 {
                // RW1C. With INTx this is the only way the line goes down; the
                // message-signalled case already cleared IP when it sent.
                iman &= ~InterrupterBits.pending
                // The guest acknowledged the interrupt, not the events. If it
                // has not caught up with the ring and is not still busy with
                // it, the interrupter has to stay pending or the unread events
                // would wait for an interrupt that already went out (§4.17.2).
                raiseInterruptForUnreadEventsLocked(effects: &effects)
            }
            if byteMask & 0xFF00 != 0 {
                if value & InterrupterBits.enabled != 0 {
                    iman |= InterrupterBits.enabled
                } else {
                    iman &= ~InterrupterBits.enabled
                }
            }
            updateInterruptLocked(effects: &effects)

        case Runtime.imod:
            imod = value

        case Runtime.erstsz:
            erstsz = value & 0xFFFF
            eventRing = nil
            flushEventsLocked(effects: &effects)

        case Runtime.erstba:
            erstba = (erstba & 0xFFFF_FFFF_0000_0000) | UInt64(value)
            eventRing = nil
            flushEventsLocked(effects: &effects)

        case Runtime.erstba + 4:
            erstba = (erstba & 0x0000_0000_FFFF_FFFF) | (UInt64(value) << 32)
            eventRing = nil
            flushEventsLocked(effects: &effects)

        case Runtime.erdp:
            erdp = (erdp & 0xFFFF_FFFF_0000_0000)
                | UInt64(value & ~UInt32(EventRingBits.dequeueSegmentMask | 0x8))
            if byteMask & UInt32(EventRingBits.handlerBusy) != 0
                && value & UInt32(EventRingBits.handlerBusy) != 0 {
                // RW1C: the guest says it has finished with the ring.
                eventHandlerBusy = false
            }
            eventRing?.dequeuePointer = erdp
            // An ERDP write never clears IMAN.IP (§5.5.2.1); with MSI-X the
            // message already did, and with INTx the guest clears it itself.
            flushEventsLocked(effects: &effects)
            raiseInterruptForUnreadEventsLocked(effects: &effects)
            updateInterruptLocked(effects: &effects)

        case Runtime.erdp + 4:
            erdp = (erdp & 0x0000_0000_FFFF_FFFF) | (UInt64(value) << 32)
            eventRing?.dequeuePointer = erdp
            flushEventsLocked(effects: &effects)
            raiseInterruptForUnreadEventsLocked(effects: &effects)
            updateInterruptLocked(effects: &effects)

        case Region.msixTable..<Region.pba:
            writeMSIXTableLocked(
                offset: Int(offset - Region.msixTable),
                value: value,
                byteMask: byteMask
            )
            effects.messages.append(contentsOf: deliverPendingMessagesLocked())
            updateInterruptLocked(effects: &effects)

        default:
            break
        }
    }

    private func writeCommandRegisterLocked(
        value: UInt32,
        byteMask: UInt32,
        effects: inout Effects
    ) {
        // HCRST is write-one-to-reset and self clearing.
        if byteMask & 0xFF != 0 && value & CommandBits.reset != 0 {
            hostControllerResetLocked(effects: &effects)
            return
        }

        let run = value & CommandBits.run != 0
        let wasRunning = !halted

        usbcmd = value & (CommandBits.run | CommandBits.interruptEnable | 0xC0)
        usbcmd &= ~CommandBits.reset

        if run && halted {
            halted = false
            commandRing = XHCIRingWalker(address: crcr & ~UInt64(0x3F), cycle: crcr & 1 != 0)
            flushLatchedPortChangesLocked(effects: &effects)
        } else if !run && wasRunning {
            halted = true
        }
        updateInterruptLocked(effects: &effects)
    }

    private func handlePortWriteLocked(
        port: Int,
        index: Int,
        value: UInt32,
        byteMask: UInt32,
        effects: inout Effects
    ) {
        let entry = ports[port]
        switch index {
        case 0x0:
            // Change bits are write-one-to-clear.
            entry.changeBits &= ~(value & PortBits.changeMask & byteMask)

            // PED is RW1CS (xHCI 1.2 table 5-27): writing one while the port is
            // enabled disables it and reports PEC. Writing zero does nothing.
            // CCS keeps reading one: the device is still attached, it is only
            // the link that was taken down.
            if byteMask & 0x02 != 0 && value & PortBits.enabled != 0 && entry.enabled {
                entry.enabled = false
                entry.changeBits |= PortBits.enableChange
                portChange = true
                enqueueEventLocked(
                    XHCITRB.portStatusChangeEvent(port: UInt8(port + 1)),
                    effects: &effects
                )
            }

            // PR is write-one-to-start; V4d completes the reset inside the write.
            if byteMask & 0x10 != 0 && value & PortBits.portReset != 0 {
                if entry.device != nil {
                    performPortResetLocked(port: port, effects: &effects)
                }
            }
        case 0x4:
            entry.portPowerManagement = value
        case 0xC:
            entry.linkPowerManagementControl = value
        default:
            break
        }
    }

    private func performPortResetLocked(port: Int, effects: inout Effects) {
        let entry = ports[port]
        guard let device = entry.device else { return }
        device.reset()
        entry.enabled = true
        entry.changeBits |= PortBits.resetChange

        // A reset restarts the device's transfer rings from the guest's view:
        // pending descriptors are abandoned with Stopped.
        for slot in slots where slot.enabled && slot.port == port + 1 {
            completePendingLocked(
                slot: slot,
                code: XHCICompletionCode.stopped,
                effects: &effects
            )
        }

        portChange = true
        enqueueEventLocked(XHCITRB.portStatusChangeEvent(port: UInt8(port + 1)), effects: &effects)
    }

    private func flushLatchedPortChangesLocked(effects: inout Effects) {
        for (index, entry) in ports.enumerated()
        where entry.changeBits & PortBits.connectChange != 0 {
            portChange = true
            enqueueEventLocked(
                XHCITRB.portStatusChangeEvent(port: UInt8(index + 1)),
                effects: &effects
            )
        }
    }

    // MARK: - Host controller reset

    /// Warm reset (V4e): the HCRST path once, followed by a `reset()` of every
    /// attached device, so the controller and its ports read as they do after
    /// construction.
    ///
    /// The runtime registers are kept, as they are across HCRST (xHCI 1.2
    /// §5.4.1), so a guest that had them programmed can run again after
    /// reprogramming the operational set alone. USBCMD is cleared, so the
    /// interrupter's latched IP no longer drives anything and the INTx line is
    /// lowered; the IP bit itself is preserved with the rest of IMAN.
    ///
    /// Ports keep their attached devices but drop PED, and each connected port
    /// holds a fresh connect change. The controller is halted afterwards, so no
    /// Port Status Change Event is queued yet: the next RUN flushes the latched
    /// changes, exactly as it does for a device attached before RUN.
    public func reset() {
        var effects = Effects()
        lock.lock()
        hostControllerResetLocked(effects: &effects)
        for entry in ports {
            // HCRST has already disabled every port and kept only the connect
            // change; the device itself still has to return to its default
            // state (configuration 0, empty report queues, BOT idle).
            guard let device = entry.device else { continue }
            device.reset()
            entry.changeBits |= PortBits.connectChange
        }
        lock.unlock()
        apply(effects)
    }

    private func hostControllerResetLocked(effects: inout Effects) {
        usbcmd = 0
        halted = true
        eventInterrupt = false
        portChange = false
        dnctrl = 0
        crcr = 0
        dcbaap = 0
        config = 0
        commandRing = XHCIRingWalker(address: 0, cycle: true)
        cancelCommandRetryLocked()
        eventQueue.removeAll()
        eventRingFullLatched = false
        // EHB describes the guest's progress through the ring, and the reset
        // throws away every event the controller had placed. The pointer stays
        // (the runtime registers survive HCRST, §5.4.1) but the handler is no
        // longer busy, so the next event may raise an interrupt again.
        eventHandlerBusy = false

        for slot in slots {
            slot.enabled = false
            slot.device = nil
            slot.port = 0
            slot.address = 0
            slot.deviceContextAddress = 0
            for endpoint in slot.endpoints.values {
                cancelRetryLocked(endpoint)
            }
            slot.endpoints.removeAll()
        }

        for entry in ports {
            entry.enabled = false
            // The devices stay attached; only the connect change is kept.
            entry.changeBits &= PortBits.connectChange
            entry.portPowerManagement = 0
            entry.linkPowerManagementControl = 0
        }

        updateInterruptLocked(effects: &effects)
    }

    // MARK: - Doorbells

    private func handleDoorbellLocked(offset: UInt64, value: UInt32, effects: inout Effects) {
        // DB n lives at DBOFF + 4×n (xHCI 1.2 §5.6); DB 0 is the command ring.
        let relative = offset - Region.doorbells
        guard offset & 0x3 == 0, relative < 0x100 else { return }
        guard !halted else { return }

        let index = Int(relative / 4)
        if index == 0 {
            processCommandRingLocked(effects: &effects)
            return
        }
        guard index <= Self.slotCount else { return }
        let slot = slots[index - 1]
        guard slot.enabled else { return }

        let dci = Int(value & 0xFF)
        guard dci >= 1 else { return }
        processEndpointDoorbellLocked(slot: slot, slotID: index, dci: dci, effects: &effects)
    }

    private func processEndpointDoorbellLocked(
        slot: Slot,
        slotID: Int,
        dci: Int,
        effects: inout Effects
    ) {
        // Only DCI 1 is the control endpoint (EP0). DCI 2 is EP1 OUT, which is a
        // normal bulk endpoint on the mass-storage device (xHCI 1.2 §4.5.1).
        if dci == 1 {
            processControlLocked(slot: slot, slotID: slotID, effects: &effects)
            return
        }
        guard let endpoint = slot.endpoints[dci] else { return }
        processEndpointLocked(slot: slot, slotID: slotID, endpoint: endpoint, effects: &effects)
    }

    // MARK: - Command ring

    private func processCommandRingLocked(effects: inout Effects) {
        // xHCI hardware drains the ring until it runs dry; a guest never
        // re-rings a command it already published. `maximumRingWalk` only
        // stops a livelock when a cycle bit is wrong.
        var guardCount = 0
        while guardCount < Self.maximumRingWalk {
            guardCount += 1
            let outcome = peekLocked(commandRing)
            guard case .ready(let trb) = outcome else {
                if outcome == .torn { scheduleCommandRetryLocked() }
                break
            }
            let address = commandRing.address
            commandRing.consume(trb)

            // A Link TRB is ring plumbing, not a command: the walker has already
            // moved to the new segment and flipped the cycle state if asked.
            guard trb.type != XHCITRBType.link else { continue }
            executeCommandLocked(trb: trb, address: address, effects: &effects)
            if halted { break }
        }
    }

    private func executeCommandLocked(trb: XHCITRB, address: UInt64, effects: inout Effects) {
        let slotID = Int(trb.commandSlotID)
        let code: UInt8

        switch trb.type {
        case XHCITRBType.enableSlot:
            code = enableSlotLocked(trb: trb, address: address, effects: &effects)
            return

        case XHCITRBType.disableSlot:
            code = withSlot(slotID) { slot in
                guard slot.enabled else { return XHCICompletionCode.slotNotEnabled }
                completePendingLocked(
                    slot: slot, code: XHCICompletionCode.stopped, effects: &effects
                )
                disableSlotLocked(slot: slot, zeroContext: true, effects: &effects)
                return XHCICompletionCode.success
            }

        case XHCITRBType.addressDevice:
            code = addressDeviceLocked(trb: trb, slotID: slotID, effects: &effects)

        case XHCITRBType.configureEndpoint:
            code = configureEndpointLocked(trb: trb, slotID: slotID, effects: &effects)

        case XHCITRBType.evaluateContext:
            code = evaluateContextLocked(trb: trb, slotID: slotID)

        case XHCITRBType.resetEndpoint:
            code = withSlot(slotID) { slot in
                guard slot.enabled else { return XHCICompletionCode.slotNotEnabled }
                let dci = Int(trb.commandEndpointID)
                guard dci >= 1, let endpoint = slot.endpoints[dci] else {
                    return XHCICompletionCode.endpointNotEnabled
                }
                endpoint.halted = false
                endpoint.stopped = false
                endpoint.stoppedDequeue = nil
                cancelRetryLocked(endpoint)
                writeDeviceContextLocked(slot: slot, slotID: slotID)
                return XHCICompletionCode.success
            }

        case XHCITRBType.stopEndpoint:
            code = stopEndpointLocked(trb: trb, slotID: slotID, effects: &effects)

        case XHCITRBType.setTRDequeuePointer:
            code = setTRDequeuePointerLocked(trb: trb, slotID: slotID, effects: &effects)

        case XHCITRBType.resetDevice:
            code = resetDeviceLocked(slotID: slotID, effects: &effects)

        case XHCITRBType.noOpCommand:
            code = XHCICompletionCode.success

        default:
            code = XHCICompletionCode.trbError
        }

        enqueueEventLocked(
            XHCITRB.commandCompletionEvent(
                slot: UInt8(truncatingIfNeeded: slotID), trbAddress: address, code: code
            ),
            effects: &effects
        )
    }

    private func withSlot(_ slotID: Int, _ body: (Slot) -> UInt8) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount else { return XHCICompletionCode.slotNotEnabled }
        return body(slots[slotID - 1])
    }

    private func enableSlotLocked(
        trb: XHCITRB,
        address: UInt64,
        effects: inout Effects
    ) -> UInt8 {
        guard let index = slots.firstIndex(where: { !$0.enabled }) else {
            enqueueEventLocked(
                XHCITRB.commandCompletionEvent(
                    slot: 0, trbAddress: address, code: XHCICompletionCode.noSlotsAvailable
                ),
                effects: &effects
            )
            return XHCICompletionCode.noSlotsAvailable
        }

        let slot = slots[index]
        slot.enabled = true
        slot.device = nil
        slot.port = 0
        slot.address = 0
        slot.deviceContextAddress = 0
        slot.endpoints.removeAll()
        slot.context = XHCISlotContext(
            speed: .highSpeed, contextEntries: 1, rootHubPortNumber: 0
        )

        enqueueEventLocked(
            XHCITRB.commandCompletionEvent(
                slot: UInt8(index + 1), trbAddress: address, code: XHCICompletionCode.success
            ),
            effects: &effects
        )
        return XHCICompletionCode.success
    }

    private func addressDeviceLocked(
        trb: XHCITRB,
        slotID: Int,
        effects: inout Effects
    ) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]
        let blockSetAddress = trb.control & (1 << 9) != 0

        // xHCI 1.2 §4.6.5: Address Device is only valid from Enabled (BSR=1,
        // moving the slot to Default) or from Enabled/Default (BSR=0, moving
        // it to Addressed); any other state gets a Context State Error. In
        // this model's numbering a freshly enabled slot reads `.disabled`
        // (the specification's Enabled state) and `.enabled` stands for
        // Default, as Reset Device uses it too.
        let state = slot.context.state
        let valid = blockSetAddress
            ? state == .disabled
            : (state == .disabled || state == .enabled)
        guard valid else {
            return XHCICompletionCode.contextStateError
        }

        guard let input = readInputContextLocked(address: trb.parameter & ~UInt64(0xF)) else {
            return XHCICompletionCode.trbError
        }

        let port = Int(input.slotContext.rootHubPortNumber)
        guard port >= 1, port <= Self.portCount, let device = ports[port - 1].device else {
            return XHCICompletionCode.usbTransactionError
        }
        guard input.endpointZero != nil else { return XHCICompletionCode.trbError }

        slot.device = device
        slot.port = port
        slot.address = blockSetAddress ? 0 : UInt8(slotID)
        slot.context = input.slotContext
        slot.context.deviceAddress = slot.address
        slot.context.speed = device.speed
        // xHCI 1.2 §4.6.5: with BSR=1 the slot stays in Default (the address is
        // not set yet); otherwise it moves to Addressed.
        slot.context.state = blockSetAddress ? .enabled : .addressed
        slot.context.rootHubPortNumber = UInt8(port)
        if slot.context.contextEntries < 1 { slot.context.contextEntries = 1 }

        let endpointContext = input.endpointZero ?? XHCIEndpointContext()
        let endpoint = EndpointState(
            dci: 1,
            kind: .control,
            maxPacketSize: Int(endpointContext.maxPacketSize == 0 ? 64 : endpointContext.maxPacketSize),
            interval: 0,
            walker: XHCIRingWalker(
                address: endpointContext.dequeuePointer & ~UInt64(0xF),
                cycle: endpointContext.dequeueCycleState
            )
        )
        endpoint.stopped = false
        endpoint.halted = false
        slot.endpoints = [1: endpoint]

        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func configureEndpointLocked(
        trb: XHCITRB,
        slotID: Int,
        effects: inout Effects
    ) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]
        guard slot.device != nil else { return XHCICompletionCode.contextStateError }
        guard let input = readInputContextLocked(address: trb.parameter & ~UInt64(0xF)) else {
            return XHCICompletionCode.trbError
        }

        // The DC (deconfigure) flag is bit 0 of the Input Control Context's
        // dword 3 (xHCI 1.2 §6.2.5).
        let deconfigure = input.controlContext[3] & 1 != 0
        if deconfigure {
            for dci in slot.endpoints.keys where dci != 1 {
                if let endpoint = slot.endpoints[dci] {
                    cancelRetryLocked(endpoint)
                }
                completePendingLocked(
                    slot: slot,
                    code: XHCICompletionCode.stopped,
                    effects: &effects,
                    onlyEndpoint: dci
                )
                slot.endpoints[dci] = nil
            }
            slot.context.contextEntries = 1
            // xHCI 1.2 §4.6.6: with no endpoint beyond EP0 left, the slot is Addressed.
            slot.context.state = .addressed
            writeDeviceContextLocked(slot: slot, slotID: slotID)
            return XHCICompletionCode.success
        }

        // xHCI 1.2 §4.6.6: Drop Context flags are processed before Add Context
        // flags, so one command may recreate a DCI (Linux does exactly that for
        // a re-added interface). EP0 cannot be dropped.
        for dci in 2...31 where input.dropFlags & (UInt32(1) << UInt32(dci)) != 0 {
            if let endpoint = slot.endpoints[dci] {
                cancelRetryLocked(endpoint)
                completePendingLocked(
                    slot: slot,
                    code: XHCICompletionCode.stopped,
                    effects: &effects,
                    onlyEndpoint: dci
                )
                slot.endpoints[dci] = nil
            }
        }

        for dci in 2...31 where input.addFlags & (UInt32(1) << UInt32(dci)) != 0 {
            guard let endpointContext = input.endpoints[dci] else { continue }
            let kind = endpointContext.kind
            if kind.isIn == false && kind != .control && kind == .interruptOut {
                // V4d has no interrupt OUT endpoint.
                return XHCICompletionCode.trbError
            }
            let endpoint = EndpointState(
                dci: dci,
                kind: kind,
                maxPacketSize: Int(endpointContext.maxPacketSize == 0
                    ? (kind.isIn ? 64 : 512) : endpointContext.maxPacketSize),
                interval: endpointContext.interval,
                walker: XHCIRingWalker(
                    address: endpointContext.dequeuePointer & ~UInt64(0xF),
                    cycle: endpointContext.dequeueCycleState
                )
            )
            slot.endpoints[dci] = endpoint
        }

        let highest = slot.endpoints.keys.max() ?? 1
        slot.context.contextEntries = XHCISlotContext.contextEntries(forHighestDCI: highest)
        if input.slotContext.state != .disabled || input.addFlags & 1 != 0 {
            slot.context.deviceAddress = slot.address
            // xHCI 1.2 §4.6.6: Configured only while an endpoint beyond EP0 exists.
            let hasEndpointBeyondEP0 = slot.endpoints.keys.contains { $0 != 1 }
            slot.context.state = hasEndpointBeyondEP0 ? .configured : .addressed
        }
        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func evaluateContextLocked(trb: XHCITRB, slotID: Int) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]
        guard let input = readInputContextLocked(address: trb.parameter & ~UInt64(0xF)) else {
            return XHCICompletionCode.trbError
        }

        slot.context.interrupterTarget = input.slotContext.interrupterTarget
        slot.context.maxExitLatency = input.slotContext.maxExitLatency
        if input.addFlags & (UInt32(1) << 1) != 0, let context = input.endpointZero {
            if let endpoint = slot.endpoints[1], context.maxPacketSize != 0 {
                endpoint.maxPacketSize = Int(context.maxPacketSize)
            }
        }
        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func stopEndpointLocked(
        trb: XHCITRB,
        slotID: Int,
        effects: inout Effects
    ) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]
        let dci = Int(trb.commandEndpointID)
        guard dci >= 1, let endpoint = slot.endpoints[dci] else {
            return XHCICompletionCode.endpointNotEnabled
        }
        let stoppedAt = endpoint.walker.address
        cancelRetryLocked(endpoint)
        completePendingEndpointLocked(
            slot: slot,
            dci: dci,
            endpoint: endpoint,
            code: XHCICompletionCode.stopped,
            effects: &effects
        )
        endpoint.stopped = true
        // A stopped descriptor has not been consumed, so the context reports the
        // TRB it was abandoned at, not the one after it.
        endpoint.stoppedDequeue = stoppedAt
        // The guest reads the endpoint state from the device context, so publish
        // the new state and the dequeue pointer it stopped at.
        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func setTRDequeuePointerLocked(
        trb: XHCITRB,
        slotID: Int,
        effects: inout Effects
    ) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]
        let dci = Int(trb.commandEndpointID)
        guard dci >= 1, let endpoint = slot.endpoints[dci] else {
            return XHCICompletionCode.endpointNotEnabled
        }

        completePendingEndpointLocked(
            slot: slot,
            dci: dci,
            endpoint: endpoint,
            code: XHCICompletionCode.stopped,
            effects: &effects
        )

        let pointer = trb.parameter & ~UInt64(0xF)
        let cycle = trb.parameter & 1 != 0
        endpoint.walker.setDequeuePointer(address: pointer, cycle: cycle)
        endpoint.halted = false
        endpoint.stopped = false
        endpoint.stoppedDequeue = nil
        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func resetDeviceLocked(slotID: Int, effects: inout Effects) -> UInt8 {
        guard slotID >= 1, slotID <= Self.slotCount, slots[slotID - 1].enabled else {
            return XHCICompletionCode.slotNotEnabled
        }
        let slot = slots[slotID - 1]

        for (dci, endpoint) in slot.endpoints where dci != 1 {
            cancelRetryLocked(endpoint)
            completePendingEndpointLocked(
                slot: slot,
                dci: dci,
                endpoint: endpoint,
                code: XHCICompletionCode.stopped,
                effects: &effects
            )
            slot.endpoints[dci] = nil
        }

        if let endpoint = slot.endpoints[1] {
            endpoint.halted = false
            endpoint.stopped = false
            endpoint.awaitingDevice = false
        }
        // xHCI 1.2 §6.4.3.10: Reset Device returns the slot to Default with a
        // device address of zero; the driver re-issues Address Device.
        slot.context.state = .enabled
        // xHCI 1.2 §4.6.11: only EP0 is left, so Context Entries is one.
        slot.context.contextEntries = 1
        slot.context.deviceAddress = 0
        slot.address = 0
        slot.device?.reset()
        writeDeviceContextLocked(slot: slot, slotID: slotID)
        return XHCICompletionCode.success
    }

    private func disableSlotLocked(slot: Slot, zeroContext: Bool, effects: inout Effects) {
        _ = effects
        if zeroContext, slot.deviceContextAddress != 0 || dcbaap != 0 {
            let index = slots.firstIndex(where: { $0 === slot }).map { $0 + 1 } ?? 0
            if index >= 1 {
                writeSlotPointerLocked(slotID: index, pointer: 0)
            }
        }
        slot.enabled = false
        slot.device = nil
        slot.port = 0
        slot.address = 0
        slot.deviceContextAddress = 0
        for endpoint in slot.endpoints.values {
            cancelRetryLocked(endpoint)
        }
        slot.endpoints.removeAll()
        slot.context.state = .disabled
    }

    // MARK: - Control transfers

    /// Walks one Setup/Data/Status control transfer and reports it the way
    /// xHCI 1.2 §4.10.1.1 requires: one Transfer Event per TRB that has IOC
    /// set, at that TRB's own address. edk2's `XhcCheckUrbResult` waits for
    /// both the Setup (TrbStart) and the Status (TrbEnd) event, so a single
    /// event at the Status TRB leaves its URB unfinished; QEMU's
    /// `xhci_xfer_report()` reports each TRB for the same reason.
    private func processControlLocked(slot: Slot, slotID: Int, effects: inout Effects) {
        guard let endpoint = slot.endpoints[1], let device = slot.device else { return }
        if endpoint.halted {
            // A new Setup TRB clears a previous stall; anything else is ignored.
            guard let next = endpoint.walker.peek(memory: memory),
                  next.type == XHCITRBType.setupStage else { return }
            endpoint.halted = false
        }
        guard let setupTRB = endpoint.walker.peek(memory: memory),
              setupTRB.type == XHCITRBType.setupStage else {
            return
        }

        var setupBytes = [UInt8](repeating: 0, count: 8)
        for index in 0..<8 {
            setupBytes[index] = UInt8(truncatingIfNeeded: setupTRB.parameter >> (8 * UInt64(index)))
        }
        let setup = USBSetup(bytes: setupBytes)
        let setupAddress = endpoint.walker.address

        // Consume the Setup TRB.
        endpoint.walker.consume(setupTRB)

        // A helper that steps over Link TRBs until it finds `type`, so a
        // descriptor that wraps the ring at any stage stays one descriptor.
        func collect(_ type: UInt8) -> [(address: UInt64, trb: XHCITRB)] {
            var entries: [(address: UInt64, trb: XHCITRB)] = []
            while let trb = endpoint.walker.peek(memory: memory) {
                if trb.type == type {
                    entries.append((endpoint.walker.address, trb))
                } else if trb.type != XHCITRBType.link {
                    break
                }
                endpoint.walker.consume(trb)
            }
            return entries
        }

        // Collect the data stage entries. A Transfer Descriptor may also carry
        // Event Data TRBs between the stages: Windows builds
        // Setup | Data (CH = 1) | Event Data | Status | Event Data and only
        // considers the descriptor finished once the trailing Event Data TRB
        // has been consumed (xHCI 1.2 §4.11.1). Stopping at the first Event
        // Data TRB leaves the TD incomplete and makes the guest retry it
        // forever, so they are collected here and reported after the transfer.
        // A Link TRB between any two of them is ring plumbing, not the end of
        // the descriptor (§4.11.1 lets a TD span a Link TRB).
        let dataEntries = collect(XHCITRBType.dataStage)
        let preStatusEventData = collect(XHCITRBType.eventData)

        // A single Status Stage, stepped over Link TRBs the same way.
        var statusAddress = endpoint.walker.address
        var statusTRB: XHCITRB?
        while let trb = endpoint.walker.peek(memory: memory) {
            if trb.type == XHCITRBType.statusStage {
                statusTRB = trb
                statusAddress = endpoint.walker.address
                endpoint.walker.consume(trb)
                break
            }
            guard trb.type == XHCITRBType.link else { break }
            endpoint.walker.consume(trb)
        }

        // The Event Data TRB that closes the descriptor sits after the Status
        // Stage. Consume it too, or the next doorbell restarts at the TRB the
        // guest has already handed over.
        let postStatusEventData = collect(XHCITRBType.eventData)

        let dataIn = setup.isDeviceToHost
        var collectedOut: [UInt8] = []
        let totalDataCapacity = dataEntries.reduce(0) { $0 + Int($1.trb.transferLength) }

        if !dataIn && !dataEntries.isEmpty {
            for entry in dataEntries {
                if entry.trb.immediateData {
                    collectedOut.append(contentsOf: entry.trb.immediateBytes)
                    continue
                }
                let length = Int(entry.trb.transferLength)
                collectedOut.append(contentsOf: readGuestBytes(address: entry.trb.parameter, length: length))
            }
        }

        let response = device.controlTransfer(
            setup: setup,
            dataOut: dataIn ? [] : collectedOut,
            dataInCapacity: dataIn ? min(Int(setup.length), totalDataCapacity) : 0
        )

        // The TRB that closes the Transfer Descriptor: the Status Stage, or the
        // last Data Stage TRB of a transfer that has no Status Stage.
        let lastAddress = statusTRB != nil
            ? statusAddress
            : (dataEntries.last?.address ?? setupAddress)

        /// Collects one report per TRB, in stage order. A guest that sets IOC
        /// on every stage (edk2) gets one event per stage; a guest that sets it
        /// only on the Status TRB (Linux) gets exactly one. An Event Data TRB
        /// reports with its own value and the EDTLA as its length, which
        /// `reportEventDataLocked` derives from the accumulators below.
        enum Report {
            case trb(address: UInt64, code: UInt8, residual: UInt32)
            case eventData(value: UInt64)
        }
        var reports: [Report] = []
        func report(_ address: UInt64, _ code: UInt8, _ residual: UInt32) {
            reports.append(.trb(address: address, code: code, residual: residual))
        }
        func reportEventData(_ entries: [(address: UInt64, trb: XHCITRB)]) {
            for entry in entries where entry.trb.interruptOnCompletion {
                reports.append(.eventData(value: entry.trb.parameter))
            }
        }

        // Setup Stage: xHCI 1.2 §4.10.1.1 reports it once its eight bytes have
        // been handed to the device, so nothing is outstanding.
        if setupTRB.interruptOnCompletion {
            report(setupAddress, XHCICompletionCode.success, 0)
        }

        // Data Stage reports: one per TRB that asks for it, with the bytes that
        // TRB moved. A TRB short of its capacity reports Short Packet when ISP
        // is set even without IOC (§4.10.1.1, "Short Packet").
        var dataErrorAddress: UInt64?
        var transferCode: UInt8 = XHCICompletionCode.success
        var moved = 0

        switch response {
        case .stall:
            endpoint.halted = true
            writeDeviceContextLocked(slot: slot, slotID: slotID)
            transferCode = XHCICompletionCode.stallError

        case .none, .dataAccepted:
            // Host to device: every Data Stage byte has been handed over, so
            // the descriptor moved its whole data stage. A device-to-host
            // request that answers without data moved nothing.
            if !dataIn { moved = totalDataCapacity }
            for entry in dataEntries where entry.trb.interruptOnCompletion {
                report(entry.address, XHCICompletionCode.success, 0)
            }

        case .dataIn(let payload):
            var remaining = min(payload.count, Int(setup.length))
            let requested = totalDataCapacity
            for entry in dataEntries {
                let capacity = Int(entry.trb.transferLength)
                guard remaining > 0, capacity > 0 else { continue }
                let count = min(capacity, remaining)
                let slice = Array(payload[moved..<(moved + count)])
                if writeGuestBytes(address: entry.trb.parameter, bytes: slice) {
                    moved += count
                    remaining -= count
                } else {
                    dataErrorAddress = entry.address
                    transferCode = XHCICompletionCode.dataBufferError
                    break
                }
            }

            if dataErrorAddress == nil && moved < requested {
                transferCode = XHCICompletionCode.shortPacket
            }

            var consumed = 0
            for entry in dataEntries {
                let capacity = Int(entry.trb.transferLength)
                let count = min(max(moved - consumed, 0), capacity)
                consumed += count
                let short = count < capacity
                if let failure = dataErrorAddress, failure == entry.address {
                    report(entry.address, XHCICompletionCode.dataBufferError, UInt32(capacity))
                    break
                }
                guard entry.trb.interruptOnCompletion
                    || (short && entry.trb.interruptOnShortPacket) else { continue }
                report(
                    entry.address,
                    short ? XHCICompletionCode.shortPacket : XHCICompletionCode.success,
                    UInt32(capacity - count)
                )
            }
        }

        // The Event Data TRB between the Data and Status stages reports the
        // bytes the descriptor has moved so far (xHCI 1.2 §4.11.1).
        reportEventData(preStatusEventData)

        // Status Stage: it carries the outcome of the whole Transfer Descriptor.
        // The residual is what the Data Stage asked for and did not move, so a
        // guest that trusts the residual sees the same length as one that
        // counts the bytes it received.
        if statusTRB?.interruptOnCompletion ?? false {
            report(lastAddress, transferCode, UInt32(max(totalDataCapacity - moved, 0)))
        }

        // The Event Data TRB that closes a Windows Transfer Descriptor reports
        // the total the descriptor moved.
        reportEventData(postStatusEventData)

        // A guest that asked for no event at all still learns the result: the
        // Transfer Descriptor completes at its last TRB.
        if reports.isEmpty {
            report(lastAddress, transferCode, UInt32(max(totalDataCapacity - moved, 0)))
        }

        // Publish the accumulators so `reportEventDataLocked` can compute each
        // EDTLA and completion code exactly as it does on a data endpoint.
        endpoint.inDescriptor = true
        endpoint.descriptorLength = totalDataCapacity
        endpoint.descriptorTransferred = moved
        endpoint.descriptorBufferError = dataErrorAddress != nil
        endpoint.eventDataTransferred = 0
        endpoint.reportedInDescriptor = false

        for entry in reports {
            switch entry {
            case .trb(let address, let code, let residual):
                enqueueEventLocked(
                    XHCITRB.transferEvent(
                        slot: UInt8(slotID),
                        endpoint: 1,
                        trbAddress: address,
                        code: code,
                        residual: residual
                    ),
                    effects: &effects
                )
            case .eventData(let value):
                // A control TD's EDTLA is the total the TD has moved so far,
                // so both Event Data TRBs of one Windows TD report the same
                // running total (xHCI 1.2 §4.11.2.1).
                reportEventDataLocked(
                    slotID: slotID, endpoint: endpoint, effects: &effects,
                    value: value, cumulative: true
                )
            }
        }
        endpoint.resetDescriptor()
    }

    // MARK: - Bulk and interrupt transfers

    /// The TRB at the endpoint's dequeue pointer, or nil when it must be left
    /// alone. A slot the guest is still writing gets a re-read reservation: the
    /// transfer has not run, and neither an OUT doorbell nor a device
    /// announcement is coming to fetch it, so nothing else would.
    private func readyTRBLocked(
        slotID: Int,
        endpoint: EndpointState
    ) -> XHCITRB? {
        switch peekLocked(endpoint.walker) {
        case .ready(let trb):
            return trb
        case .guest:
            return nil
        case .torn:
            scheduleRetryLocked(endpoint: endpoint, slotID: slotID)
            return nil
        }
    }

    /// Reserves one re-read of the command ring. A command ring slot the guest
    /// was still writing leaves the ring untouched and the doorbell has already
    /// been consumed, so without this the command would wait for the guest to
    /// ring again for something else.
    private func scheduleCommandRetryLocked() {
        guard !commandRetryScheduled else { return }
        guard let scheduler = retryScheduler else { return }
        commandRetryScheduled = true
        scheduler { [weak self] in
            self?.retryCommandRing()
        }
    }

    private func retryCommandRing() {
        var effects = Effects()
        lock.lock()
        guard commandRetryScheduled else {
            lock.unlock()
            return
        }
        commandRetryScheduled = false
        guard !halted else {
            lock.unlock()
            return
        }
        processCommandRingLocked(effects: &effects)
        lock.unlock()
        apply(effects)
    }

    /// Drops a command ring reservation (HCRST).
    private func cancelCommandRetryLocked() {
        commandRetryScheduled = false
    }

    /// Reserves one re-read of the endpoint's ring slot, unless one is already
    /// reserved. The body runs the same walk a doorbell does, under the
    /// controller's lock and with its effects applied after unlocking.
    private func scheduleRetryLocked(endpoint: EndpointState, slotID: Int) {
        guard !endpoint.retryScheduled else { return }
        guard let scheduler = retryScheduler else { return }
        endpoint.retryScheduled = true
        // Only value types go into the executor: the endpoint itself is looked
        // up again under the lock, so one that a command replaced in between is
        // not touched (its identity differs).
        let dci = endpoint.dci
        let identity = ObjectIdentifier(endpoint)
        scheduler { [weak self] in
            self?.retryEndpoint(slotID: slotID, dci: dci, identity: identity)
        }
    }

    private func retryEndpoint(slotID: Int, dci: Int, identity: ObjectIdentifier) {
        var effects = Effects()
        lock.lock()
        guard slotID >= 1, slotID <= Self.slotCount else {
            lock.unlock()
            return
        }
        let slot = slots[slotID - 1]
        guard let endpoint = slot.endpoints[dci], ObjectIdentifier(endpoint) == identity else {
            lock.unlock()
            return
        }
        // The reservation is spent whether or not the endpoint still exists: a
        // Stop, Reset, Configure or HCRST in between has already cancelled it.
        guard endpoint.retryScheduled else {
            lock.unlock()
            return
        }
        endpoint.retryScheduled = false
        guard !halted, slot.enabled, slot.device != nil,
              !endpoint.halted, !endpoint.stopped
        else {
            lock.unlock()
            return
        }
        processEndpointLocked(
            slot: slot, slotID: slotID, endpoint: endpoint, effects: &effects
        )
        lock.unlock()
        apply(effects)
    }

    /// Drops a reservation that a command has overtaken. The re-read still
    /// runs, finds the flag clear and does nothing.
    private func cancelRetryLocked(_ endpoint: EndpointState) {
        endpoint.retryScheduled = false
    }

    private func processEndpointLocked(
        slot: Slot,
        slotID: Int,
        endpoint: EndpointState,
        effects: inout Effects,
        fromPoll: Bool = false
    ) {
        guard let device = slot.device else { return }
        guard !endpoint.halted, !endpoint.stopped else { return }

        var iterations = 0
        // Drain the endpoint ring until the guest has published nothing more;
        // only a wrong cycle bit can livelock, hence the safety bound. A long
        // chained descriptor completes on this one doorbell.
        while iterations < Self.maximumRingWalk {
            iterations += 1
            guard !halted else { return }
            guard let trb = readyTRBLocked(slotID: slotID, endpoint: endpoint) else {
                // Latency trace: the device announced data, but the guest has no TD.
                if iterations == 1, fromPoll, endpoint.isIn,
                   let trace = LatencyTrace.shared, device is USBKeyboard || device is USBTablet {
                    trace.record(.hidNoTD)
                }
                return
            }

            switch trb.type {
            case XHCITRBType.noOpTransfer:
                let address = endpoint.walker.address
                endpoint.walker.consume(trb)
                // §6.4.4.6: a No-op Transfer TRB reports when IOC is set.
                if trb.interruptOnCompletion {
                    enqueueEventLocked(
                        XHCITRB.transferEvent(
                            slot: UInt8(slotID), endpoint: UInt8(endpoint.dci),
                            trbAddress: address, code: XHCICompletionCode.success
                        ),
                        effects: &effects
                    )
                }
                return

            case XHCITRBType.eventData:
                // §6.4.4.4: the Event Data TRB is the last TRB of its Transfer
                // Descriptor and carries no payload of its own. With IOC it
                // produces a Transfer Event whose parameter is the TRB's own
                // value and whose status is the EDTLA.
                let address = endpoint.walker.address
                endpoint.walker.consume(trb)
                endpoint.inDescriptor = true
                if trb.interruptOnCompletion {
                    reportEventDataLocked(
                        slotID: slotID, endpoint: endpoint,
                        effects: &effects, value: trb.parameter
                    )
                }
                finishDescriptorLocked(
                    slotID: slotID, endpoint: endpoint, trbAddress: address,
                    closingEventData: true, effects: &effects
                )
                continue

            case XHCITRBType.normal:
                let address = endpoint.walker.address
                let length = Int(trb.transferLength)
                let buffer = trb.parameter
                let endpointAddress = endpoint.endpointAddress

                if endpoint.isIn {
                    // Take data from the device only when the buffer for this
                    // TRB is not already full: a device hands over one payload
                    // per IN token, and a chained descriptor needs as many
                    // tokens as it has TRBs.
                    // A Normal TRB of length 0 moves nothing and is not an
                    // error: Windows pads a Transfer Descriptor out with one
                    // when the data phase ends short of the page ring. It must
                    // not add to the descriptor either, or the Event Data TRB
                    // would report a longer EDTLA than the host asked for.
                    if length == 0 {
                        endpoint.walker.consume(trb)
                        endpoint.inDescriptor = true
                        if trb.interruptOnCompletion {
                            reportDescriptorTRBLocked(
                                slotID: slotID, endpoint: endpoint,
                                trbAddress: address, code: XHCICompletionCode.success,
                                residual: 0, effects: &effects
                            )
                        }
                        if trb.chain {
                            continue
                        }
                        finishDescriptorLocked(
                            slotID: slotID, endpoint: endpoint, trbAddress: address,
                            effects: &effects
                        )
                        continue
                    }

                    if endpoint.pendingCount == 0 {
                        let result = device.endpointIn(address: endpointAddress)
                        switch result {
                        case .noData:
                            // NAK: the descriptor stays queued at this TRB, so
                            // the walker does not advance and `pollDevice` will
                            // find it again.
                            endpoint.awaitingDevice = true
                            return
                        case .stalled:
                            endpoint.walker.consume(trb)
                            endpoint.halted = true
                            endpoint.resetDescriptor()
                            endpoint.discardPending()
                            writeDeviceContextLocked(slot: slot, slotID: slotID)
                            enqueueEventLocked(
                                XHCITRB.transferEvent(
                                    slot: UInt8(slotID), endpoint: UInt8(endpoint.dci),
                                    trbAddress: address, code: XHCICompletionCode.stallError
                                ),
                                effects: &effects
                            )
                            return
                        case .data(let payload):
                            endpoint.awaitingDevice = false
                            endpoint.discardPending()
                            endpoint.pendingData.append(contentsOf: payload)
                            // Latency trace: HID data is taken into a TD; detail 1 when a TD was waiting.
                            if let trace = LatencyTrace.shared, device is USBKeyboard || device is USBTablet {
                                trace.record(.hidComplete, fromPoll ? 1 : 0)
                            }
                        }
                    }

                    // Hand over `count` bytes from the read cursor instead of
                    // copying the whole remaining payload per TRB: a 16 MiB
                    // payload would otherwise be memcpy'd thousands of times.
                    let count = min(endpoint.pendingCount, length)
                    let start = endpoint.pendingOffset
                    let slice = Array(
                        endpoint.pendingData[start..<(start + count)]
                    )
                    endpoint.pendingOffset += count

                    endpoint.walker.consume(trb)
                    endpoint.inDescriptor = true
                    endpoint.descriptorLength += length

                    // Only a buffer the guest did not map is a Data Buffer
                    // Error. An empty slice means the device simply ran out of
                    // data before this TRB, which is a short packet.
                    if !writeGuestBytes(address: buffer, bytes: slice) {
                        endpoint.descriptorBufferError = true
                    } else {
                        endpoint.descriptorTransferred += slice.count
                    }
                    if count < length {
                        // The device returned less than this TRB could hold, so
                        // the descriptor ends here however far the chain says.
                        endpoint.descriptorShort = true
                    }

                    // A TRB reports when IOC is set, and a short packet reports
                    // on a TRB whose ISP is set (§4.10.1.1). The last TRB of a
                    // descriptor reports even without either, so the descriptor
                    // completes exactly once.
                    let shortHere = count < length
                    let wantsReport = trb.interruptOnCompletion
                        || (shortHere && trb.interruptOnShortPacket)
                    if wantsReport {
                        let code: UInt8
                        var residual: UInt32 = 0
                        if endpoint.descriptorBufferError {
                            code = XHCICompletionCode.dataBufferError
                            residual = UInt32(length)
                        } else if shortHere {
                            code = XHCICompletionCode.shortPacket
                            residual = UInt32(length - count)
                        } else {
                            code = XHCICompletionCode.success
                        }
                        reportDescriptorTRBLocked(
                            slotID: slotID, endpoint: endpoint, trbAddress: address,
                            code: code, residual: residual, effects: &effects
                        )
                    }

                    if trb.chain && !endpoint.descriptorShort {
                        continue
                    }
                    // A short packet ends the descriptor at this TRB: the
                    // remaining chained TRBs are consumed without events.
                    if trb.chain {
                        skipChainedTailLocked(endpoint: endpoint)
                    }
                    finishDescriptorLocked(
                        slotID: slotID, endpoint: endpoint, trbAddress: address,
                        effects: &effects
                    )
                    continue

                } else {
                    // Bulk or interrupt OUT. With IDT the parameter is the
                    // payload itself, not a buffer address.
                    let bytes: [UInt8]
                    if trb.immediateData {
                        bytes = trb.immediateBytes
                    } else {
                        guard let source = memory.pointer(at: buffer, length: length) else {
                            endpoint.walker.consume(trb)
                            endpoint.resetDescriptor()
                            enqueueEventLocked(
                                XHCITRB.transferEvent(
                                    slot: UInt8(slotID), endpoint: UInt8(endpoint.dci),
                                    trbAddress: address, code: XHCICompletionCode.dataBufferError
                                ),
                                effects: &effects
                            )
                            return
                        }
                        bytes = Array(
                            UnsafeRawBufferPointer(start: source, count: length)
                        )
                    }
                    let result = device.endpointOut(address: endpointAddress, data: bytes)
                    switch result {
                    case .accepted:
                        endpoint.awaitingDevice = false
                        endpoint.walker.consume(trb)
                        endpoint.inDescriptor = true
                        endpoint.descriptorLength += length
                        endpoint.descriptorTransferred += length
                        if trb.interruptOnCompletion {
                            reportDescriptorTRBLocked(
                                slotID: slotID, endpoint: endpoint, trbAddress: address,
                                code: XHCICompletionCode.success, residual: 0,
                                effects: &effects
                            )
                        }
                        if trb.chain {
                            continue
                        }
                        finishDescriptorLocked(
                            slotID: slotID, endpoint: endpoint, trbAddress: address,
                            effects: &effects
                        )
                        continue
                    case .notReady:
                        // NAK: the device cannot take the bytes yet (NCM in
                        // alternate 0 draws no bandwidth). The TRB stays
                        // queued and `pollDevice` retries when the device
                        // announces readiness, exactly like noData on IN.
                        endpoint.awaitingDevice = true
                        return
                    case .stalled:
                        endpoint.walker.consume(trb)
                        endpoint.halted = true
                        endpoint.resetDescriptor()
                        writeDeviceContextLocked(slot: slot, slotID: slotID)
                        enqueueEventLocked(
                            XHCITRB.transferEvent(
                                slot: UInt8(slotID), endpoint: UInt8(endpoint.dci),
                                trbAddress: address, code: XHCICompletionCode.stallError
                            ),
                            effects: &effects
                        )
                        return
                    }
                }

            case XHCITRBType.link:
                // The walker performs the jump and the cycle flip itself.
                endpoint.walker.consume(trb)
                continue

            default:
                // Reserved or unsupported transfer type: skip it safely.
                endpoint.walker.consume(trb)
                return
            }
        }
    }

    // MARK: - Transfer descriptors

    /// Consumes the remaining chained TRBs of a descriptor that ended early
    /// because the device sent a short packet. They belong to a descriptor the
    /// controller has already finished, so they produce no further events.
    private func skipChainedTailLocked(endpoint: EndpointState) {
        var guardCount = 0
        while guardCount < Self.maximumRingWalk {
            guardCount += 1
            guard let trb = endpoint.walker.peek(memory: memory) else { return }
            // A Transfer Descriptor may cross a Link TRB (xHCI 1.2 §4.11.1), so
            // the jump (including Toggle Cycle) is walked like any other ring
            // position and the chained TRBs behind it belong to this TD too.
            // Stopping here would leave the closing Event Data TRB to be taken
            // as the head of a new TD, reporting Success / EDTLA 0.
            if trb.type == XHCITRBType.link {
                endpoint.walker.consume(trb)
                continue
            }
            guard trb.type == XHCITRBType.normal, trb.chain else { return }
            endpoint.walker.consume(trb)
        }
    }

    /// Whether the next TRB the walker will consume is an Event Data TRB, i.e.
    /// the TRB that closes the current Transfer Descriptor. Its event, if IOC is
    /// set, always reports the descriptor's totals.
    private func nextTRBIsEventDataLocked(endpoint: EndpointState) -> Bool {
        endpoint.walker.peek(memory: memory)?.type == XHCITRBType.eventData
    }

    /// Emits the Transfer Event that closes the current Transfer Descriptor and
    /// clears the accumulators. A descriptor that already reported at an earlier
    /// TRB has nothing more owed, so this only resets the bookkeeping.
    ///
    /// The accumulators of a descriptor that ended in a short packet survive
    /// until the closing Event Data TRB behind it has reported: xHCI 1.2
    /// §4.10.1.1 skips the rest of the TD and completes at that Event Data TRB,
    /// which carries the whole TD's transfer count as its EDTLA and Short
    /// Packet as its code (§4.11.5.2). Clearing here would make that report say
    /// Success / EDTLA 0 and contradict the short packet the guest has just been
    /// told about. `closingEventData` marks the call made at the Event Data TRB
    /// itself, which does finish the descriptor.
    private func finishDescriptorLocked(
        slotID: Int,
        endpoint: EndpointState,
        trbAddress: UInt64,
        closingEventData: Bool = false,
        effects: inout Effects
    ) {
        if !closingEventData, endpoint.descriptorShort,
           nextTRBIsEventDataLocked(endpoint: endpoint) {
            // The Event Data TRB ahead owns this descriptor's final report.
            endpoint.trimPending()
            return
        }
        if endpoint.reportedInDescriptor {
            // The descriptor already reported at an earlier TRB; nothing more
            // is owed to the guest.
            endpoint.resetDescriptor()
            endpoint.trimPending()
            return
        }

        let code: UInt8
        var residual: UInt32 = 0
        if endpoint.descriptorBufferError {
            code = XHCICompletionCode.dataBufferError
            residual = UInt32(endpoint.descriptorLength)
        } else if endpoint.descriptorTransferred < endpoint.descriptorLength {
            code = XHCICompletionCode.shortPacket
            residual = UInt32(endpoint.descriptorLength - endpoint.descriptorTransferred)
        } else {
            code = XHCICompletionCode.success
        }
        endpoint.resetDescriptor()
        // The descriptor is done: hand the consumed prefix back to the
        // allocator in one go rather than once per TRB.
        endpoint.trimPending()
        enqueueEventLocked(
            XHCITRB.transferEvent(
                slot: UInt8(slotID),
                endpoint: UInt8(endpoint.dci),
                trbAddress: trbAddress,
                code: code,
                residual: residual
            ),
            effects: &effects
        )
    }

    /// Emits the Transfer Event of one Normal TRB that carried IOC (or a short
    /// packet with ISP) without finishing the descriptor.
    private func reportDescriptorTRBLocked(
        slotID: Int,
        endpoint: EndpointState,
        trbAddress: UInt64,
        code: UInt8,
        residual: UInt32,
        effects: inout Effects
    ) {
        endpoint.reportedInDescriptor = true
        enqueueEventLocked(
            XHCITRB.transferEvent(
                slot: UInt8(slotID),
                endpoint: UInt8(endpoint.dci),
                trbAddress: trbAddress,
                code: code,
                residual: residual
            ),
            effects: &effects
        )
    }

    /// Emits the Transfer Event of an Event Data TRB (xHCI 1.2 §6.4.4.4 and
    /// §6.4.2.1): its parameter becomes the event's parameter, the ED flag is
    /// set, and the status field carries the EDTLA — the bytes the descriptor
    /// moved since the previous Event Data TRB, or since its start.
    ///
    /// A control Transfer Descriptor reports the running total instead: the
    /// EDTLA of a TD is the number of bytes transferred for the whole TD so
    /// far, and Windows puts an Event Data TRB both before and after the Status
    /// Stage of the same TD. `cumulative` therefore measures from the start of
    /// the descriptor rather than from the previous report.
    private func reportEventDataLocked(
        slotID: Int,
        endpoint: EndpointState,
        effects: inout Effects,
        value: UInt64,
        cumulative: Bool = false
    ) {
        let base = cumulative ? 0 : endpoint.eventDataTransferred
        let edtla = UInt32(max(endpoint.descriptorTransferred - base, 0))
        let code: UInt8
        if endpoint.descriptorBufferError {
            code = XHCICompletionCode.dataBufferError
        } else if endpoint.descriptorTransferred < endpoint.descriptorLength {
            code = XHCICompletionCode.shortPacket
        } else {
            code = XHCICompletionCode.success
        }
        endpoint.eventDataTransferred = endpoint.descriptorTransferred
        endpoint.reportedInDescriptor = true
        enqueueEventLocked(
            XHCITRB.transferEvent(
                slot: UInt8(slotID),
                endpoint: UInt8(endpoint.dci),
                trbAddress: value,
                code: code,
                residual: edtla,
                eventData: true
            ),
            effects: &effects
        )
    }

    // MARK: - Pending descriptor completion

    /// Completes (with `code`) every descriptor still queued on an endpoint and
    /// leaves the walker on the first TRB the guest has not published yet.
    private func completePendingEndpointLocked(
        slot: Slot,
        dci: Int,
        endpoint: EndpointState,
        code: UInt8,
        effects: inout Effects
    ) {
        guard let index = slots.firstIndex(where: { $0 === slot }) else { return }
        endpoint.awaitingDevice = false
        endpoint.resetDescriptor()
        endpoint.discardPending()

        // One event per queued descriptor. A descriptor is one Normal TRB here
        // (the chain bit is honoured by the walker below, and V4d guests only
        // chain for bulk reads where a single TRB is the completion unit). The
        // bound is the ring-walk safety limit, not a descriptor count.
        var iterations = 0
        while iterations < Self.maximumRingWalk {
            iterations += 1
            guard let trb = endpoint.walker.peek(memory: memory) else { break }
            if trb.type != XHCITRBType.normal {
                break
            }
            let address = endpoint.walker.address
            let length = Int(trb.transferLength)
            endpoint.walker.consume(trb)
            enqueueEventLocked(
                XHCITRB.transferEvent(
                    slot: UInt8(index + 1),
                    endpoint: UInt8(dci),
                    trbAddress: address,
                    code: code,
                    residual: UInt32(length)
                ),
                effects: &effects
            )
        }
    }

    private func completePendingLocked(
        slot: Slot,
        code: UInt8,
        effects: inout Effects,
        onlyEndpoint: Int? = nil
    ) {
        for (dci, endpoint) in slot.endpoints {
            if let onlyEndpoint, onlyEndpoint != dci { continue }
            completePendingEndpointLocked(
                slot: slot, dci: dci, endpoint: endpoint, code: code, effects: &effects
            )
        }
    }

    // MARK: - Events

    private func enqueueEventLocked(_ event: XHCITRB, effects: inout Effects) {
        if event.type == XHCITRBType.portStatusChangeEvent {
            portChange = true
        }
        // xHCI 1.2 §4.9.4: the controller never deletes an event. The queue
        // holds everything the guest has not read yet; the event ring is what
        // bounds the burst, and the guest is told with an Event Ring Full event
        // once space appears (see `flushEventsLocked`).
        eventQueue.append(event)
        flushEventsLocked(effects: &effects)
    }

    private func flushEventsLocked(effects: inout Effects) {
        if eventRing == nil {
            rebuildEventRingLocked()
        }
        guard var ring = eventRing else { return }

        var placed = false
        if eventRingFullLatched && ring.hasSpace {
            // xHCI 1.2 §6.4.2.8: an overflow is reported with a Host
            // Controller Event TRB (type 37) carrying Event Ring Full, not as
            // a Transfer Event for a slot that does not exist. Slot and
            // endpoint stay zero, as QEMU also writes them. It takes the slot
            // that was kept free, so exactly one report goes out per full
            // episode.
            var overflow = XHCITRB(parameter: 0, status: 0, control: 0)
            overflow.completionCode = XHCICompletionCode.eventRingFull
            overflow.type = 37
            if ring.write(overflow, memory: memory) {
                eventRingFullLatched = false
                placed = true
            }
        }

        while let event = eventQueue.first, ring.hasSpace {
            guard ring.write(event, memory: memory) else { break }
            eventQueue.removeFirst()
            placed = true
        }
        if !eventQueue.isEmpty && !ring.hasSpace {
            eventRingFullLatched = true
        }
        eventRing = ring

        if placed {
            eventInterrupt = true
            raiseInterruptLocked(effects: &effects)
        }
    }

    /// Raises the interrupter for freshly placed events (xHCI 1.2 §4.17.2).
    ///
    /// While Event Handler Busy is set the guest has not finished with the
    /// ring, so no new interrupt goes out: IP stays as it is and the events
    /// wait for the guest's ERDP write. When EHB is clear the controller sets
    /// IP and EHB together and lets `updateInterruptLocked` send the message;
    /// with MSI-X that send clears IP again (§5.5.2.1).
    private func raiseInterruptLocked(effects: inout Effects) {
        guard !eventHandlerBusy else { return }
        iman |= InterrupterBits.pending
        eventHandlerBusy = true
        updateInterruptLocked(effects: &effects)
    }

    /// The guest cleared EHB by writing ERDP. Anything the ring still holds
    /// above the new dequeue pointer is unread, so the interrupter has to be
    /// raised again: the message that announced it may already have been
    /// answered by a handler that found nothing to do (§5.5.2.3.3, §4.17.2).
    private func raiseInterruptForUnreadEventsLocked(effects: inout Effects) {
        guard eventHandlerBusy == false, let ring = eventRing,
              ring.outstanding > 0, iman & InterrupterBits.pending == 0 else { return }
        raiseInterruptLocked(effects: &effects)
    }

    private func rebuildEventRingLocked() {
        guard erstsz > 0, erstba != 0, erstba & 0xF == 0 else { return }
        var segments: [XHCIEventRing.Segment] = []
        let count = min(Int(erstsz), Self.maxEventRingSegments)
        for index in 0..<count {
            let entry = erstba + UInt64(index) * 16
            guard let base = memory.read64(entry),
                  let size = memory.read32(entry + 8),
                  size > 0, base & 0xF == 0,
                  memory.contains(base, length: Int(size) * 16) else {
                return
            }
            segments.append(XHCIEventRing.Segment(base: base, size: size))
        }
        guard !segments.isEmpty else { return }
        eventRing = XHCIEventRing(segments: segments, dequeuePointer: erdp & ~UInt64(0xF))
    }

    // MARK: - Interrupts

    private var msixEnabled: Bool { msixControl & 0x8000 != 0 }
    private var msixFunctionMasked: Bool { msixControl & 0x4000 != 0 }

    private func updateInterruptLocked(effects: inout Effects) {
        // xHCI 1.2 §5.4.1: an interrupt needs both the host controller gate
        // (USBCMD.INTE) and the interrupter gate (IMAN.IE). IP and EHB move by
        // the rules above regardless; only the message or the line is gated.
        let gates = (usbcmd & CommandBits.interruptEnable != 0)
            && (iman & InterrupterBits.enabled != 0)
        let pending = gates && (iman & InterrupterBits.pending != 0)

        if msixEnabled {
            if pending {
                if !msixFunctionMasked && !msixTable[0].masked {
                    // §5.5.2.1: sending the message clears IP by itself, so one
                    // raise produces exactly one message and no IP stays stuck.
                    effects.messages.append((msixTable[0].address, msixTable[0].data))
                    iman &= ~InterrupterBits.pending
                } else {
                    // A masked vector holds one message in the PBA; the IP write
                    // that would have accompanied it is deferred too.
                    pendingVectors |= 1
                }
            }
        }

        let level = !msixEnabled && pending
        if level != lineActive {
            lineActive = level
            effects.line = level
        }
    }

    private func deliverPendingMessagesLocked() -> [(address: UInt64, data: UInt32)] {
        guard msixEnabled, !msixFunctionMasked, !msixTable[0].masked else { return [] }
        guard pendingVectors & 1 != 0 else { return [] }
        pendingVectors &= ~UInt32(1)
        // §5.5.2.1: the held interrupt is only acknowledged when it is sent.
        iman &= ~InterrupterBits.pending
        return [(msixTable[0].address, msixTable[0].data)]
    }

    private func writeMSIXTableLocked(offset: Int, value: UInt32, byteMask: UInt32) {
        guard offset < 16 else { return }
        for step in 0..<4 where byteMask & (UInt32(0xFF) << UInt32(step * 8)) != 0 {
            let position = offset + step
            guard position < 16 else { break }
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt32(step)))
            switch position {
            case 0..<8:
                let shift = UInt64(position * 8)
                var address = msixTable[0].address
                address &= ~(UInt64(0xFF) << shift)
                address |= UInt64(byte) << shift
                msixTable[0].address = address
            case 8..<12:
                let shift = UInt32((position - 8) * 8)
                var data = msixTable[0].data
                data &= ~(UInt32(0xFF) << shift)
                data |= UInt32(byte) << shift
                msixTable[0].data = data
            case 12:
                msixTable[0].masked = byte & 1 != 0
            default:
                break
            }
        }
    }

    // MARK: - Guest memory helpers

    private struct InputContext {
        var controlContext: [UInt32]
        /// Drop Context flags, Input Control Context dword 0.
        var dropFlags: UInt32
        /// Add Context flags, Input Control Context dword 1.
        var addFlags: UInt32
        var slotContext: XHCISlotContext
        var endpoints: [Int: XHCIEndpointContext]

        var endpointZero: XHCIEndpointContext? { endpoints[1] }
    }

    private func readInputContextLocked(address: UInt64) -> InputContext? {
        guard address & 0x3F == 0, memory.contains(address, length: 32 + 32 * 32) else {
            return nil
        }
        var control: [UInt32] = []
        for index in 0..<8 {
            guard let word = memory.read32(address + UInt64(index * 4)) else { return nil }
            control.append(word)
        }
        let dropFlags = control[0]
        let addFlags = control[1]

        let slotBase = address + 32
        var slotBytes = [UInt8](repeating: 0, count: 32)
        for index in 0..<32 {
            slotBytes[index] = memory.readByte(slotBase + UInt64(index))
        }
        let slotContext = XHCISlotContext(bytes: slotBytes)

        var endpoints: [Int: XHCIEndpointContext] = [:]
        for dci in 1...31 {
            let base = address + 32 + UInt64(dci) * 32
            guard memory.contains(base, length: 32) else { break }
            var bytes = [UInt8](repeating: 0, count: 32)
            for index in 0..<32 {
                bytes[index] = memory.readByte(base + UInt64(index))
            }
            endpoints[dci] = XHCIEndpointContext(bytes: bytes)
        }

        return InputContext(
            controlContext: control,
            dropFlags: dropFlags,
            addFlags: addFlags,
            slotContext: slotContext,
            endpoints: endpoints
        )
    }

    private func writeDeviceContextLocked(slot: Slot, slotID: Int) {
        guard dcbaap != 0 else { return }
        let pointerAddress = dcbaap + UInt64(slotID * 8)
        guard let base = memory.read64(pointerAddress), base != 0,
              memory.contains(base, length: 64) else { return }
        slot.deviceContextAddress = base

        let slotBytes = slot.context.bytes
        if let destination = memory.pointer(at: base, length: 32) {
            slotBytes.withUnsafeBytes { source in
                destination.copyMemory(from: source.baseAddress!, byteCount: 32)
            }
        }
        if let endpoint = slot.endpoints[1] {
            var context = XHCIEndpointContext()
            context.state = endpoint.halted ? .halted : (endpoint.stopped ? .stopped : .running)
            context.kind = .control
            context.maxPacketSize = UInt16(endpoint.maxPacketSize)
            context.errorCount = 3
            context.dequeuePointer = endpoint.stopped
                ? (endpoint.stoppedDequeue ?? endpoint.walker.address)
                : endpoint.walker.address
            context.dequeueCycleState = endpoint.walker.cycle
            context.averageTRBLength = 8
            let bytes = context.bytes
            if let destination = memory.pointer(at: base + 32, length: 32) {
                bytes.withUnsafeBytes { source in
                    destination.copyMemory(from: source.baseAddress!, byteCount: 32)
                }
            }
        }
        for (dci, endpoint) in slot.endpoints where dci != 1 {
            var context = XHCIEndpointContext()
            context.state = endpoint.halted ? .halted : (endpoint.stopped ? .stopped : .running)
            context.kind = endpoint.kind
            context.maxPacketSize = UInt16(endpoint.maxPacketSize)
            context.interval = endpoint.interval
            context.errorCount = 3
            context.dequeuePointer = endpoint.stopped
                ? (endpoint.stoppedDequeue ?? endpoint.walker.address)
                : endpoint.walker.address
            context.dequeueCycleState = endpoint.walker.cycle
            context.averageTRBLength = endpoint.kind.isIn ? 8 : 3072
            let bytes = context.bytes
            let contextAddress = base + UInt64(dci) * 32
            if let destination = memory.pointer(at: contextAddress, length: 32) {
                bytes.withUnsafeBytes { source in
                    destination.copyMemory(from: source.baseAddress!, byteCount: 32)
                }
            }
        }

        // xHCI 1.2 §4.6.6, §4.6.11 and §6.2.3: an endpoint the model no longer has
        // (dropped, deconfigured, or cleared by Reset Device or Address Device) is
        // Disabled. Only the endpoint state (DW0 bits 2:0) changes, as QEMU's
        // xhci_disable_ep does; the other fields keep their last values.
        for dci in 2...31 where slot.endpoints[dci] == nil {
            let state = base + UInt64(dci) * 32
            guard let byte = memory.pointer(at: state, length: 1) else { continue }
            let value = byte.load(as: UInt8.self)
            if value & 0x7 != 0 {
                byte.storeBytes(of: value & 0xF8, as: UInt8.self)
            }
        }
    }

    private func writeSlotPointerLocked(slotID: Int, pointer: UInt64) {
        guard dcbaap != 0 else { return }
        memory.pointer(at: dcbaap + UInt64(slotID * 8), length: 8)?.storeBytes(of: pointer.littleEndian, toByteOffset: 0, as: UInt64.self)
    }

    private func readGuestBytes(address: UInt64, length: Int) -> [UInt8] {
        guard length > 0, let pointer = memory.pointer(at: address, length: length) else {
            return []
        }
        return Array(UnsafeRawBufferPointer(start: pointer, count: length))
    }

    private func writeGuestBytes(address: UInt64, bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return true }
        guard let destination = memory.pointer(at: address, length: bytes.count) else {
            return false
        }
        bytes.withUnsafeBytes { source in
            destination.copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
        return true
    }

    // MARK: - Effects

    private func apply(_ effects: Effects) {
        for message in effects.messages {
            msiSignal?(message.address, message.data)
        }
        if let line = effects.line {
            interruptHandler?(line)
        }
    }

    // MARK: - Byte helpers

    private func append16(_ bytes: inout [UInt8], _ value: UInt16) {
        for index in 0..<2 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    private func append32(_ bytes: inout [UInt8], _ value: UInt32) {
        for index in 0..<4 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }
}
