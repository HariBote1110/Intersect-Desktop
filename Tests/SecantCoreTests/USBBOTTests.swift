import Foundation
import Testing

@testable import SecantCore

// MARK: - Fixtures

/// A scripted `BOTMedia`. Every `execute` pops the next canned result and
/// records the command block it was handed together with the host-to-device
/// data of an OUT phase.
private final class FakeMedia: BOTMedia, @unchecked Sendable {
    struct Invocation: Equatable {
        var command: [UInt8]
        var outData: [UInt8]
    }

    /// No sense at all: the shape of a command that completed successfully.
    static let good = BOTMediaResult.status(phase: BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0))

    /// The result returned once the script runs dry.
    var fallback: BOTMediaResult

    private var script: [BOTMediaResult]
    private(set) var invocations: [Invocation] = []

    init(_ script: [BOTMediaResult] = [], fallback: BOTMediaResult = FakeMedia.good) {
        self.script = script
        self.fallback = fallback
    }

    func execute(command: [UInt8], outData: [UInt8]) -> BOTMediaResult {
        invocations.append(Invocation(command: command, outData: outData))
        return script.isEmpty ? fallback : script.removeFirst()
    }

    func formatUnitData() -> [UInt8] { [] }

    var lastCommand: [UInt8]? { invocations.last?.command }
}

/// One decoded Command Status Wrapper (BOT 1.0 §6.3).
private struct StatusWrapper: Equatable {
    var signature: [UInt8]
    var tag: UInt32
    var residue: UInt32
    var status: UInt8
}

private let bulkOut: UInt8 = 0x01
private let bulkIn: UInt8 = 0x81
/// wIndex of the bulk OUT pipe in endpoint requests (BOT hosts use 0x02).
private let bulkOutIndex: UInt8 = 0x02

private let testUnitReady: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
private let requestSense: [UInt8] = [0x03, 0x00, 0x00, 0x00, 0x12, 0x00]
private let inquiry: [UInt8] = [0x12, 0x00, 0x00, 0x00, 0x24, 0x00]

private let illegalRequest = BOTStatusInfo(senseKey: 0x05, asc: 0x20, ascq: 0x00)

/// A command block wrapper (BOT 1.0 §6.2), 31 bytes.
private func commandBlockWrapper(tag: UInt32 = 0x1122_3344,
                                 transferLength: UInt32,
                                 directionIn: Bool,
                                 lun: UInt8 = 0,
                                 command: [UInt8],
                                 cbLength: UInt8? = nil,
                                 signature: [UInt8] = [0x55, 0x53, 0x42, 0x43]) -> [UInt8] {
    var bytes = signature
    bytes.append(contentsOf: littleEndian(tag))
    bytes.append(contentsOf: littleEndian(transferLength))
    bytes.append(directionIn ? 0x80 : 0x00)
    bytes.append(lun)
    bytes.append(cbLength ?? UInt8(command.count))
    var block = command
    if block.count < 16 {
        block.append(contentsOf: [UInt8](repeating: 0, count: 16 - block.count))
    }
    bytes.append(contentsOf: block.prefix(16))
    return bytes
}

private func littleEndian(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}

private func readLittleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { partial, index in
        partial | (UInt32(bytes[offset + index]) << (8 * UInt32(index)))
    }
}

/// Decode an IN result as a CSW; nil when it is not exactly 13 bytes.
private func statusWrapper(_ result: USBInResult) -> StatusWrapper? {
    guard case .data(let bytes) = result, bytes.count == 13 else { return nil }
    return StatusWrapper(signature: Array(bytes[0..<4]),
                         tag: readLittleEndian32(bytes, at: 4),
                         residue: readLittleEndian32(bytes, at: 8),
                         status: bytes[12])
}

/// The eight-byte setup packet of a class request to interface 0.
private func classSetup(request: UInt8, directionIn: Bool, length: UInt16,
                        value: UInt16 = 0, index: UInt16 = 0) -> USBSetup {
    USBSetup(requestType: directionIn ? 0xA1 : 0x21,
             request: request,
             value: value,
             index: index,
             length: length)
}

/// The eight-byte setup packet of a standard request to an interface.
private func interfaceSetup(request: UInt8, directionIn: Bool, value: UInt16 = 0,
                            index: UInt16 = 0, length: UInt16 = 0) -> USBSetup {
    USBSetup(requestType: directionIn ? 0x81 : 0x01,
             request: request,
             value: value,
             index: index,
             length: length)
}

/// Require a CSW of exactly thirteen bytes.
private func requireStatusWrapper(_ result: USBInResult,
                                  sourceLocation: SourceLocation = #_sourceLocation) throws -> StatusWrapper {
    let decoded = statusWrapper(result)
    return try #require(decoded, "expected a 13-byte CSW, got \(result)", sourceLocation: sourceLocation)
}

/// The eight-byte setup packet of a standard request to an endpoint.
private func endpointSetup(request: UInt8, directionIn: Bool, value: UInt16 = 0,
                           index: UInt8) -> USBSetup {
    USBSetup(requestType: directionIn ? 0x82 : 0x02,
             request: request,
             value: value,
             index: UInt16(index),
             length: directionIn ? 2 : 0)
}

