import Foundation

/// USB CDC-NCM 1.0 (Network Control Model) device model, the first step of the
/// home-made VMM's networking: Windows 11 ARM64 ships `usbncm.inf` in its
/// DriverStore, so the guest gets a network adapter from the stock driver on an
/// xHCI port. The host side of the link is the caller's problem: this class only
/// converts between Ethernet frames and NCM transfer blocks (NTBs).
///
/// Framing owned here:
///
/// - the configuration bundle (interface association, communication interface
///   with the CDC functional descriptors, data interface with alternate 0/1 and
///   one bulk pair),
/// - the NCM class requests of NCM 1.0 §6.2 (NTB parameters, NTB format, input
///   size, Ethernet packet filter),
/// - the two connection notifications of CDC 1.2 §6.3.1/§6.3.2,
/// - the 16-bit NTB (NTH16 + NDP16) both directions. The controller hands over
///   one transfer request block at a time, and a TRB may hold any number of
///   bytes, so an outgoing NTB ends where its own NTH16 `wBlockLength` says it
///   ends, never at a packet boundary. A transfer shorter than a full packet is
///   also taken as the end of the block, and a header whose block length is
///   impossible discards what was buffered.
///
/// Windows' UsbNcm driver selects alternate setting 1 of the data interface with
/// SET_INTERFACE before it sends or accepts a single frame. While alternate 0 is
/// selected both bulk pipes draw no data (a NAK: `.notReady` outwards, `.noData`
/// inwards) rather than stalling, because a host may already have a transfer
/// request queued when it toggles the alternate setting.
///
/// The queue towards the guest is filled from the host's I/O thread, so every
/// piece of mutable state sits behind one lock; `onTransmit` runs on the vCPU
/// thread and is invoked outside the lock.
public final class USBNCMDevice: USBDevice, @unchecked Sendable {
    // MARK: - Identity

    /// 0x1209 is pid.codes' shared development vendor ID and 0x0001 its first
    /// unassigned product ID. They are placeholders for research images only:
    /// a shipped product needs its own allocation, and Windows' driver matching
    /// (usbncm.inf) is by class, not by these numbers.
    public static let vendorID: UInt16 = 0x1209
    public static let productID: UInt16 = 0x0001

    /// String descriptor indices of the device descriptor.
    private enum StringIndex {
        static let manufacturer: UInt8 = 1
        static let product: UInt8 = 2
        /// iMACAddress of the Ethernet Networking functional descriptor. NCM
        /// inherits CDC ECM §5.4: the twelve upper-case hex digits of the
        /// *device's own* MAC, which both cdc_ncm and UsbNcm.sys adopt as the
        /// guest adapter's address. Reporting the host-side peer here would make
        /// the guest originate frames with the address of its own peer.
        static let macAddress: UInt8 = 3
    }

    // MARK: - Constants

    private enum Length {
        /// Bulk endpoint packet size from the configuration descriptor.
        static let packet = 512
        /// Interrupt IN packet size: one notification fits exactly.
        static let notificationPacket = 16
        /// NTH16 is twelve bytes (NCM 1.0 table 3-1).
        static let ntbHeader = 12
        /// The NDP16 header without its entries (table 3-3).
        static let ndpHeader = 8
        /// The zero entry that terminates an NDP16.
        static let ndpTerminator = 4
        /// Largest Ethernet frame the device advertises (wMaxSegmentSize).
        static let maximumSegment = 1514
        /// The shortest thing that can be an Ethernet frame.
        static let minimumFrame = 14
        /// dwNtbInMaxSize and dwNtbOutMaxSize.
        static let maximumNTB = 16_384
        /// wNdpInAlignment / wNdpOutAlignment and the NDP divisor.
        static let alignment = 4
        /// Frames the host side may queue before the oldest are discarded.
        static let receiveQueueDepth = 256
    }

    /// The bulk and interrupt endpoint addresses of the configuration.
    private enum Endpoint {
        static let notificationIn: UInt8 = 0x81
        static let bulkIn: UInt8 = 0x82
        static let bulkOut: UInt8 = 0x01
    }

    /// Interface numbers of the two-interface configuration.
    private enum Interface {
        static let communication: UInt16 = 0
        static let data: UInt16 = 1
    }

    /// NCM class requests (NCM 1.0 §6.2, table 6-2).
    private enum Request {
        static let getNtbParameters: UInt8 = 0x80
        static let getNtbFormat: UInt8 = 0x83
        static let setNtbFormat: UInt8 = 0x84
        static let getNtbInputSize: UInt8 = 0x85
        static let setNtbInputSize: UInt8 = 0x86
        static let getMaxDatagramSize: UInt8 = 0x87
        static let setMaxDatagramSize: UInt8 = 0x88
        /// CDC 1.2 §6.8.2, sent to the communication interface.
        static let setEthernetPacketFilter: UInt8 = 0x43
    }

