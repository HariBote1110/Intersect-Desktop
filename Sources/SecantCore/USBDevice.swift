// Value types and protocols shared by every USB device model on the V4d xHCI
// controller. The controller owns USB addressing and DMA, so everything that
// crosses this boundary is a plain Swift value: a device can be unit-tested
// without `GuestMemory` and without a hypervisor.

/// USB device speed as reported in the xHCI slot context and PORTSC (not the
/// raw USB encoding yet; the controller maps it).
public enum USBSpeed: UInt8, Codable, Sendable {
    case fullSpeed = 1
    case lowSpeed = 2
    case highSpeed = 3
}

/// One non-control endpoint of a device, derived by the device from its
/// configuration descriptor. The controller builds endpoint contexts from these.
public struct USBEndpoint: Equatable, Sendable {
    /// bEndpointAddress: bits 3:0 endpoint number, bit 7 direction (1 = IN).
    public var address: UInt8
    /// 1 = isochronous (unused), 2 = bulk, 3 = interrupt.
    public var transferType: UInt8
    /// wMaxPacketSize.
    public var maxPacketSize: UInt16
    /// bInterval in 1 ms units for interrupt endpoints; the controller stores
    /// it in the endpoint context (Interval field) and otherwise ignores it.
    public var interval: UInt8

    public init(address: UInt8, transferType: UInt8, maxPacketSize: UInt16, interval: UInt8) {
        self.address = address
        self.transferType = transferType
        self.maxPacketSize = maxPacketSize
        self.interval = interval
    }
}

/// Decoded 8-byte USB setup packet (little endian, USB 2.0 §9.3).
public struct USBSetup: Equatable, Sendable {
    /// bmRequestType.
    public var requestType: UInt8
    /// bRequest.
    public var request: UInt8
    /// wValue.
    public var value: UInt16
    /// wIndex.
    public var index: UInt16
    /// wLength.
    public var length: UInt16

    /// Decode the raw bytes a Setup Stage TRB carries. `bytes` must be exactly
    /// the eight setup bytes; anything else is a controller bug, not a guest
    /// error, so it traps instead of stalling the pipe.
    public init(bytes: [UInt8]) {
        precondition(bytes.count == 8, "a USB setup packet is exactly 8 bytes, got \(bytes.count)")
        self.requestType = bytes[0]
        self.request = bytes[1]
        self.value = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        self.index = UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
        self.length = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
    }

    public init(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: UInt16) {
        self.requestType = requestType
        self.request = request
        self.value = value
        self.index = index
        self.length = length
    }

    /// Direction of the data stage: bit 7 of bmRequestType is 1 for
    /// device-to-host.
    public var isDeviceToHost: Bool {
        requestType & 0x80 != 0
    }

    /// Recipient of the request: bits 4:0 of bmRequestType (0 = device,
    /// 1 = interface, 2 = endpoint, 3 = other).
    public var recipient: UInt8 {
        requestType & 0x1F
    }

    /// Request type: bits 6:5 of bmRequestType (0 = standard, 1 = class,
    /// 2 = vendor, 3 = reserved).
    public var type: UInt8 {
        (requestType >> 5) & 3
    }
}

/// Result of a control transfer handed to the device.
public enum USBControlResponse: Equatable, Sendable {
    /// No data stage: finish the status stage with no data.
    case none
    /// Device-to-host: the exact payload. The controller sends min(count, wLength)
    /// bytes; a short data stage ends the transfer with that many bytes.
    case dataIn([UInt8])
    /// Host-to-device: the bytes the guest wrote in the data stage, consumed by
    /// the device. The length must not exceed wLength.
    case dataAccepted(count: Int)
    /// Stall the control pipe (halted until the next SETUP or Clear Feature).
    case stall
}