/// Send CLEAR_FEATURE(ENDPOINT_HALT) for one bulk endpoint and return the answer.
private func clearHalt(_ device: USBMassStorageBOT, index: UInt8) -> USBControlResponse {
    device.controlTransfer(setup: endpointSetup(request: 0x01, directionIn: false, index: index),
                           dataOut: [],
                           dataInCapacity: 0)
}

/// Require the 64 KiB payload used by the "one data stage" tests.
private func bulkPayload(_ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: $0) }
}

/// Records the data-ready announcements of one device together with the thread
/// that made them.
private final class DataReadyRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var pairs: [(device: USBDevice, thread: Thread)] = []

    var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return pairs.count
    }

    var senders: [USBDevice] {
        condition.lock()
        defer { condition.unlock() }
        return pairs.map(\.device)
    }

    var threads: [Thread] {
        condition.lock()
        defer { condition.unlock() }
        return pairs.map(\.thread)
    }

    func record(_ device: USBDevice) {
        condition.lock()
        pairs.append((device, Thread.current))
        condition.broadcast()
        condition.unlock()
    }

    /// Waits until `target` announcements have arrived (or the timeout expires)
    /// and reports whether they did.
    func waitForCount(_ target: Int, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while pairs.count < target {
            if !condition.wait(until: deadline) { return pairs.count >= target }
        }
        return true
    }
}

// MARK: - Descriptors

@Suite("USB BOT descriptors")
struct USBBOTDescriptorTests {
    @Test("The device descriptor identifies a bus-powered mass-storage device")
    func deviceDescriptor() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.speed == .highSpeed)
        #expect(device.deviceDescriptor == [
            0x12, 0x01,             // bLength, DEVICE
            0x00, 0x02,             // bcdUSB 2.00
            0x00, 0x00, 0x00,       // class, subclass, protocol: interface level
            0x40,                   // EP0 max packet size 64
            0x48, 0x58,             // idVendor 0x5848
            0x04, 0x00,             // idProduct 0x0004
            0x00, 0x01,             // bcdDevice 1.00
            0x01, 0x02, 0x00,       // manufacturer, product, no serial
            0x01                    // one configuration
        ])
        #expect(device.deviceDescriptor.count == 18)
    }

    @Test("The configuration bundle declares one interface with two bulk endpoints")
    func configurationDescriptor() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let bundle = device.configurationDescriptor(0)

        #expect(bundle == [
            0x09, 0x02, 0x20, 0x00, 0x01, 0x01, 0x00, 0x80, 0x32,
            0x09, 0x04, 0x00, 0x00, 0x02, 0x08, 0x06, 0x50, 0x00,
            0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00,
            0x07, 0x05, 0x81, 0x02, 0x00, 0x02, 0x00
        ])
        #expect(bundle?.count == 32)
        #expect(device.configurationDescriptor(1) == nil)
    }

    @Test("The interface uses class 08, subclass 06, protocol 50")
    func interfaceClass() throws {
        let device = USBMassStorageBOT(media: FakeMedia())
        let bundle = try #require(device.configurationDescriptor(0))
        let interface = Array(bundle[9..<18])

        #expect(interface[0] == 0x09)
        #expect(interface[1] == 0x04)
        #expect(interface[4] == 0x02)   // two endpoints
        #expect(interface[5] == 0x08)   // mass storage
        #expect(interface[6] == 0x06)   // SCSI transparent command set
        #expect(interface[7] == 0x50)   // bulk-only transport
    }

    @Test("Both bulk endpoints carry 512-byte packets")
    func endpoints() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let endpoints = device.dataEndpoints

        #expect(endpoints.count == 2)
        #expect(endpoints[0].address == bulkOut)
        #expect(endpoints[0].transferType == 2)
        #expect(endpoints[0].maxPacketSize == 512)
        #expect(endpoints[1].address == bulkIn)
        #expect(endpoints[1].transferType == 2)
        #expect(endpoints[1].maxPacketSize == 512)
    }

    @Test("String descriptors answer for language 0x0409 and only the used indices")
    func stringDescriptors() throws {
        let device = USBMassStorageBOT(media: FakeMedia())

        let language = try #require(device.stringDescriptor(0, language: 0x0409))
        #expect(language == [0x04, 0x03, 0x09, 0x04])

        let manufacturer = try #require(device.stringDescriptor(1, language: 0x0409))
        #expect(manufacturer[0] == UInt8(manufacturer.count))
        #expect(manufacturer[1] == 0x03)

        #expect(device.stringDescriptor(7, language: 0x0409) == nil)
        #expect(device.stringDescriptor(1, language: 0x0407) == nil)
    }

    @Test("The LANGID list answers for any wIndex; the text strings still need 0x0409")
    func languageIdentifierList() throws {
        let device = USBMassStorageBOT(media: FakeMedia())

        // Index 0 is the list of supported LANGIDs, which does not depend on a
        // LANGID: a host may (and Linux does) ask with wIndex = 0 before it
        // knows the list (USB 2.0 §9.6.7). Stalling it costs a retry and a
        // "string descriptor 0 read error" in the guest log.
        for language: UInt16 in [0x0000, 0x0407, 0x0409, 0x0411] {
            let list = try #require(device.stringDescriptor(0, language: language))
            #expect(list == [0x04, 0x03, 0x09, 0x04])
        }

        // The text descriptors are US English only.
        let product = try #require(device.stringDescriptor(2, language: 0x0409))
        #expect(product[0] == UInt8(2 + "Intersect USB CD-ROM".utf16.count * 2))
        #expect(product[1] == 0x03)
        #expect(device.stringDescriptor(2, language: 0x0407) == nil)
    }
}