    /// The four-byte signatures that identify an NTB and its NDP.
    private enum Signature {
        /// "NCMH": a 16-bit NTB header (NCM 1.0 §3.2.1).
        static let nth16: [UInt8] = [0x4E, 0x43, 0x4D, 0x48]
        /// "NCM0": an NDP16 without datagram CRC (NCM 1.0 §3.3.1).
        static let ndp16: [UInt8] = [0x4E, 0x43, 0x4D, 0x30]
        /// "NCM1": an NDP16 that carries a CRC after every datagram.
        static let ndp16CRC: [UInt8] = [0x4E, 0x43, 0x4D, 0x31]
    }

    /// Notification codes (CDC 1.2 §6.3, table 20).
    private enum NotificationCode {
        static let networkConnection: UInt8 = 0x00
        static let connectionSpeedChange: UInt8 = 0x2A
    }

    /// One gigabit per second, reported in both directions.
    private static let linkSpeed: UInt32 = 1_000_000_000

    // MARK: - Public state

    /// The MAC address the guest sees on its adapter (the device's own address),
    /// reported as iMACAddress.
    public let guestMACAddress: [UInt8]
    /// The MAC address of the host side of the link. It is *not* the adapter
    /// address of the guest: the guest's NIC would then originate frames with
    /// the address of its own peer.
    public let hostMACAddress: [UInt8]

    /// Fallback guest address for callers that do not care: a locally
    /// administered unicast address (the 0x02 bit marks it as such), so it can
    /// never collide with a globally assigned one.
    public static let defaultGuestMACAddress: [UInt8] = [0x02, 0x00, 0x5A, 0x4E, 0x43, 0x4E]

    /// Guest-to-host frames: one call per Ethernet frame of an accepted NTB.
    /// Read under the device lock, because it is invoked from the vCPU thread
    /// while the host may replace it.
    public var onTransmit: ([UInt8]) -> Void {
        get {
            lock.lock()
            defer { lock.unlock() }
            return transmitHandler
        }
        set {
            lock.lock()
            transmitHandler = newValue
            lock.unlock()
        }
    }