/// Result of an endpoint data transfer.
public enum USBInResult: Equatable, Sendable {
    /// The device returned these bytes (already a copy of its own storage).
    case data([UInt8])
    /// No data available now: the controller keeps the TD pending (NAK
    /// semantics) for interrupt AND bulk endpoints, and retries when the device
    /// calls its data-ready callback. A guest may queue the bulk IN TD before
    /// the CBW has been processed; stalling there would break BOT.
    case noData
    case stalled
}

public enum USBOutResult: Equatable, Sendable {
    /// The device consumed the whole buffer.
    case accepted
    /// The device cannot take the data now: a NAK, not an error. CDC-NCM
    /// answers this while alternate setting 0 is selected, and the controller
    /// keeps the Transfer Descriptor queued and retries it from `pollDevice`
    /// when the device announces readiness, exactly as `.noData` works for IN.
    case notReady
    case stalled
}

/// A USB device attached to a root port. The controller owns USB addressing, so
/// the device never sees its own address.
public protocol USBDevice: AnyObject {
    var speed: USBSpeed { get }

    /// Full descriptor bytes.
    var deviceDescriptor: [UInt8] { get }
    /// Configuration 0's complete descriptor bundle (configuration + interface +
    /// class-specific + endpoint descriptors, USB 2.0 §9.5 order). nil => stall.
    func configurationDescriptor(_ index: UInt8) -> [UInt8]?
    /// nil => stall. Language 0x0409 must work for the keyboard.
    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]?

    /// Non-control endpoints of configuration 1 (address values only; the
    /// controller pairs 0x0n OUT and 0x8n IN as one endpoint context).
    var dataEndpoints: [USBEndpoint] { get }

    /// A control transfer. `dataOut` carries the data-stage bytes on
    /// host-to-device requests and is empty otherwise; `dataInCapacity` is
    /// wLength on device-to-host requests (the device need not pre-truncate:
    /// the controller truncates to wLength before DMA).
    func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse

    /// Bulk/interrupt OUT packet arrival (or poll of a pending OUT TD).
    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult

    /// Bulk/interrupt IN poll. The controller calls this when it wants data for
    /// an IN transfer. `noData` leaves the TD pending (interrupt and bulk).
    func endpointIn(address: UInt8) -> USBInResult

    /// Port reset (or Disable Slot/Reset Device): return to the default state —
    /// configuration 0, boot protocol (HID), report queues flushed, BOT state
    /// machine idle, pending class request state cleared.
    func reset()

    /// Re-arm hook: the controller installs a thread-safe callback so the device
    /// can announce "a report is queued now". A device that has just appended a
    /// report to an empty outgoing queue calls it; the controller may then
    /// complete a pending interrupt-IN TD. Devices must call it *without* holding
    /// their own lock. The callback takes the sender so one shared closure can be
    /// installed on every device.
    func setDataReady(_ callback: (@Sendable (_ device: USBDevice) -> Void)?)
}

// MARK: - Mass-storage media interface

/// The SCSI side of the mass-storage stack, behind the BOT state machine. One
/// instance per LUN: the BOT layer feeds it CBW command blocks and packages the
/// reply as the data phase, so the SCSI emulation never sees USB framing.
public protocol BOTMedia: AnyObject {
    /// SCSI OpCode handling: build the data-in payload for the command bytes,
    /// or return a status. See `SCSICDROM`.
    func execute(command: [UInt8], outData: [UInt8]) -> BOTMediaResult
    /// Unused convenience, may return [].
    func formatUnitData() -> [UInt8]
}

public enum BOTMediaResult: Equatable, Sendable {
    case dataIn([UInt8])
    /// No data stage, immediate CSW status.
    case status(phase: BOTStatusInfo)
}

/// The sense data a failed SCSI command reports in its CSW, and that a
/// following REQUEST SENSE returns (SPC-3 sense key / ASC / ASCQ).
public struct BOTStatusInfo: Equatable, Sendable {
    public var senseKey: UInt8
    public var asc: UInt8
    public var ascq: UInt8

    public init(senseKey: UInt8, asc: UInt8, ascq: UInt8) {
        self.senseKey = senseKey
        self.asc = asc
        self.ascq = ascq
    }
}