// MARK: - Class requests

@Suite("USB BOT class requests")
struct USBBOTClassRequestTests {
    @Test("Get Max LUN reports a single LUN")
    func getMaxLUN() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.maxLUN == 0)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 1),
                                       dataOut: [],
                                       dataInCapacity: 1) == .dataIn([0x00]))
    }

    @Test("Mass Storage Reset is accepted without data")
    func massStorageReset() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0),
                                       dataOut: [],
                                       dataInCapacity: 0) == .none)
    }

    @Test("An unknown class request stalls the control pipe")
    func unknownClassRequest() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.controlTransfer(setup: classSetup(request: 0x42, directionIn: true, length: 1),
                                       dataOut: [],
                                       dataInCapacity: 1) == .stall)
    }

    @Test("A device-to-host Mass Storage Reset stalls the control pipe")
    func massStorageResetDirection() {
        let device = USBMassStorageBOT(media: FakeMedia())

        // 0xA1 is class, interface, device-to-host: the reset is host-to-device.
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: true, length: 0),
                                       dataOut: [],
                                       dataInCapacity: 0) == .stall)
        // 0x81 (standard, interface, IN) is not the class reset either.
        #expect(device.controlTransfer(setup: USBSetup(requestType: 0x81, request: 0xFF,
                                                       value: 0, index: 0, length: 0),
                                       dataOut: [],
                                       dataInCapacity: 0) == .stall)
    }

    @Test("Mass Storage Reset checks wValue, wIndex and wLength")
    func massStorageResetArguments() {
        let device = USBMassStorageBOT(media: FakeMedia())

        // BOT 1.0 §3.1: wValue 0, wIndex the interface, no data stage.
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0,
                                                          value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0,
                                                          value: 1, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .stall)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0,
                                                          value: 0, index: 1),
                                       dataOut: [], dataInCapacity: 0) == .stall)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 1,
                                                          value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .stall)
    }

    @Test("Get Max LUN checks wValue, wIndex and wLength")
    func getMaxLUNArguments() {
        let device = USBMassStorageBOT(media: FakeMedia())

        // BOT 1.0 §3.2: wValue 0, wIndex the interface, one byte of data.
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 1,
                                                          value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 1) == .dataIn([0x00]))
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 1,
                                                          value: 1, index: 0),
                                       dataOut: [], dataInCapacity: 1) == .stall)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 1,
                                                          value: 0, index: 1),
                                       dataOut: [], dataInCapacity: 1) == .stall)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 0,
                                                          value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 1) == .stall)
        #expect(device.controlTransfer(setup: classSetup(request: 0xFE, directionIn: true, length: 2,
                                                          value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 2) == .stall)
    }

    @Test("SET_INTERFACE to alternate 0 of interface 0 is accepted")
    func setInterface() {
        let device = USBMassStorageBOT(media: FakeMedia())

        // Windows USBSTOR sends SET_INTERFACE(0, 0) during device start.
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0B, directionIn: false,
                                                              value: 0, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        // A non-zero alternate setting does not exist.
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0B, directionIn: false,
                                                              value: 1, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .stall)
        // Neither does another interface.
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0B, directionIn: false,
                                                              value: 0, index: 1),
                                       dataOut: [], dataInCapacity: 0) == .stall)
    }

    @Test("GET_INTERFACE reports alternate setting 0")
    func getInterface() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let setup = interfaceSetup(request: 0x0A, directionIn: true, value: 0, index: 0, length: 1)

        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 1) == .dataIn([0x00]))
    }

    @Test("GET_DESCRIPTOR over the control pipe mirrors the descriptor properties")
    func getDescriptorControlTransfer() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let setup = USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, index: 0, length: 18)

        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 18)
                == .dataIn(device.deviceDescriptor))
    }

    @Test("DEVICE_QUALIFIER describes a high-speed-only device")
    func deviceQualifier() {
        let device = USBMassStorageBOT(media: FakeMedia())
        // wValue high byte 6 = DEVICE_QUALIFIER, requested with a length of 10.
        let setup = USBSetup(requestType: 0x80, request: 0x06, value: 0x0600, index: 0, length: 10)

        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 10) == .dataIn([
            0x0A, 0x06,             // bLength, DEVICE_QUALIFIER
            0x00, 0x02,             // bcdUSB 2.00
            0x00, 0x00, 0x00,       // class information at the interface level
            0x40,                   // bMaxPacketSize0 at the other speed
            0x01,                   // bNumConfigurations
            0x00                    // bReserved
        ]))
        // A shorter wLength truncates the answer.
        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 4)
                == .dataIn([0x0A, 0x06, 0x00, 0x02]))
    }

    @Test("An endpoint GET_STATUS reports its halt bit, CLEAR_FEATURE resets it")
    func endpointGetStatus() {
        let media = FakeMedia([.dataIn([])])
        let device = USBMassStorageBOT(media: media)

        // A data-IN command that produced no data halts the IN endpoint.
        let cbw = commandBlockWrapper(transferLength: 4, directionIn: true, command: [0x12])
        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x00, 0x00]))

        #expect(clearHalt(device, index: bulkIn) == .none)
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x00, 0x00]))
    }

    @Test("SET_FEATURE halts an endpoint, CLEAR_FEATURE releases only that one")
    func endpointSetAndClearFeature() throws {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.controlTransfer(setup: endpointSetup(request: 0x03, directionIn: false,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 0) == .none)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .stalled)
        // The IN endpoint is untouched.
        #expect(device.endpointIn(address: bulkIn) == .noData)

        #expect(clearHalt(device, index: bulkOutIndex) == .none)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .accepted)
        #expect((try requireStatusWrapper(device.endpointIn(address: bulkIn))).status == 0)
    }

    @Test("An endpoint request for another index or selector stalls")
    func endpointRequestGuards() {
        let device = USBMassStorageBOT(media: FakeMedia())

        // Only the two bulk endpoints are named 0x81 and 0x02.
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: 0x82),
                                       dataOut: [], dataInCapacity: 2) == .stall)
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: 0x01),
                                       dataOut: [], dataInCapacity: 2) == .stall)
        // wValue other than ENDPOINT_HALT is not supported.
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x01, directionIn: false,
                                                            value: 1, index: bulkIn),
                                       dataOut: [], dataInCapacity: 0) == .stall)
        // SET_FEATURE with a data stage is a host error.
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x03, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .stall)
    }
}

