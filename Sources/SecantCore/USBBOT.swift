import Foundation

/// USB bulk-only transport (BOT 1.0) state machine for a read-only CD-ROM, and
/// the USB device the xHCI controller's `USBDevice` conformance talks to.
///
/// The class owns everything USB-framing specific: the 31-byte Command Block
/// Wrapper (CBW) and 13-byte Command Status Wrapper (CSW), the data-phase
/// direction bookkeeping, the residue rule of BOT §5.3, the two bulk-only class
/// requests (Get Max LUN and Mass Storage Reset) and the stall discipline of
/// §5.3.1/§5.4.1. The SCSI command set itself lives behind `BOTMedia`.
///
/// The state machine is driven entirely by the vCPU thread (bulk transfers are
/// doorbell-driven), so it needs no lock; `@unchecked Sendable` is only needed
/// because the `USBDevice` protocol carries it.
public final class USBMassStorageBOT: USBDevice, @unchecked Sendable {
    // MARK: - Constants

    private enum Signature {
        /// "USBC": the first four bytes of a CBW (BOT 1.0 §6.2.1).
        static let cbw: [UInt8] = [0x55, 0x53, 0x42, 0x43]
        /// "USBS": the first four bytes of a CSW (BOT 1.0 §6.3.1).
        static let csw: [UInt8] = [0x55, 0x53, 0x42, 0x53]
    }

    private enum Length {
        static let cbw = 31
        static let csw = 13
        static let maximumCommandBlock = 16
        /// Bulk endpoint packet size from the configuration descriptor.
        static let packet = 512
        /// Largest dCBWDataTransferLength the media is asked to satisfy. Linux
        /// caps a single READ at this size; anything above is a phase error.
        static let maximumTransfer = 16 * 1024 * 1024
    }

    /// Standard requests of USB 2.0 chapter 9 used by the endpoints.
    private enum StandardRequest {
        static let getStatus: UInt8 = 0x00
        static let clearFeature: UInt8 = 0x01
        static let setFeature: UInt8 = 0x03
    }

    /// ENDPOINT_HALT selectors and the two bulk endpoint wIndex values.
    private enum Endpoint {
        /// The bulk OUT pipe, named by endpoint number + direction (0x02).
        static let out: UInt16 = 0x02
        static let `in`: UInt16 = 0x81
    }

    private enum Request {
        static let getMaxLUN: UInt8 = 0xFE
        static let massStorageReset: UInt8 = 0xFF
    }

    /// CSW status values (BOT 1.0 §6.3, table 5.3).
    private enum CommandStatus: UInt8 {
        case passed = 0
        case failed = 1
        case phaseError = 2
    }

    /// The CBW flag byte: bit 7 selects the data-phase direction.
    private static let dataInFlag: UInt8 = 0x80

    // MARK: - State

    /// A data-in phase: the whole payload is handed back in one poll, because
    /// the controller splits it into TRB-sized pieces itself.
    private struct DataInPhase {
        var payload: [UInt8]
        var tag: UInt32
        var residue: UInt32
    }

    /// A data-out phase that is accumulating host packets until the announced
    /// transfer length is reached.
    private struct DataOutPhase {
        var command: [UInt8]
        var expected: Int
        var collected: [UInt8]
        var tag: UInt32
        var transferLength: UInt32
    }

    private enum Phase {
        /// No command in flight: the next OUT packet must be a CBW.
        case waitingForCBW
        case dataIn(DataInPhase)
        case dataOut(DataOutPhase)
        /// A CSW is waiting for the next IN poll.
        case status([UInt8])
    }

    // MARK: - Public interface

    /// Always 0: the CD-ROM exposes a single logical unit (Get Max LUN).
    public var maxLUN: UInt8 { 0 }

    private let media: BOTMedia
    private var phase: Phase = .waitingForCBW