    /// NTBs discarded because they did not parse.
    public var droppedNTBs: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedNTBCount
    }

    /// Frames discarded because the receive queue was full.
    public var droppedReceiveFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedFrameCount
    }

    /// The Ethernet packet filter last written with SET_ETHERNET_PACKET_FILTER
    /// (bits: promiscuous, all multicast, directed, broadcast, multicast).
    public var packetFilter: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return filterValue
    }

    /// The current dwNtbInMaxSize, as set by SET_NTB_INPUT_SIZE.
    public var ntbInputSize: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return inputSize
    }

    /// True while the data interface sits on alternate setting 1.
    public var isDataInterfaceActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return altSetting == 1
    }

    // MARK: - Private state

    private let lock = NSLock()
    private var dataReady: (@Sendable (USBDevice) -> Void)?

    /// Bumped by every `reset()`. An announcement remembers the generation it
    /// was made in; one that reaches its executor after a reset names data the
    /// reset has already discarded, so it is dropped instead of polling the
    /// controller for it (the rule USBMassStorageBOT follows).
    private var generation: UInt64 = 0

    /// Where an announcement is run.
    ///
    /// The contract matches `USBMassStorageBOT.notificationExecutor`: run
    /// `body` asynchronously, never synchronously on the caller's thread.
    /// `endpointOut` and the alternate-setting switch run under the
    /// controller's lock, so an inline call would re-enter `pollDevice` and
    /// deadlock. The VMM's executor takes `dataAbortLock` before running it,
    /// so a poll can never touch the controller while a warm reset is putting
    /// it back. It is a plain `var`: set it before the device is attached,
    /// when nothing can be announcing yet.
    public var notificationExecutor: @Sendable (@escaping @Sendable () -> Void) -> Void = { body in
        DispatchQueue.global().async(execute: body)
    }

    /// Alternate setting of the data interface: 0 = idle, 1 = data path open.
    private var altSetting: UInt8 = 0
    /// Pending interrupt-IN notifications, oldest first.
    private var notifications: [[UInt8]] = []
    /// Partial bulk-OUT NTB while the host is still sending packets.
    private var outBuffer: [UInt8] = []
    /// Frames waiting for the next bulk-IN poll, oldest first.
    private var receiveQueue: [[UInt8]] = []
    /// NTH16 wSequence of the next NTB; reset by selecting alternate 0.
    private var sequence: UInt16 = 0
    private var inputSize = UInt32(Length.maximumNTB)
    private var filterValue: UInt16 = 0
    private var droppedNTBCount = 0
    private var droppedFrameCount = 0
    private var transmitHandler: ([UInt8]) -> Void = { _ in }

    // MARK: - Init

    /// `guestMACAddress` is the adapter address inside the guest, reported as
    /// iMACAddress; `hostMACAddress` the peer address on the host side, which
    /// only the caller's bridging/NAT layer needs.
    public init(guestMACAddress: [UInt8] = USBNCMDevice.defaultGuestMACAddress,
                hostMACAddress: [UInt8] = [0x02, 0x00, 0x5A, 0x4E, 0x43, 0x4D]) {
        precondition(guestMACAddress.count == 6, "an Ethernet MAC address is six bytes")
        precondition(hostMACAddress.count == 6, "an Ethernet MAC address is six bytes")
        self.guestMACAddress = guestMACAddress
        self.hostMACAddress = hostMACAddress
    }

    // MARK: - Descriptors

    public var speed: USBSpeed { .highSpeed }

    /// Eighteen-byte device descriptor: USB 2.00, Miscellaneous / Common Class /
    /// Interface Association at the device level (which is what makes Windows
    /// load usbccgp and hand the collection to UsbNcm.sys), 64-byte EP0 packets,
    /// development VID/PID.
    public var deviceDescriptor: [UInt8] {
        [
            0x12, 0x01,             // bLength, DEVICE
            0x00, 0x02,             // bcdUSB 2.00
            0xEF, 0x02, 0x01,       // class EFh: misc, common class, IAD
            0x40,                   // bMaxPacketSize0 64
            0x09, 0x12,             // idVendor 0x1209
            0x01, 0x00,             // idProduct 0x0001
            0x00, 0x01,             // bcdDevice 1.00
            0x01, 0x02, 0x00,       // iManufacturer, iProduct, no serial
            0x01                    // bNumConfigurations
        ]
    }

    /// The whole configuration bundle: configuration, the interface association
    /// of the two CDC-NCM interfaces, the communication interface with its four
    /// functional descriptors and the notification endpoint, then both
    /// alternate settings of the data interface (9 + 8 + 45 + 32 = 94 bytes).
    public func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        guard index == 0 else { return nil }
        return [
            0x09, 0x02, 0x5E, 0x00, // CONFIGURATION, wTotalLength 94
            0x02,                   // bNumInterfaces
            0x01,                   // bConfigurationValue
            0x00,                   // iConfiguration
            0x80,                   // bus powered
            0x32,                   // 100 mA

            // Interface association (USB ECN, 0x0B): interfaces 0 and 1 form one
            // NCM function. bFunctionClass/SubClass are what usbncm.inf matches
            // on the interface-collection node.
            0x08, 0x0B, 0x00, 0x02, 0x02, 0x0D, 0x00, 0x00,

            // Communication interface 0: class 02h, subclass 0Dh (NCM), protocol 00h.
            0x09, 0x04, 0x00, 0x00, 0x01, 0x02, 0x0D, 0x00, 0x00,
            // CDC header functional descriptor, bcdCDC 1.10.
            0x05, 0x24, 0x00, 0x10, 0x01,
            // Union: interface 0 is the master of interface 1.
            0x05, 0x24, 0x06, 0x00, 0x01,
            // Ethernet Networking: iMACAddress 3, no statistics, 1514-byte
            // segments, no multicast filters, no power filters.
            0x0D, 0x24, 0x0F, 0x03,
            0x00, 0x00, 0x00, 0x00,
            0xEA, 0x05,
            0x00, 0x00,
            0x00,
            // NCM: bcdNcmVersion 1.00, bmNetworkCapabilities 0.
            0x06, 0x24, 0x1A, 0x00, 0x01, 0x00,
            // Notification endpoint: interrupt IN, 16-byte packets, 8 ms.
            0x07, 0x05, 0x81, 0x03, 0x10, 0x00, 0x08,

            // Data interface 1, alternate 0: no endpoints (no bandwidth). Class 0Ah,
            // protocol 01h: the NTB data interface of NCM 1.0.
            0x09, 0x04, 0x01, 0x00, 0x00, 0x0A, 0x00, 0x01, 0x00,
            // Data interface 1, alternate 1: the bulk pair.
            0x09, 0x04, 0x01, 0x01, 0x02, 0x0A, 0x00, 0x01, 0x00,
            0x07, 0x05, 0x82, 0x02, 0x00, 0x02, 0x00,   // EP2 IN, bulk, 512
            0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00    // EP1 OUT, bulk, 512
        ]
    }

    public func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        // Index 0 is the LANGID table (USB 2.0 §9.6.7). It names no language,
        // so its request carries wIndex 0, and it is answered for any wIndex:
        // a host reads it before it knows which language to ask for.
        if index == 0 {
            return [0x04, 0x03, 0x09, 0x04]
        }
        guard language == 0x0409 else { return nil }
        switch index {
        case StringIndex.manufacturer:
            return Self.stringDescriptor("Intersect")
        case StringIndex.product:
            return Self.stringDescriptor("Intersect USB NCM")
        case StringIndex.macAddress:
            return Self.stringDescriptor(Self.macString(guestMACAddress))
        default:
            return nil
        }
    }

    /// Every endpoint of configuration 1 (the controller builds one endpoint
    /// context per address). The notification endpoint belongs to the always
    /// present communication interface; the bulk pair is only enabled on
    /// alternate setting 1, which the controller does not need to know.
    public var dataEndpoints: [USBEndpoint] {
        [
            USBEndpoint(address: Endpoint.notificationIn, transferType: 3,
                        maxPacketSize: UInt16(Length.notificationPacket), interval: 8),
            USBEndpoint(address: Endpoint.bulkIn, transferType: 2,
                        maxPacketSize: UInt16(Length.packet), interval: 0),
            USBEndpoint(address: Endpoint.bulkOut, transferType: 2,
                        maxPacketSize: UInt16(Length.packet), interval: 0)
        ]
    }

    // MARK: - Control transfers

    public func controlTransfer(setup: USBSetup,
                                dataOut: [UInt8],
                                dataInCapacity: Int) -> USBControlResponse {
        switch (setup.type, setup.recipient) {
        case (1, 1):
            return classRequest(setup, dataOut: dataOut)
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

    /// The NCM class requests of table 6-2, plus the CDC Ethernet filter.
    ///
    /// The device advertises `bmNetworkCapabilities = 0`, so it has no optional
    /// capability that GET/SET_MAX_DATAGRAM_SIZE could negotiate; those two
    /// requests stall, which the NCM host driver expects when the capability bit
    /// is clear.
    private func classRequest(_ setup: USBSetup, dataOut: [UInt8]) -> USBControlResponse {
        switch setup.request {
        case Request.getNtbParameters:
            guard setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            return .dataIn(Self.ntbParameters)

        case Request.getNtbFormat:
            guard setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            // Only 16-bit NTBs are supported, so the answer is always zero.
            return .dataIn([0x00, 0x00])

        case Request.setNtbFormat:
            guard !setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            guard setup.value == 0 else { return .stall }   // 1 = NTB32: unsupported
            return .none

        case Request.getNtbInputSize:
            guard setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            lock.lock()
            let size = inputSize
            lock.unlock()
            return .dataIn(Self.ntbInputSizeValue(size))

        case Request.setNtbInputSize:
            guard !setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            guard dataOut.count >= 4 else { return .stall }
            let requested = Self.littleEndian32(dataOut, at: 0)
            guard requested > 0, requested <= UInt32(Length.maximumNTB) else { return .stall }
            lock.lock()
            inputSize = requested
            lock.unlock()
            return .none

        case Request.setEthernetPacketFilter:
            guard !setup.isDeviceToHost, setup.index == Interface.communication else { return .stall }
            lock.lock()
            filterValue = setup.value
            lock.unlock()
            return .none

        case Request.getMaxDatagramSize, Request.setMaxDatagramSize:
            return .stall

        default:
            return .stall
        }
    }

    /// The 28-byte NTB parameter block (NCM 1.0 table 6-3). Only NTB16 is
    /// offered; the NDP rules are the ones of table 3-3 (four-byte divisor,
    /// four-byte alignment, no payload remainder).
    private static var ntbParameters: [UInt8] {
        var bytes: [UInt8] = []
        bytes.append(contentsOf: littleEndian16(28))                        // wLength
        bytes.append(contentsOf: littleEndian16(0x0001))                    // bmNtbFormatsSupported: NTB16
        bytes.append(contentsOf: littleEndian32(UInt32(Length.maximumNTB))) // dwNtbInMaxSize
        bytes.append(contentsOf: littleEndian16(UInt16(Length.alignment)))  // wNdpInDivisor
        bytes.append(contentsOf: littleEndian16(0))                         // wNdpInPayloadRemainder
        bytes.append(contentsOf: littleEndian16(UInt16(Length.alignment)))  // wNdpInAlignment
        bytes.append(contentsOf: littleEndian16(0))                         // wReserved
        bytes.append(contentsOf: littleEndian32(UInt32(Length.maximumNTB))) // dwNtbOutMaxSize
        bytes.append(contentsOf: littleEndian16(UInt16(Length.alignment)))  // wNdpOutDivisor
        bytes.append(contentsOf: littleEndian16(0))                         // wNdpOutPayloadRemainder
        bytes.append(contentsOf: littleEndian16(UInt16(Length.alignment)))  // wNdpOutAlignment
        bytes.append(contentsOf: littleEndian16(0))                         // wNtbOutMaxDatagrams: no limit
        return bytes
    }

    /// The eight-byte NTB input size answer (table 6-4): the maximum size and an
    /// unconstrained datagram count.
    private static func ntbInputSizeValue(_ size: UInt32) -> [UInt8] {
        littleEndian32(size) + [0x00, 0x00, 0x00, 0x00]
    }

    /// Standard requests whose recipient is the interface (USB 2.0 §9.4).
    ///
    /// Interface 0 has a single alternate setting; interface 1 owns the data
    /// path, and selecting alternate 1 starts it.
    private func standardInterfaceRequest(_ setup: USBSetup) -> USBControlResponse {
        switch setup.request {
        case 0x00:  // GET_STATUS: no interface status bits are set.
            guard setup.isDeviceToHost else { return .stall }
            return .dataIn([0x00, 0x00])

        case 0x0A:  // GET_INTERFACE
            guard setup.isDeviceToHost else { return .stall }
            switch setup.index {
            case Interface.communication:
                return .dataIn([0x00])
            case Interface.data:
                lock.lock()
                let alternate = altSetting
                lock.unlock()
                return .dataIn([alternate])
            default:
                return .stall
            }

        case 0x0B:  // SET_INTERFACE
            guard !setup.isDeviceToHost else { return .stall }
            switch setup.index {
            case Interface.communication:
                guard setup.value == 0 else { return .stall }
                return .none
            case Interface.data:
                guard setup.value <= 1 else { return .stall }
                selectDataAlternate(UInt8(setup.value))
                return .none
            default:
                return .stall
            }

        default:
            return .stall
        }
    }

    /// Standard requests whose recipient is an endpoint (USB 2.0 §9.4). The
    /// controller owns the halt latches, so the device only has to name the
    /// endpoints that exist.
    private func standardEndpointRequest(_ setup: USBSetup) -> USBControlResponse {
        guard [Endpoint.notificationIn, Endpoint.bulkIn, Endpoint.bulkOut]
            .contains(UInt8(truncatingIfNeeded: setup.index)) else { return .stall }

        switch setup.request {
        case 0x00:  // GET_STATUS
            guard setup.isDeviceToHost else { return .stall }
            return .dataIn([0x00, 0x00])
        case 0x01,  // CLEAR_FEATURE
             0x03:  // SET_FEATURE
            guard !setup.isDeviceToHost, setup.value == 0 else { return .stall }
            return .none
        default:
            return .stall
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
                // DEVICE_QUALIFIER: high-speed-only, so the qualifier describes
                // the same (single) configuration at the other speed.
                return .dataIn(Array(deviceQualifier.prefix(dataInCapacity)))
            default:
                return .stall
            }
        case 0x00:  // GET_STATUS
            return .dataIn([0x00, 0x00])
        case 0x08:  // GET_CONFIGURATION
            return .dataIn([0x01])
        case 0x09:  // SET_CONFIGURATION
            guard !setup.isDeviceToHost else { return .stall }
            if setup.value == 0 { selectDataAlternate(0) }
            return .none
        case 0x05,  // SET_ADDRESS
             0x0B,  // SET_INTERFACE
             0x03,  // SET_FEATURE
             0x01:  // CLEAR_FEATURE
            return .none
        default:
            return .stall
        }
    }

    /// The ten-byte DEVICE_QUALIFIER of a high-speed device (USB 2.0 §9.6.2).
    /// The class triple has to repeat the device descriptor's, because a host
    /// matches the qualifier against the device, not against a configuration.
    private var deviceQualifier: [UInt8] {
        [
            0x0A, 0x06,             // bLength, DEVICE_QUALIFIER
            0x00, 0x02,             // bcdUSB 2.00
            0xEF, 0x02, 0x01,       // Miscellaneous, Common Class, IAD
            0x40,                   // bMaxPacketSize0 64
            0x01,                   // bNumConfigurations
            0x00                    // bReserved
        ]
    }

    // MARK: - Data interface state

    /// Open or close the data path. Selecting alternate 0 is also the NCM reset
    /// of §3.1: the sequence number restarts and every pending frame and
    /// notification is discarded.
    private func selectDataAlternate(_ alternate: UInt8) {
        var shouldAnnounce = false

        lock.lock()
        // Re-selecting alternate 1 is a no-op, but alternate 0 always counts as
        // the NCM reset of §3.1, even when it is already selected.
        let switching = altSetting != alternate
        guard switching || alternate == 0 else {
            lock.unlock()
            return
        }

        altSetting = alternate
        sequence = 0
        outBuffer = []
        if alternate == 1 {
            notifications = [Self.networkConnectionNotification(index: UInt16(Interface.communication)),
                             Self.connectionSpeedNotification(index: UInt16(Interface.communication))]
            if !receiveQueue.isEmpty { shouldAnnounce = true }
        } else {
            notifications = []
            receiveQueue = []
        }
        lock.unlock()

        if shouldAnnounce { announceDataReady() }
    }

    // MARK: - Bulk OUT: guest to host

    /// Take one OUT transfer. The controller hands over whole transfer request
    /// blocks of any length, so the block boundary is the `wBlockLength` of the
    /// NTH16 — never a USB packet boundary.
    ///
    /// The block ends as soon as the buffered bytes reach `wBlockLength`, which
    /// is what a TRB-aligned host needs; one transfer may also carry several
    /// complete blocks back to back, and bytes that cannot start another NTH16
    /// are the host's padding and are dropped. A header whose block length is
    /// impossible discards what was buffered instead of wedging the pipe.
    ///
    /// A transfer shorter than a full packet, or a zero-length one, is also
    /// taken as the end of the block: that is how a host that pads its transfer
    /// signals the end, and it keeps a header whose length lied from holding
    /// the pipe forever. The cost is that a host splitting one block into
    /// several TRBs shorter than `Length.packet` would be cut short; the target
    /// hosts send either 512-byte multiples or one large transfer, so this is
    /// the lesser evil.
    public func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        guard address == Endpoint.bulkOut else { return .stalled }

        var completed: [[UInt8]] = []
        var dropped = 0

        lock.lock()
        guard altSetting == 1 else {
            // Alternate 0 draws no bandwidth: a NAK, not a halt. A bulk TD may
            // already be queued when the host toggles the alternate setting.
            lock.unlock()
            return .notReady
        }
        if !data.isEmpty {
            outBuffer.append(contentsOf: data)
        }

        // Every complete block the buffer holds leaves now. `consumedBlock`
        // remembers whether this call already gave up a block, because what
        // follows one may be the host's padding rather than another block.
        var consumedBlock = false
        while outBuffer.count >= Length.ntbHeader {
            guard Array(outBuffer[0..<4]) == Signature.nth16 else {
                // Not an NTH16, so its length field means nothing and the rest
                // of the transfer cannot be resynchronised. Before any block
                // was handed over this is garbage worth reporting; after one it
                // is the padding up to the host's transfer granularity.
                if !consumedBlock {
                    completed.append(outBuffer)
                }
                outBuffer = []
                break
            }
            let blockLength = Int(Self.littleEndian16(outBuffer, at: 8))
            guard blockLength >= Length.ntbHeader,
                  blockLength <= Length.maximumNTB else {
                // A block this device accepts can never have this length, so
                // the header is lying and keeping it would wedge the pipe.
                if !consumedBlock { dropped += 1 }
                outBuffer = []
                break
            }
            guard outBuffer.count >= blockLength else { break }
            completed.append(Array(outBuffer[0..<blockLength]))
            outBuffer.removeFirst(blockLength)
            consumedBlock = true
            // What follows the block is another NTH16, a prefix of one, or the
            // host's padding inside the transfer. Only the first two are kept:
            if outBuffer.count < Length.ntbHeader {
                // Too short to be an NTH16, so only a prefix of the signature
                // can still grow into one; anything else is padding.
                if !Self.isHeaderPrefix(outBuffer) { outBuffer = [] }
            } else if Array(outBuffer[0..<4]) != Signature.nth16 {
                // Twelve bytes or more that are not "NCMH": the length field
                // cannot be trusted, so the rest of the transfer cannot be
                // resynchronised and is dropped as padding.
                outBuffer = []
            }
            // A remainder starting with "NCMH" stays in the buffer for the
            // next round of the loop, which parses it as the following block.
        }

        // A zero-length packet, or a transfer shorter than a full packet, is
        // also the host's own end-of-transfer signal: a block length that lied
        // must not wedge the pipe, so what is buffered leaves now and the
        // parser rejects the short block. The exception is an incomplete
        // header: NCM 1.0 needs its twelve NTH16 bytes before the length can be
        // read, so a prefix of the signature waits for the transfer that
        // completes it, and anything else is dropped as padding.
        //
        // This only applies while the call has not already handed over a block:
        // after one, its remaining bytes belong to the next block, which the
        // following transfer completes.
        if !consumedBlock && (data.isEmpty || data.count < Length.packet) {
            if outBuffer.count >= Length.ntbHeader {
                completed.append(outBuffer)
                outBuffer = []
            } else if !Self.isHeaderPrefix(outBuffer) {
                outBuffer = []
            }
        } else if outBuffer.count < Length.ntbHeader && !Self.isHeaderPrefix(outBuffer) {
            outBuffer = []
        }

        droppedNTBCount += dropped
        lock.unlock()

        for ntb in completed {
            deliver(ntb)
        }
        return .accepted
    }

    /// True when the bytes could still become the NTH16 signature: empty, or a
    /// prefix of it.
    private static func isHeaderPrefix(_ bytes: [UInt8]) -> Bool {
        guard bytes.count < Signature.nth16.count else { return Array(bytes[0..<4]) == Signature.nth16 }
        return bytes == Array(Signature.nth16[0..<bytes.count])
    }

    /// Parse one complete NTB16 and hand its frames to `onTransmit`. A malformed
    /// NTB is dropped as a whole and counted; the host may resynchronise with
    /// the next transfer.
    private func deliver(_ ntb: [UInt8]) {
        guard let datagrams = Self.datagrams(in: ntb) else {
            lock.lock()
            droppedNTBCount += 1
            lock.unlock()
            return
        }
        let transmit = onTransmit
        for datagram in datagrams {
            transmit(datagram)
        }
    }

    /// The Ethernet frames of an NTB16, or nil when the block does not obey
    /// NCM 1.0 §3.2.1 and §3.3.1.
    ///
    /// Checked: the NTH16 signature and length, the block length against the
    /// bytes actually received, the NDP's position (four-byte aligned, after the
    /// NTH16, inside the block), its signature, length and the range of every
    /// datagram. Anything short of that is a framing error, not a frame.
    private static func datagrams(in ntb: [UInt8]) -> [[UInt8]]? {
        guard ntb.count >= Length.ntbHeader,
              Array(ntb[0..<4]) == Signature.nth16,
              Int(littleEndian16(ntb, at: 4)) == Length.ntbHeader else { return nil }

        let blockLength = Int(littleEndian16(ntb, at: 8))
        guard blockLength >= Length.ntbHeader, blockLength <= ntb.count else { return nil }

        let ndpIndex = Int(littleEndian16(ntb, at: 10))
        guard ndpIndex % Length.alignment == 0,
              ndpIndex >= Length.ntbHeader,
              ndpIndex + Length.ndpHeader + Length.ndpTerminator <= blockLength else { return nil }

        let ndpSignature = Array(ntb[ndpIndex..<(ndpIndex + 4)])
        guard ndpSignature == Signature.ndp16 || ndpSignature == Signature.ndp16CRC else { return nil }

        let ndpLength = Int(littleEndian16(ntb, at: ndpIndex + 4))
        // At least the header, one datagram entry and the zero terminator.
        guard ndpLength % Length.alignment == 0,
              ndpLength >= Length.ndpHeader + 2 * Length.ndpTerminator,
              ndpIndex + ndpLength <= blockLength else { return nil }

        var frames: [[UInt8]] = []
        var entry = ndpIndex + Length.ndpHeader
        let end = ndpIndex + ndpLength
        while entry + 4 <= end {
            let index = Int(littleEndian16(ntb, at: entry))
            let length = Int(littleEndian16(ntb, at: entry + 2))
            if index == 0 || length == 0 { break }   // terminator
            guard index >= Length.ntbHeader,
                  length >= Length.minimumFrame,
                  index + length <= blockLength else { return nil }
            frames.append(Array(ntb[index..<(index + length)]))
            entry += 4
        }
        return frames
    }

    // MARK: - Bulk IN: host to guest

    /// Queue one Ethernet frame for the guest. Thread-safe; called from the
    /// host's I/O thread. The queue keeps at most 256 frames and discards the
    /// oldest, which is what a drop-tail NIC does.
    public func receive(frame: [UInt8]) {
        var shouldAnnounce = false

        lock.lock()
        let wasEmpty = receiveQueue.isEmpty
        receiveQueue.append(frame)
        if receiveQueue.count > Length.receiveQueueDepth {
            let excess = receiveQueue.count - Length.receiveQueueDepth
            receiveQueue.removeFirst(excess)
            droppedFrameCount += excess
        }
        if wasEmpty { shouldAnnounce = true }
        lock.unlock()

        // Outside the lock: the announcement runs on the executor's thread,
        // so the controller may poll the device without a lock re-entry.
        if shouldAnnounce { announceDataReady() }
    }

    public func endpointIn(address: UInt8) -> USBInResult {
        switch address {
        case Endpoint.notificationIn:
            lock.lock()
            defer { lock.unlock() }
            guard !notifications.isEmpty else { return .noData }
            return .data(notifications.removeFirst())

        case Endpoint.bulkIn:
            lock.lock()
            defer { lock.unlock() }
            // Alternate 0 draws no bandwidth: a NAK keeps a bulk TD that was
            // already queued pending instead of halting the endpoint, which is
            // what a real device does while its alternate setting is 0.
            guard altSetting == 1 else { return .noData }
            guard let ntb = nextNTBLocked() else { return .noData }
            return .data(ntb)

        default:
            return .stalled
        }
    }

    /// Pack as many queued frames as fit into one NTB16 of at most
    /// `dwNtbInMaxSize` bytes. Datagrams start on four-byte boundaries, which is
    /// what wNdpInAlignment promises.
    ///
    /// A frame that cannot fit even on its own is dropped and counted rather
    /// than sent in an oversized block: the host discards any NTB larger than
    /// the size it negotiated, so sending it would lose the frame silently
    /// anyway, and the next frame may still fit.
    private func nextNTBLocked() -> [UInt8]? {
        guard !receiveQueue.isEmpty else { return nil }

        let maximum = min(Int(inputSize), Length.maximumNTB)
        var chosen: [[UInt8]] = []
        var dataLength = 0
        var consumed = 0
        var dropped = 0
        while consumed < receiveQueue.count {
            let candidate = receiveQueue[consumed]
            let count = chosen.count + 1
            let total = Length.ntbHeader + Length.ndpHeader
                + Length.alignment * (count + 1)   // one entry per datagram, plus the terminator
                + dataLength + align4(candidate.count)
            if total > maximum {
                guard chosen.isEmpty else { break }
                consumed += 1
                dropped += 1
                continue
            }
            chosen.append(candidate)
            dataLength += align4(candidate.count)
            consumed += 1
        }
        receiveQueue.removeFirst(consumed)
        droppedFrameCount += dropped
        guard !chosen.isEmpty else { return nil }

        var bytes = Signature.nth16
        let ndpLength = Length.ndpHeader + Length.alignment * (chosen.count + 1)
        let blockLength = Length.ntbHeader + ndpLength + dataLength
        bytes.append(contentsOf: Self.littleEndian16(UInt16(Length.ntbHeader)))
        bytes.append(contentsOf: Self.littleEndian16(sequence))
        bytes.append(contentsOf: Self.littleEndian16(UInt16(blockLength)))
        bytes.append(contentsOf: Self.littleEndian16(UInt16(Length.ntbHeader)))
        sequence &+= 1

        bytes.append(contentsOf: Signature.ndp16)
        bytes.append(contentsOf: Self.littleEndian16(UInt16(ndpLength)))
        bytes.append(contentsOf: Self.littleEndian16(0))    // wNextNdpIndex

        var offset = Length.ntbHeader + ndpLength
        for frame in chosen {
            bytes.append(contentsOf: Self.littleEndian16(UInt16(offset)))
            bytes.append(contentsOf: Self.littleEndian16(UInt16(frame.count)))
            offset += align4(frame.count)
        }
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00])   // terminator

        for frame in chosen {
            bytes.append(contentsOf: frame)
            bytes.append(contentsOf: [UInt8](repeating: 0, count: align4(frame.count) - frame.count))
        }
        return bytes
    }

    // MARK: - Notifications

    /// A CDC notification header: bmRequestType 0xA1 (device-to-host, class,
    /// interface), the code, wValue, wIndex and the payload length.
    private static func notification(code: UInt8, value: UInt16, index: UInt16,
                                     payload: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [0xA1, code]
        bytes.append(contentsOf: Self.littleEndian16(value))
        bytes.append(contentsOf: Self.littleEndian16(index))
        bytes.append(contentsOf: Self.littleEndian16(UInt16(payload.count)))
        bytes.append(contentsOf: payload)
        return bytes
    }

    /// NETWORK_CONNECTION with wValue 1: the carrier is up (CDC 1.2 §6.3.1).
    private static func networkConnectionNotification(index: UInt16) -> [UInt8] {
        notification(code: NotificationCode.networkConnection, value: 1,
                     index: index, payload: [])
    }

    /// CONNECTION_SPEED_CHANGE: 1 Gbit/s downstream then upstream (§6.3.2).
    private static func connectionSpeedNotification(index: UInt16) -> [UInt8] {
        notification(code: NotificationCode.connectionSpeedChange, value: 0, index: index,
                     payload: Self.littleEndian32(linkSpeed) + Self.littleEndian32(linkSpeed))
    }

    // MARK: - Recovery and re-arm

    /// Port reset: alternate 0, no pending frames, notifications or partial NTB,
    /// filter and input size back to their power-on values.
    public func reset() {
        lock.lock()
        altSetting = 0
        notifications = []
        outBuffer = []
        receiveQueue = []
        sequence = 0
        inputSize = UInt32(Length.maximumNTB)
        filterValue = 0
        generation &+= 1
        lock.unlock()
    }

    public func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    /// Announce freshly queued guest-bound data. The controller installs one
    /// shared closure that re-polls the device; the announcement always leaves
    /// the caller's thread through `notificationExecutor`, because callers
    /// such as `endpointOut` run under the controller's lock and an inline
    /// call would re-enter `pollDevice` and deadlock.
    ///
    /// The generation is captured when the announcement is made and checked
    /// again when it runs, so an announcement that a reset overtook is dropped.
    private func announceDataReady() {
        lock.lock()
        let callback = dataReady
        let announced = generation
        lock.unlock()
        guard let callback else { return }
        notificationExecutor { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.generation
            self.lock.unlock()
            guard current == announced else { return }
            callback(self)
        }
    }

    // MARK: - Helpers

    private static func macString(_ address: [UInt8]) -> String {
        address.map { String($0, radix: 16, uppercase: true) }
            .map { $0.count == 1 ? "0" + $0 : $0 }
            .joined()
    }

    private func align4(_ value: Int) -> Int {
        (value + Length.alignment - 1) & ~(Length.alignment - 1)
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

    private static func littleEndian16(_ value: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }

    private static func littleEndian32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
    }

    private static func littleEndian16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { partial, index in
            partial | (UInt32(bytes[offset + index]) << (8 * UInt32(index)))
        }
    }
}