// MARK: - CBW framing

@Suite("USB BOT command block wrappers")
struct USBBOTCommandBlockTests {
    @Test("A valid CBW reaches the media and its CSW echoes the tag")
    func validCBW() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0xDEAD_BEEF, transferLength: 0, directionIn: false,
                                      command: testUnitReady)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(media.lastCommand == testUnitReady)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.signature == [0x55, 0x53, 0x42, 0x53])
        #expect(csw.tag == 0xDEAD_BEEF)
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
    }

    @Test("The CBW carries exactly the CB length of command bytes")
    func commandByteCount() {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        // CB length 6: the trailing ten bytes of the block are padding.
        let long: [UInt8] = [0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00]
        let cbw = commandBlockWrapper(transferLength: 0, directionIn: true, command: long, cbLength: 6)

        _ = device.endpointOut(address: bulkOut, data: cbw)
        #expect(media.lastCommand == Array(long.prefix(6)))
    }

    @Test("An IN poll before any CBW answers noData")
    func noDataBeforeCBW() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("A bad signature stalls both bulk endpoints until Mass Storage Reset")
    func badSignature() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let cbw = commandBlockWrapper(transferLength: 0, directionIn: false,
                                      command: testUnitReady,
                                      signature: [0x55, 0x53, 0x42, 0x00])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .stalled)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .stalled)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        // Only the class reset brings the pipe back.
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .accepted)
    }

    @Test("A CBW shorter than 31 bytes stalls both bulk endpoints")
    func shortCBW() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let full = commandBlockWrapper(transferLength: 0, directionIn: false, command: testUnitReady)
        let truncated = Array(full.prefix(30))

        #expect(device.endpointOut(address: bulkOut, data: truncated) == .stalled)
        #expect(device.endpointIn(address: bulkIn) == .stalled)
        #expect(device.endpointOut(address: bulkOut, data: [0x00]) == .stalled)
    }

    @Test("A CBW for a LUN other than zero stalls both bulk endpoints")
    func invalidLUN() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let cbw = commandBlockWrapper(transferLength: 0, directionIn: false, lun: 1, command: testUnitReady)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .stalled)
        #expect(device.endpointIn(address: bulkIn) == .stalled)
    }

    @Test("A CB length outside 1...16 stalls both bulk endpoints")
    func invalidCBLength() {
        for length: UInt8 in [0, 17] {
            let device = USBMassStorageBOT(media: FakeMedia())
            let cbw = commandBlockWrapper(transferLength: 0, directionIn: false,
                                          command: testUnitReady, cbLength: length)

            #expect(device.endpointOut(address: bulkOut, data: cbw) == .stalled)
            #expect(device.endpointIn(address: bulkIn) == .stalled)
        }
    }

    @Test("A zero-length OUT packet is not treated as a CBW")
    func zeroLengthOut() {
        let device = USBMassStorageBOT(media: FakeMedia())

        #expect(device.endpointOut(address: bulkOut, data: []) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }
}

// MARK: - Data IN phase