    /// Endpoint halt latches, one per direction (USB 2.0 §9.4.5). A halt makes
    /// that endpoint answer `stalled` until CLEAR_FEATURE(ENDPOINT_HALT) or a
    /// Mass Storage Reset; the phase state is kept so a pending CSW survives the
    /// halt, which is what BOT's reset recovery relies on.
    private var inHalted = false
    private var outHalted = false

    /// Set when the pending CSW reports a phase error: both endpoints halt as
    /// soon as the CSW has been handed to the host (BOT 1.0 §6.7).
    private var haltBothAfterStatus = false

    /// Bumped by every `reset()`. An announcement remembers the generation it
    /// was made in; one that reaches its executor after a reset names data the
    /// reset has already discarded, so it is dropped instead of polling the
    /// controller for it.
    private var generation: UInt64 = 0

    /// Re-arm hook installed by the controller. It is written from the
    /// controller's thread and read from the transfer thread, so it has its own
    /// lock; the state machine above needs none.
    private let callbackLock = NSLock()
    private var dataReady: (@Sendable (USBDevice) -> Void)?

    /// Where an announcement is run.
    ///
    /// The contract: the executor must run `body` asynchronously, never
    /// synchronously on the caller's thread. `endpointOut` runs under the
    /// controller's lock, so an inline call would re-enter that lock and
    /// deadlock. The VMM's executor takes `dataAbortLock` before running it,
    /// so a poll can never touch the controller while a warm reset is putting
    /// it back. It is a plain `var`: set it before the device is attached,
    /// when no transfer can be announcing anything yet.
    public var notificationExecutor: @Sendable (@escaping @Sendable () -> Void) -> Void = { body in
        DispatchQueue.global().async(execute: body)
    }

    public init(media: BOTMedia) {
        self.media = media
    }

    // MARK: - Descriptors

    public var speed: USBSpeed { .highSpeed }

    /// Eighteen-byte device descriptor: USB 2.00, class information at the
    /// interface level, 64-byte EP0 packets, own VID/PID 0x5848:0x0004.
    public var deviceDescriptor: [UInt8] {
        [
            0x12, 0x01,             // bLength, DEVICE
            0x00, 0x02,             // bcdUSB 2.00
            0x00, 0x00, 0x00,       // class, subclass, protocol
            0x40,                   // bMaxPacketSize0
            0x48, 0x58,             // idVendor 0x5848
            0x04, 0x00,             // idProduct 0x0004
            0x00, 0x01,             // bcdDevice 1.00
            0x01, 0x02, 0x00,       // iManufacturer, iProduct, iSerial
            0x01                    // bNumConfigurations
        ]
    }