@Suite("USB BOT data IN phase")
struct USBBOTDataInTests {
    @Test("A short data phase leaves the difference in the residue")
    func shortData() throws {
        let media = FakeMedia([.dataIn([0x12, 0x00, 0x00, 0x00, 0x05, 0x80, 0x00, 0x00, 0x1F, 0x00])])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 7, transferLength: 36, directionIn: true, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data([0x12, 0x00, 0x00, 0x00, 0x05, 0x80, 0x00, 0x00, 0x1F, 0x00]))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 7)
        #expect(csw.residue == 26)
        #expect(csw.status == 0)
    }

    @Test("An exact data phase reports a zero residue")
    func exactData() throws {
        let payload = [UInt8](repeating: 0xA5, count: 512)
        let media = FakeMedia([.dataIn(payload)])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(transferLength: 512, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data(payload))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
    }

    @Test("Data longer than the CBW transfer length is truncated, with no residue")
    func longData() throws {
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x5A, count: 64))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(transferLength: 32, directionIn: true, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data([UInt8](repeating: 0x5A, count: 32)))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
    }

    @Test("A residue counts the device side bytes only, not the host TD size")
    func deviceSideResidue() throws {
        // The CBW asks for 1024 bytes and the media returns only 300: the missing
        // 724 bytes are the residue. The number is fixed when the CBW is handled,
        // before any host read exists, so it cannot depend on how much of the
        // payload the host later consumes.
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x11, count: 300))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x3200, transferLength: 1024, directionIn: true,
                                      command: inquiry)

        _ = device.endpointOut(address: bulkOut, data: cbw)
        #expect(device.endpointIn(address: bulkIn) == .data([UInt8](repeating: 0x11, count: 300)))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x3200)
        #expect(csw.residue == 724)
        #expect(csw.status == 0)
    }

    @Test("A payload larger than one packet is handed back in one endpointIn call")
    func wholePayloadInOneStage() throws {
        // Linux may put a 64 KiB READ in a single TRB, so the device must not
        // stop at the 512-byte packet size: the xHCI side cuts the answered
        // bytes into TRB-sized pieces itself.
        let payload = (0..<1200).map { UInt8(truncatingIfNeeded: $0) }
        let media = FakeMedia([.dataIn(payload)])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(transferLength: 1200, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)

        #expect(device.endpointIn(address: bulkIn) == .data(payload))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
        // The CSW is handed out once and the pipe then waits for a CBW.
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("A 64 KiB READ leaves the data stage in one endpointIn call, then the CSW")
    func sixtyFourKiBDataStage() throws {
        let payload = bulkPayload(65536)
        let media = FakeMedia([.dataIn(payload)])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x1200, transferLength: 65536, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 0x80, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data(payload))

        // The CSW is a separate IN call of thirteen bytes, never mixed into the
        // data stage.
        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x1200)
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
    }

    @Test("The CSW is not visible before the data stage")
    func cswOnlyAfterData() {
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x01, count: 1024))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(transferLength: 1024, directionIn: true, command: inquiry)

        _ = device.endpointOut(address: bulkOut, data: cbw)
        // The first poll returns data, never the status wrapper.
        guard case .data(let first) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected the first data packet")
            return
        }
        #expect(first.count == 1024)
        #expect(statusWrapper(.data(first)) == nil)
    }

    @Test("Less data than the host expects is a short packet, then a CSW residue")
    func shortDataThenStatus() throws {
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x33, count: 2048))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x1100, transferLength: 4096, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 2, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data([UInt8](repeating: 0x33, count: 2048)))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x1100)
        #expect(csw.residue == 2048)
        #expect(csw.status == 0)
    }

    @Test("No data at all halts the IN endpoint, then the CSW after CLEAR_FEATURE")
    func noDataHaltsInThenStatus() throws {
        // The media reports GOOD without data although the CBW promised data IN.
        let media = FakeMedia([.status(phase: BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x3000, transferLength: 36, directionIn: true, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .stalled)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        #expect(clearHalt(device, index: bulkIn) == .none)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x3000)
        #expect(csw.residue == 36)
        // GOOD means "passed" with a full residue, not a phase error.
        #expect(csw.status == 0)

        // The next command runs normally.
        let tur = commandBlockWrapper(tag: 0x3001, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: tur) == .accepted)
        #expect((try requireStatusWrapper(device.endpointIn(address: bulkIn))).status == 0)
    }

    @Test("An empty dataIn payload halts the IN endpoint like a bare status")
    func emptyDataInHaltsIn() throws {
        let media = FakeMedia([.dataIn([])])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x3100, transferLength: 512, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 0, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        #expect(clearHalt(device, index: bulkIn) == .none)
        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.residue == 512)
        #expect(csw.status == 0)
    }
}

// MARK: - CSW status values

@Suite("USB BOT status wrappers")
struct USBBOTStatusTests {
    @Test("A media CHECK CONDITION halts the IN endpoint, then a CSW of status 1")
    func checkCondition() throws {
        var senseData = [UInt8](repeating: 0x00, count: 18)
        senseData[0] = 0x70
        senseData[2] = 0x05
        senseData[7] = 0x0A
        senseData[12] = 0x20
        let media = FakeMedia([.status(phase: illegalRequest), .dataIn(senseData)])
        let device = USBMassStorageBOT(media: media)

        // READ(10) of four blocks fails without sending any data: the host sees
        // a halted bulk IN endpoint first (BOT §5.4.1, "stall IN then CSW").
        let read = commandBlockWrapper(tag: 0x1000, transferLength: 8192, directionIn: true,
                                       command: [0x28, 0, 0, 0, 0, 0, 0, 0, 4, 0])
        #expect(device.endpointOut(address: bulkOut, data: read) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        // Reset recovery: the host clears the IN halt, then reads the CSW.
        #expect(clearHalt(device, index: bulkIn) == .none)

        let failed = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(failed.tag == 0x1000)
        #expect(failed.status == 1)
        #expect(failed.residue == 8192)

        // The host recovers by reading the sense data.
        let senseCBW = commandBlockWrapper(tag: 0x1001, transferLength: 18, directionIn: true,
                                           command: requestSense)
        #expect(device.endpointOut(address: bulkOut, data: senseCBW) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data(senseData))

        let good = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(good.tag == 0x1001)
        #expect(good.status == 0)
        #expect(good.residue == 0)
    }

    @Test("A CBW whose direction contradicts the command is a phase error")
    func phaseError() throws {
        // The CBW announces 16 bytes OUT but INQUIRY replies with data IN.
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x42, count: 36))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x2000, transferLength: 16, directionIn: false, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointOut(address: bulkOut, data: [UInt8](repeating: 0xEE, count: 16)) == .accepted)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x2000)
        #expect(csw.status == 2)
        #expect(csw.residue == 16)

        // Both endpoints stay halted until a reset.
        #expect(device.endpointOut(address: bulkOut, data: [0x00]) == .stalled)
        #expect(device.endpointIn(address: bulkIn) == .stalled)
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))

        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        #expect(device.endpointIn(address: bulkIn) == .noData)

        let tur = commandBlockWrapper(tag: 0x2001, transferLength: 0, directionIn: false, command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: tur) == .accepted)
        let recovered = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(recovered.status == 0)
    }

    @Test("A transfer length above 16 MiB is a phase error without touching the media")
    func transferLengthCap() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x2100, transferLength: 0x0100_0001, directionIn: true,
                                      command: [0x28, 0, 0, 0, 0, 0, 0, 0, 0, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(media.invocations.isEmpty)

        // The IN endpoint is halted until CLEAR_FEATURE, then the CSW appears.
        #expect(device.endpointIn(address: bulkIn) == .stalled)
        #expect(clearHalt(device, index: bulkIn) == .none)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x2100)
        #expect(csw.status == 2)
        #expect(csw.residue == 0x0100_0001)
        #expect(media.invocations.isEmpty)
    }

    @Test("The transfer length cap also applies to an OUT data phase")
    func transferLengthCapOut() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x2200, transferLength: 0x0100_0001, directionIn: false,
                                      command: [0x2A])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        // No buffer is reserved for the announced length and no packet is taken.
        #expect(device.endpointOut(address: bulkOut, data: [0x01, 0x02]) == .stalled)
        #expect(media.invocations.isEmpty)

        // Both endpoints halt, and each GET_STATUS reports its own latch, so the
        // host can clear the pipe that returned the stall (USB 2.0 §9.4.5).
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))

        // Clearing the IN halt releases the CSW: an abandoned OUT latch does not
        // withhold the status stage.
        #expect(clearHalt(device, index: bulkIn) == .none)
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x2200)
        #expect(csw.status == 2)
        #expect(csw.residue == 0x0100_0001)
        #expect(media.invocations.isEmpty)
    }

    @Test("A data-IN CBW answered with no data halts IN, then reports status 0")
    func phaseErrorWithoutData() throws {
        // The CBW promises data IN but the media reports GOOD with no data: the
        // IN endpoint halts, and after the halt is cleared the CSW carries the
        // whole length as residue with the media's status.
        let media = FakeMedia([.status(phase: BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x3000, transferLength: 36, directionIn: true, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .stalled)

        #expect(clearHalt(device, index: bulkIn) == .none)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.status == 0)
        #expect(csw.residue == 36)
    }

    @Test("A zero-length IN CBW answered with data is a phase error that halts both pipes")
    func zeroLengthInWithData() throws {
        // dCBWDataTransferLength 0 with the direction bit IN (Hn = 0x80) leaves no
        // room for a data stage, so a media payload is a phase error (BOT §6.7).
        // The CSW is still delivered first; both latches then halt the pipes.
        let media = FakeMedia([.dataIn([UInt8](repeating: 0x42, count: 36))])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x3300, transferLength: 0, directionIn: true, command: inquiry)

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x3300)
        #expect(csw.status == 2)
        #expect(csw.residue == 0)
        // The payload the media produced is never handed to the host.
        #expect(device.endpointIn(address: bulkIn) == .stalled)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .stalled)
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkIn),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))
        #expect(device.controlTransfer(setup: endpointSetup(request: 0x00, directionIn: true,
                                                            index: bulkOutIndex),
                                       dataOut: [], dataInCapacity: 2) == .dataIn([0x01, 0x00]))
    }
}

// MARK: - Data OUT phase