    /// Configuration + interface + the two bulk endpoints (9 + 9 + 7 + 7 = 32).
    public func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        guard index == 0 else { return nil }
        return [
            0x09, 0x02, 0x20, 0x00, // bLength, CONFIGURATION, wTotalLength 32
            0x01,                   // bNumInterfaces
            0x01,                   // bConfigurationValue
            0x00,                   // iConfiguration
            0x80,                   // bus powered
            0x32,                   // 100 mA
            0x09, 0x04, 0x00, 0x00, // INTERFACE, number 0, alternate 0
            0x02,                   // two endpoints
            0x08, 0x06, 0x50,       // mass storage, SCSI transparent, BOT
            0x00,                   // iInterface
            0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00,   // EP1 OUT, bulk, 512
            0x07, 0x05, 0x81, 0x02, 0x00, 0x02, 0x00    // EP1 IN, bulk, 512
        ]
    }

    public func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        // Index 0 is the LANGID list itself, which is not language dependent: a
        // host asks for it with wIndex = 0 before it knows any LANGID, so it
        // must answer for every wIndex (USB 2.0 §9.6.7). Stalling it costs the
        // guest a retry and a "string descriptor 0 read error".
        if index == 0 {
            return [0x04, 0x03, 0x09, 0x04]
        }
        guard language == 0x0409 else { return nil }
        switch index {
        case 1:
            return Self.stringDescriptor("Intersect")
        case 2:
            return Self.stringDescriptor("Intersect USB CD-ROM")
        default:
            return nil
        }
    }

    public var dataEndpoints: [USBEndpoint] {
        [
            USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: UInt16(Length.packet), interval: 0),
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: UInt16(Length.packet), interval: 0)
        ]
    }

    // MARK: - Control transfers

    public func controlTransfer(setup: USBSetup,
                                dataOut: [UInt8],
                                dataInCapacity: Int) -> USBControlResponse {
        switch (setup.type, setup.recipient) {
        case (1, 1):
            return classRequest(setup)
        case (0, 0):
            return standardDeviceRequest(setup, dataInCapacity: dataInCapacity)
        case (0, 1):
            return standardInterfaceRequest(setup)
        case (0, 2):
            return standardEndpointRequest(setup)
        default:
            return .stall
        }
    }

    /// Bulk-only class requests (BOT 1.0 §3.2 and §3.1).
    ///
    /// Both requests are addressed to the single interface and BOT fixes every
    /// field of the setup packet, so a packet with any other wValue, wIndex or
    /// wLength is a host error and stalls (BOT 1.0 §3.1, §3.2).
    private func classRequest(_ setup: USBSetup) -> USBControlResponse {
        switch setup.request {
        case Request.getMaxLUN:
            guard setup.isDeviceToHost,
                  setup.value == 0,
                  setup.index == 0,
                  setup.length == 1 else { return .stall }
            return .dataIn([maxLUN])
        case Request.massStorageReset:
            // Host-to-device, class, interface (0x21). A device-to-host reset is
            // meaningless and the Linux/Windows drivers never send one.
            guard setup.requestType == 0x21,
                  setup.value == 0,
                  setup.index == 0,
                  setup.length == 0 else { return .stall }
            reset()
            return .none
        default:
            return .stall
        }
    }

    /// Standard requests whose recipient is the interface (USB 2.0 §9.4).
    ///
    /// The device has one interface with a single alternate setting, so
    /// SET_INTERFACE(0, 0) is accepted — Windows USBSTOR sends it during device
    /// start — and GET_INTERFACE reports alternate 0. Anything else names an
    /// interface or alternate setting that does not exist.
    private func standardInterfaceRequest(_ setup: USBSetup) -> USBControlResponse {
        switch setup.request {
        case 0x00:  // GET_STATUS(interface): nothing is set on the BOT interface.
            guard setup.isDeviceToHost else { return .stall }
            return .dataIn([0x00, 0x00])
        case 0x0A:  // GET_INTERFACE
            guard setup.isDeviceToHost, setup.index == 0 else { return .stall }
            return .dataIn([0x00])
        case 0x0B:  // SET_INTERFACE
            guard !setup.isDeviceToHost, setup.value == 0, setup.index == 0 else { return .stall }
            return .none
        default:
            return .stall
        }
    }

    /// Standard requests whose recipient is an endpoint (USB 2.0 §9.4).
    ///
    /// Only the two bulk endpoints exist; anything else is a host error. The
    /// device reports and controls the halt latches that `endpointIn` and
    /// `endpointOut` answer with, so a host can implement the BOT reset recovery
    /// of §5.3.1 without a port reset.
    private func standardEndpointRequest(_ setup: USBSetup) -> USBControlResponse {
        guard let halted = endpointHaltState(setup.index) else {
            return .stall
        }

        switch setup.request {
        case StandardRequest.getStatus where setup.isDeviceToHost:
            return .dataIn([halted ? 0x01 : 0x00, 0x00])
        case StandardRequest.clearFeature where !setup.isDeviceToHost:
            guard setup.value == 0 else { return .stall }   // ENDPOINT_HALT
            setHalted(setup.index, false)
            return .none
        case StandardRequest.setFeature where !setup.isDeviceToHost:
            guard setup.value == 0 else { return .stall }   // ENDPOINT_HALT
            setHalted(setup.index, true)
            return .none
        default:
            return .stall
        }
    }

    /// The halt latch of the endpoint named by a wIndex, or nil when the device
    /// has no such endpoint. BOT hosts name the bulk pair 0x81 (IN) and 0x02
    /// (OUT); anything else is a host error.
    private func endpointHaltState(_ index: UInt16) -> Bool? {
        switch index {
        case Endpoint.in:
            return inHalted
        case Endpoint.out:
            return outHalted
        default:
            return nil
        }
    }

    private func setHalted(_ index: UInt16, _ halted: Bool) {
        if index == Endpoint.in {
            inHalted = halted
        } else {
            outHalted = halted
        }
    }

    /// Just enough of USB 2.0 chapter 9 for enumeration to succeed.
    private func standardDeviceRequest(_ setup: USBSetup, dataInCapacity: Int) -> USBControlResponse {
        switch setup.request {
        case 0x06:  // GET_DESCRIPTOR
            let type = UInt8(truncatingIfNeeded: setup.value >> 8)
            let index = UInt8(truncatingIfNeeded: setup.value)
            switch type {
            case 0x01:
                return .dataIn(deviceDescriptor)
            case 0x02:
                return configurationDescriptor(index).map { .dataIn($0) } ?? .stall
            case 0x03:
                return stringDescriptor(index, language: setup.index).map { .dataIn($0) } ?? .stall
            case 0x06:
                // DEVICE_QUALIFIER: a high-speed-only device answers with the
                // "no other speed" qualifier, bNumConfigurations = 1.
                return .dataIn(Array(deviceQualifier.prefix(dataInCapacity)))
            default:
                return .stall
            }
        case 0x00:  // GET_STATUS
            return .dataIn([0x00, 0x00])
        case 0x08:  // GET_CONFIGURATION
            return .dataIn([0x01])
        case 0x05,  // SET_ADDRESS
             0x09,  // SET_CONFIGURATION
             0x0B,  // SET_INTERFACE
             0x03,  // SET_FEATURE
             0x01:  // CLEAR_FEATURE
            return .none
        default:
            return .stall
        }
    }

    /// The ten-byte DEVICE_QUALIFIER descriptor of a high-speed device
    /// (USB 2.0 §9.6.2): USB 2.00, class information at the interface level,
    /// 64-byte EP0 packets at the other speed, one configuration.
    private var deviceQualifier: [UInt8] {
        [
            0x0A, 0x06,             // bLength, DEVICE_QUALIFIER
            0x00, 0x02,             // bcdUSB 2.00
            0x00, 0x00, 0x00,       // class, subclass, protocol
            0x40,                   // bMaxPacketSize0 64
            0x01,                   // bNumConfigurations
            0x00                    // bReserved
        ]
    }

    // MARK: - Bulk OUT: CBW and the host-to-device data phase

    public func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        let result = processOut(address: address, data: data)
        // A CBW with an IN data phase or a finished OUT phase leaves something
        // for the host to collect, so the controller is told to poll.
        if result == .accepted, hasDataForHost {
            announceDataReady()
        }
        return result
    }

    /// Whether the current phase holds bytes the host can read right now.
    private var hasDataForHost: Bool {
        switch phase {
        case .dataIn, .status:
            return true
        case .waitingForCBW, .dataOut:
            return false
        }
    }

    private func processOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        guard address == 0x01 else { return .stalled }
        guard !outHalted else { return .stalled }

        switch phase {
        case .waitingForCBW:
            // A zero-length packet carries nothing and is simply ignored
            // (the host may pad a transfer to a packet boundary).
            guard !data.isEmpty else { return .accepted }
            return accept(commandBlockWrapper: data)

        case .dataOut(var out):
            guard !data.isEmpty else { return .accepted }
            // Only collect the announced length; a longer OUT packet is a host
            // bug and the extra bytes are dropped.
            let room = out.expected - out.collected.count
            out.collected.append(contentsOf: data.prefix(max(0, room)))
            if out.collected.count >= out.expected {
                return complete(out)
            }
            phase = .dataOut(out)
            return .accepted

        case .dataIn:
            // Host-to-device data while the device is sending: phase error.
            haltBoth()
            return .stalled

        case .status:
            // A CBW arriving before the host read the CSW: phase error.
            haltBoth()
            return .stalled
        }
    }

    /// Decode a CBW and start the command (BOT 1.0 §6.2.1). Any framing error
    /// halts both bulk endpoints and no CSW is produced at all.
    private func accept(commandBlockWrapper bytes: [UInt8]) -> USBOutResult {
        guard bytes.count == Length.cbw,
              Array(bytes[0..<4]) == Signature.cbw else {
            haltBoth()
            return .stalled
        }

        let tag = Self.littleEndian32(bytes, at: 4)
        let transferLength = Self.littleEndian32(bytes, at: 8)
        let flags = bytes[12]
        let lun = bytes[13]
        let cbLength = bytes[14]

        guard lun == maxLUN,
              cbLength >= 1,
              Int(cbLength) <= Length.maximumCommandBlock else {
            haltBoth()
            return .stalled
        }

        let command = Array(bytes[15..<(15 + Int(cbLength))])
        let directionIn = flags & Self.dataInFlag != 0

        guard transferLength <= UInt32(Length.maximumTransfer) else {
            // Too large to be a real transfer: report a phase error without
            // troubling the media. Both latches halt — the IN one is what hosts
            // poll for the CSW, so an OUT-only latch would leave an invisible,
            // un-clearable stall on 0x81 (USB 2.0 §9.4.5). CLEAR_FEATURE on the
            // IN endpoint then releases the CSW.
            phase = .status(statusWrapper(tag: tag, residue: transferLength, status: .phaseError))
            inHalted = true
            outHalted = true
            return .accepted
        }

        guard transferLength > 0 else {
            // No data stage: the media answers immediately.
            let result = media.execute(command: command, outData: [])
            switch result {
            case .status(let sense):
                let status: CommandStatus = sense.senseKey == 0 ? .passed : .failed
                phase = .status(statusWrapper(tag: tag, residue: 0, status: status))
            case .dataIn:
                // Data with no room for it is a phase error.
                phase = .status(statusWrapper(tag: tag, residue: 0, status: .phaseError))
                haltBothAfterStatus = true
            }
            return .accepted
        }

        if directionIn {
            let result = media.execute(command: command, outData: [])
            switch result {
            case .dataIn(let payload):
                beginDataIn(payload: payload, tag: tag, transferLength: transferLength)
            case .status(let sense):
                // No data although the CBW promised a data phase: halt the IN
                // endpoint and keep the CSW for after CLEAR_FEATURE. The status
                // is the media's result (a shortfall is not a phase error).
                let status: CommandStatus = sense.senseKey == 0 ? .passed : .failed
                phase = .status(statusWrapper(tag: tag,
                                              residue: transferLength,
                                              status: status))
                inHalted = true
            }
            return .accepted
        }

        // Host-to-device data phase: collect the packets, then ask the media.
        phase = .dataOut(DataOutPhase(command: command,
                                      expected: Int(transferLength),
                                      collected: [],
                                      tag: tag,
                                      transferLength: transferLength))
        return .accepted
    }

    /// Truncate the media's payload to the announced transfer length. Less data
    /// than announced is a short packet; the CSW follows on the next poll.
    private func beginDataIn(payload: [UInt8], tag: UInt32, transferLength: UInt32) {
        let sent = min(payload.count, Int(transferLength))
        let residue = transferLength - UInt32(sent)
        let body = Array(payload.prefix(sent))
        if body.isEmpty {
            // Nothing to send while the host expects data: halt the IN endpoint
            // and let the CSW out after CLEAR_FEATURE(ENDPOINT_HALT).
            phase = .status(statusWrapper(tag: tag, residue: residue, status: .passed))
            inHalted = true
        } else {
            phase = .dataIn(DataInPhase(payload: body, tag: tag, residue: residue))
        }
    }

    /// The data-out phase is complete: hand the collected bytes to the media.
    private func complete(_ out: DataOutPhase) -> USBOutResult {
        let result = media.execute(command: out.command, outData: out.collected)
        switch result {
        case .dataIn:
            // The command answers with data although the host sent some.
            phase = .status(statusWrapper(tag: out.tag,
                                          residue: out.transferLength,
                                          status: .phaseError))
            haltBothAfterStatus = true
        case .status(let sense):
            let status: CommandStatus = sense.senseKey == 0 ? .passed : .failed
            // A failed medium did not take the data: the whole transfer length
            // is the residue (BOT 1.0 §6.3, rule 2).
            let residue = status == .passed ? 0 : out.transferLength
            phase = .status(statusWrapper(tag: out.tag, residue: residue, status: status))
        }
        return .accepted
    }

    /// Halt both bulk endpoints (framing error, phase error).
    private func haltBoth() {
        inHalted = true
        outHalted = true
    }

    // MARK: - Bulk IN: data phase and CSW

    public func endpointIn(address: UInt8) -> USBInResult {
        guard address == 0x81 else { return .stalled }
        guard !inHalted else { return .stalled }

        switch phase {
        case .waitingForCBW:
            return .noData

        case .dataIn(let inFlight):
            phase = .status(statusWrapper(tag: inFlight.tag,
                                          residue: inFlight.residue,
                                          status: .passed))
            return .data(inFlight.payload)

        case .dataOut:
            // The host has not finished sending: nothing to hand back yet.
            return .noData

        case .status(let csw):
            phase = .waitingForCBW
            if haltBothAfterStatus {
                haltBothAfterStatus = false
                haltBoth()
            }
            return .data(csw)
        }
    }

    // MARK: - Recovery

    /// Port reset, Reset Device or Mass Storage Reset: back to waiting for a
    /// CBW with both halts cleared (BOT 1.0 §5.3.4).
    public func reset() {
        phase = .waitingForCBW
        haltBothAfterStatus = false
        inHalted = false
        outHalted = false
        callbackLock.lock()
        generation &+= 1
        callbackLock.unlock()
    }

    public func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        callbackLock.lock()
        dataReady = callback
        callbackLock.unlock()
    }

    /// Announce freshly queued host-bound data. The controller installs one
    /// shared closure that re-polls the device, and the call must happen
    /// **without** the controller's lock: `endpointOut` runs with that lock
    /// held, so an inline call would re-enter `pollDevice` and deadlock. The
    /// announcement therefore always leaves the caller's thread.
    ///
    /// The generation is captured when the announcement is made and checked
    /// again when it runs, so an announcement that a reset overtook is dropped.
    private func announceDataReady() {
        callbackLock.lock()
        let callback = dataReady
        let announced = generation
        callbackLock.unlock()
        guard let callback else { return }
        notificationExecutor { [weak self] in
            guard let self, self.currentGeneration == announced else { return }
            callback(self)
        }
    }

    /// The generation read from the thread that runs an announcement.
    private var currentGeneration: UInt64 {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        return generation
    }

    // MARK: - Helpers

    /// The 13-byte CSW (BOT 1.0 §6.3.1).
    private func statusWrapper(tag: UInt32, residue: UInt32, status: CommandStatus) -> [UInt8] {
        var bytes = Signature.csw
        bytes.append(contentsOf: Self.littleEndianBytes(tag))
        bytes.append(contentsOf: Self.littleEndianBytes(residue))
        bytes.append(status.rawValue)
        return bytes
    }

    private static func stringDescriptor(_ text: String) -> [UInt8] {
        let units = Array(text.utf16)
        var bytes: [UInt8] = [UInt8(2 + units.count * 2), 0x03]
        for unit in units {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit >> 8))
        }
        return bytes
    }

    private static func littleEndianBytes(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
    }

    private static func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { partial, index in
            partial | (UInt32(bytes[offset + index]) << (8 * UInt32(index)))
        }
    }
}