@Suite("USB BOT data OUT phase")
struct USBBOTDataOutTests {
    @Test("Host-to-device data is collected and handed to the media")
    func dataOutIsCollected() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let payload = (0..<2048).map { UInt8(truncatingIfNeeded: $0) }
        let cbw = commandBlockWrapper(tag: 0x4000, transferLength: 2048, directionIn: false,
                                      command: [0x2A, 0, 0, 0, 0, 0, 0, 0, 1, 0])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        // 512-byte packets accumulate until the announced length is complete.
        for start in stride(from: 0, to: 2048, by: 512) {
            #expect(device.endpointOut(address: bulkOut,
                                       data: Array(payload[start..<(start + 512)])) == .accepted)
        }
        #expect(media.invocations.count == 1)
        #expect(media.invocations[0].outData == payload)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x4000)
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
    }

    @Test("A data-OUT phase follows the media's CHECK CONDITION")
    func dataOutWithCheckCondition() throws {
        let media = FakeMedia([.status(phase: illegalRequest)])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x4001, transferLength: 16, directionIn: false, command: [0x2A])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointOut(address: bulkOut, data: [UInt8](repeating: 0x77, count: 16)) == .accepted)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.status == 1)
        // The medium did not take the data, so the whole length is the residue.
        #expect(csw.residue == 16)
    }

    @Test("A successful data-OUT phase keeps a zero residue")
    func dataOutWithGoodStatus() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 0x4002, transferLength: 512, directionIn: false,
                                      command: [0x2A])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(device.endpointOut(address: bulkOut,
                                   data: [UInt8](repeating: 0x77, count: 512)) == .accepted)

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.status == 0)
        #expect(csw.residue == 0)
    }

    @Test("An IN poll during an OUT data phase keeps the TD pending")
    func pollDuringOutPhase() {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(transferLength: 512, directionIn: false, command: [0x2A])

        _ = device.endpointOut(address: bulkOut, data: cbw)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }
}

// MARK: - Recovery

@Suite("USB BOT recovery")
struct USBBOTRecoveryTests {
    @Test("A data-ready callback is announced off the transfer thread, never inline")
    func dataReadyCallback() throws {
        let device = USBMassStorageBOT(media: FakeMedia())
        let recorder = DataReadyRecorder()
        device.setDataReady { sender in recorder.record(sender) }
        defer { device.setDataReady(nil) }

        #expect(recorder.count == 0)

        let cbw = commandBlockWrapper(tag: 0x6000, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)

        // The CSW is now waiting for the host, so the controller must be told
        // to poll. The call happens asynchronously: `endpointOut` runs under the
        // controller's own lock, and calling back inline would deadlock there.
        #expect(recorder.waitForCount(1))
        #expect(recorder.senders.first === device)
        #expect(recorder.threads.first !== Thread.current)

        // Reading the CSW leaves nothing pending, so no further announcement is
        // made for it.
        #expect(try requireStatusWrapper(device.endpointIn(address: bulkIn)).tag == 0x6000)
        #expect(recorder.waitForCount(2, timeout: 0.3) == false)
    }

    @Test("A cleared data-ready callback announces nothing")
    func dataReadyCallbackCleared() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let recorder = DataReadyRecorder()
        device.setDataReady { sender in recorder.record(sender) }
        device.setDataReady(nil)

        let cbw = commandBlockWrapper(tag: 0x6100, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(recorder.waitForCount(1, timeout: 0.3) == false)
    }

    /// Collects the announcements a substituted `notificationExecutor` was
    /// handed, so a test decides when the controller would be polled.
    private final class DeferredExecutor: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [@Sendable () -> Void] = []

        var pending: Int {
            lock.lock()
            defer { lock.unlock() }
            return bodies.count
        }

        func enqueue(_ body: @escaping @Sendable () -> Void) {
            lock.lock()
            bodies.append(body)
            lock.unlock()
        }

        /// Runs every body queued so far, in the order it was queued.
        func runAll() {
            lock.lock()
            let queued = bodies
            bodies.removeAll()
            lock.unlock()
            for body in queued { body() }
        }
    }

    @Test("The installed executor decides when the controller is polled")
    func executorDefersThePoll() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let executor = DeferredExecutor()
        let recorder = DataReadyRecorder()
        device.notificationExecutor = { body in executor.enqueue(body) }
        device.setDataReady { sender in recorder.record(sender) }
        defer { device.setDataReady(nil) }

        let cbw = commandBlockWrapper(tag: 0x6200, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)

        // The CSW is waiting, but the substituted executor has not been run, so
        // the poll (the data-ready callback) has not happened yet.
        #expect(executor.pending == 1)
        #expect(recorder.count == 0)

        executor.runAll()
        #expect(recorder.count == 1)
        #expect(recorder.senders.first === device)
        #expect(executor.pending == 0)
    }

    @Test("An announcement queued before a reset never reaches the controller")
    func announcementAcrossResetIsDropped() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let executor = DeferredExecutor()
        let recorder = DataReadyRecorder()
        device.notificationExecutor = { body in executor.enqueue(body) }
        device.setDataReady { sender in recorder.record(sender) }
        defer { device.setDataReady(nil) }

        let cbw = commandBlockWrapper(tag: 0x6300, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        #expect(executor.pending == 1)

        // The port is reset while the announcement is still queued: the CSW it
        // was announcing is gone, so the poll it would cause is stale.
        device.reset()

        executor.runAll()
        #expect(recorder.count == 0)
        #expect(device.endpointIn(address: bulkIn) == .noData)

        // A new announcement after the reset is delivered again.
        let fresh = commandBlockWrapper(tag: 0x6301, transferLength: 0, directionIn: false,
                                        command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: fresh) == .accepted)
        executor.runAll()
        #expect(recorder.count == 1)
    }

    @Test("A fresh CBW is accepted right after the CSW is read")
    func nextCBWAfterCSW() throws {
        let media = FakeMedia([.dataIn([0x01, 0x02]), .dataIn([0x03, 0x04])])
        let device = USBMassStorageBOT(media: media)

        let first = commandBlockWrapper(tag: 1, transferLength: 2, directionIn: true, command: [0x12])
        #expect(device.endpointOut(address: bulkOut, data: first) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data([0x01, 0x02]))
        let firstCSW = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(firstCSW.tag == 1)

        let second = commandBlockWrapper(tag: 2, transferLength: 2, directionIn: true, command: [0x12])
        #expect(device.endpointOut(address: bulkOut, data: second) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data([0x03, 0x04]))
        let secondCSW = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(secondCSW.tag == 2)
        #expect(secondCSW.status == 0)
    }

    @Test("A port reset returns the state machine to waiting for a CBW")
    func resetClearsState() throws {
        let media = FakeMedia([.dataIn([0xAA, 0xBB, 0xCC])])
        let device = USBMassStorageBOT(media: media)
        let cbw = commandBlockWrapper(tag: 9, transferLength: 3, directionIn: true, command: [0x12])

        #expect(device.endpointOut(address: bulkOut, data: cbw) == .accepted)
        device.reset()

        #expect(device.endpointIn(address: bulkIn) == .noData)
        let fresh = commandBlockWrapper(tag: 10, transferLength: 0, directionIn: false, command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: fresh) == .accepted)
        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 10)
    }

    @Test("A port reset also clears a stalled state")
    func resetClearsStall() {
        let device = USBMassStorageBOT(media: FakeMedia())
        let bad = commandBlockWrapper(transferLength: 0, directionIn: false, command: testUnitReady,
                                      signature: [0x00, 0x00, 0x00, 0x00])
        #expect(device.endpointOut(address: bulkOut, data: bad) == .stalled)

        device.reset()

        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(device.endpointOut(address: bulkOut,
                                   data: commandBlockWrapper(transferLength: 0, directionIn: false,
                                                             command: testUnitReady)) == .accepted)
    }

    @Test("Mass Storage Reset during a data IN stage discards it and the next CBW runs")
    func massStorageResetDuringDataIn() throws {
        let stale = [UInt8](repeating: 0x99, count: 2048)
        let fresh = [UInt8](repeating: 0x0F, count: 8)
        let media = FakeMedia([.dataIn(stale), .dataIn(fresh)])
        let device = USBMassStorageBOT(media: media)

        let first = commandBlockWrapper(tag: 0x5000, transferLength: 2048, directionIn: true,
                                        command: [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0])
        #expect(device.endpointOut(address: bulkOut, data: first) == .accepted)

        // The host aborts the transfer and sends Mass Storage Reset mid-phase.
        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        // Neither the abandoned payload nor its CSW survives the reset.
        #expect(device.endpointIn(address: bulkIn) == .noData)

        let second = commandBlockWrapper(tag: 0x5001, transferLength: 8, directionIn: true,
                                         command: inquiry)
        #expect(device.endpointOut(address: bulkOut, data: second) == .accepted)
        #expect(device.endpointIn(address: bulkIn) == .data(fresh))

        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x5001)
        #expect(csw.residue == 0)
        #expect(csw.status == 0)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("Mass Storage Reset during a data OUT stage discards the collected bytes")
    func massStorageResetDuringDataOut() throws {
        let media = FakeMedia()
        let device = USBMassStorageBOT(media: media)

        let write = commandBlockWrapper(tag: 0x5100, transferLength: 1024, directionIn: false,
                                        command: [0x2A])
        #expect(device.endpointOut(address: bulkOut, data: write) == .accepted)
        #expect(device.endpointOut(address: bulkOut,
                                   data: [UInt8](repeating: 0xAB, count: 512)) == .accepted)

        #expect(device.controlTransfer(setup: classSetup(request: 0xFF, directionIn: false, length: 0),
                                       dataOut: [], dataInCapacity: 0) == .none)
        #expect(device.endpointIn(address: bulkIn) == .noData)
        // The partial OUT phase never reaches the media.
        #expect(media.invocations.isEmpty)

        let tur = commandBlockWrapper(tag: 0x5101, transferLength: 0, directionIn: false,
                                      command: testUnitReady)
        #expect(device.endpointOut(address: bulkOut, data: tur) == .accepted)
        let csw = try requireStatusWrapper(device.endpointIn(address: bulkIn))
        #expect(csw.tag == 0x5101)
        #expect(csw.status == 0)
    }
}
