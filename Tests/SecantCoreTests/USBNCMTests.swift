import Foundation
import Testing

@testable import SecantCore

// MARK: - Fixtures

private let hostMAC: [UInt8] = [0x02, 0x00, 0x5A, 0x4E, 0x43, 0x4D]
private let guestMAC: [UInt8] = [0x02, 0x00, 0x5A, 0x4E, 0x43, 0x4E]

/// Interrupt notification endpoint (communication interface).
private let notificationIn: UInt8 = 0x81
/// Bulk endpoints of the data interface, alternate setting 1.
private let bulkIn: UInt8 = 0x82
private let bulkOut: UInt8 = 0x01
/// Packet size the controller hands to `endpointOut` / `endpointIn`.
private let packet = 512

private let requestGetNtbParameters: UInt8 = 0x80
private let requestGetNtbFormat: UInt8 = 0x83
private let requestSetNtbFormat: UInt8 = 0x84
private let requestGetNtbInputSize: UInt8 = 0x85
private let requestSetNtbInputSize: UInt8 = 0x86
private let requestGetMaxDatagramSize: UInt8 = 0x87
private let requestSetMaxDatagramSize: UInt8 = 0x88
private let requestSetEthernetPacketFilter: UInt8 = 0x43

private let ntbInMaxSize = 16_384

private func device() -> USBNCMDevice {
    USBNCMDevice(guestMACAddress: guestMAC, hostMACAddress: hostMAC)
}

/// The eight-byte setup packet of a class request to an interface.
private func classSetup(request: UInt8, directionIn: Bool, length: UInt16,
                        value: UInt16 = 0, index: UInt16 = 0) -> USBSetup {
    USBSetup(requestType: directionIn ? 0xA1 : 0x21,
             request: request,
             value: value,
             index: index,
             length: length)
}

/// The eight-byte setup packet of a standard interface request.
private func interfaceSetup(request: UInt8, directionIn: Bool, value: UInt16 = 0,
                            index: UInt16 = 0, length: UInt16 = 0) -> USBSetup {
    USBSetup(requestType: directionIn ? 0x81 : 0x01,
             request: request,
             value: value,
             index: index,
             length: length)
}

/// Send a class request and return the answer.
private func classRequest(_ device: USBNCMDevice, request: UInt8, directionIn: Bool,
                          length: UInt16, value: UInt16 = 0, index: UInt16 = 0,
                          dataOut: [UInt8] = []) -> USBControlResponse {
    device.controlTransfer(setup: classSetup(request: request, directionIn: directionIn,
                                             length: length, value: value, index: index),
                           dataOut: dataOut,
                           dataInCapacity: Int(length))
}

/// Select one alternate setting of the data interface (number 1).
private func setDataInterface(_ device: USBNCMDevice, alternate: UInt16) -> USBControlResponse {
    device.controlTransfer(setup: interfaceSetup(request: 0x0B, directionIn: false,
                                                 value: alternate, index: 1),
                           dataOut: [], dataInCapacity: 0)
}

/// Enable data transfers and drain the two connection notifications, leaving
/// the notification pipe empty.
private func activate(_ device: USBNCMDevice) {
    _ = setDataInterface(device, alternate: 1)
    while case .data = device.endpointIn(address: notificationIn) {}
}

// MARK: - NTB16 helpers

private func littleEndian(_ value: UInt16) -> [UInt8] {
    [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
}

private func littleEndian(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}

private func readLittleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { partial, index in
        partial | (UInt32(bytes[offset + index]) << (8 * UInt32(index)))
    }
}

private func readLittleEndian16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
}

private func align4(_ value: Int) -> Int {
    (value + 3) & ~3
}

/// Build a 16-bit NTB around the given frames. Everything a host may get wrong
/// is a parameter so the rejection tests can corrupt one field at a time.
private func makeNTB16(frames: [[UInt8]],
                       sequence: UInt16 = 0,
                       signature: [UInt8] = [0x4E, 0x43, 0x4D, 0x48],
                       blockLength: UInt16? = nil,
                       ndpIndex: UInt16? = nil,
                       ndpSignature: [UInt8] = [0x4E, 0x43, 0x4D, 0x30],
                       ndpLength: UInt16? = nil,
                       nextNdpIndex: UInt16 = 0) -> [UInt8] {
    let ndpLengthValue = ndpLength ?? UInt16(12 + 4 * frames.count)
    let start = 12 + Int(ndpLengthValue)
    var body: [UInt8] = []
    var entries: [UInt8] = []
    for frame in frames {
        entries.append(contentsOf: littleEndian(UInt16(start + body.count)))
        entries.append(contentsOf: littleEndian(UInt16(frame.count)))
        body.append(contentsOf: frame)
        body.append(contentsOf: [UInt8](repeating: 0, count: align4(frame.count) - frame.count))
    }
    entries.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

    var bytes = signature
    bytes.append(contentsOf: littleEndian(UInt16(12)))                 // wHeaderLength
    bytes.append(contentsOf: littleEndian(sequence))
    bytes.append(contentsOf: littleEndian(blockLength ?? UInt16(start + body.count)))
    bytes.append(contentsOf: littleEndian(ndpIndex ?? 12))
    bytes.append(contentsOf: ndpSignature)
    bytes.append(contentsOf: littleEndian(ndpLengthValue))
    bytes.append(contentsOf: littleEndian(nextNdpIndex))
    bytes.append(contentsOf: entries)
    // An NDP that claims more room than its entries use is padded so the
    // datagrams still start where the entries say they do.
    let implied = 12 + Int(ndpLengthValue)
    if bytes.count < implied {
        bytes.append(contentsOf: [UInt8](repeating: 0, count: implied - bytes.count))
    }
    bytes.append(contentsOf: body)
    return bytes
}

/// Split a host transfer the way the xHCI controller does: 512-byte packets,
/// plus a zero-length packet when the transfer ends on a packet boundary.
private func hostPackets(_ bytes: [UInt8]) -> [[UInt8]] {
    var packets: [[UInt8]] = []
    var offset = 0
    while offset < bytes.count {
        let end = min(offset + packet, bytes.count)
        packets.append(Array(bytes[offset..<end]))
        offset = end
    }
    if bytes.count % packet == 0 {
        packets.append([])
    }
    return packets
}

@discardableResult
private func feed(_ device: USBNCMDevice, _ bytes: [UInt8]) -> USBOutResult {
    var result = USBOutResult.accepted
    for chunk in hostPackets(bytes) {
        result = device.endpointOut(address: bulkOut, data: chunk)
    }
    return result
}

private struct DecodedNTB {
    var sequence: UInt16
    var blockLength: Int
    var frames: [[UInt8]]
}

/// Decode an NTB16 the device produced; nil when it is not a well-formed NCM
/// buffer at all.
private func decodeNTB(_ bytes: [UInt8]) -> DecodedNTB? {
    guard bytes.count >= 12,
          Array(bytes[0..<4]) == [0x4E, 0x43, 0x4D, 0x48],
          readLittleEndian16(bytes, at: 4) == 12 else { return nil }
    let blockLength = Int(readLittleEndian16(bytes, at: 8))
    let ndpIndex = Int(readLittleEndian16(bytes, at: 10))
    guard blockLength <= bytes.count, ndpIndex % 4 == 0,
          ndpIndex + 12 <= blockLength,
          Array(bytes[ndpIndex..<(ndpIndex + 4)]) == [0x4E, 0x43, 0x4D, 0x30]
    else { return nil }
    let ndpLength = Int(readLittleEndian16(bytes, at: ndpIndex + 4))
    guard ndpIndex + ndpLength <= blockLength else { return nil }

    var frames: [[UInt8]] = []
    var entry = ndpIndex + 8
    while entry + 4 <= ndpIndex + ndpLength {
        let index = Int(readLittleEndian16(bytes, at: entry))
        let length = Int(readLittleEndian16(bytes, at: entry + 2))
        if index == 0 { break }
        guard index + length <= blockLength else { return nil }
        frames.append(Array(bytes[index..<(index + length)]))
        entry += 4
    }
    return DecodedNTB(sequence: readLittleEndian16(bytes, at: 6),
                      blockLength: blockLength,
                      frames: frames)
}

/// One QUEUED notification header, decoded far enough for the assertions.
private struct Notification {
    var code: UInt8
    var value: UInt16
    var index: UInt16
    var payload: [UInt8]
}

private func notification(_ result: USBInResult) -> Notification? {
    guard case .data(let bytes) = result, bytes.count >= 8 else { return nil }
    return Notification(code: bytes[1],
                        value: readLittleEndian16(bytes, at: 2),
                        index: readLittleEndian16(bytes, at: 4),
                        payload: Array(bytes[8...]))
}

/// A frame of `count` bytes whose first bytes identify it.
private func frame(_ marker: UInt8, count: Int = 60) -> [UInt8] {
    var bytes = [UInt8](repeating: 0xAB, count: count)
    bytes[0] = 0x02
    bytes[1] = 0x00
    bytes[2] = marker
    return bytes
}

// MARK: - Descriptors

@Suite("USB NCM descriptors")
struct USBNCMDescriptorTests {
    @Test("The device descriptor identifies a high-speed CDC device")
    func deviceDescriptor() {
        let device = device()

        #expect(device.speed == .highSpeed)
        #expect(device.deviceDescriptor == [
            0x12, 0x01,             // bLength, DEVICE
            0x00, 0x02,             // bcdUSB 2.00
            0xEF, 0x02, 0x01,       // Miscellaneous, Common Class, IAD
            0x40,                   // EP0 max packet size 64
            0x09, 0x12,             // idVendor 0x1209 (pid.codes development VID)
            0x01, 0x00,             // idProduct 0x0001
            0x00, 0x01,             // bcdDevice 1.00
            0x01, 0x02, 0x00,       // manufacturer, product, no serial
            0x01                    // one configuration
        ])
        #expect(device.deviceDescriptor.count == 18)
    }

    @Test("The configuration bundle declares both interfaces and every functional descriptor")
    func configurationDescriptor() {
        let device = device()
        let bundle = device.configurationDescriptor(0)

        #expect(bundle == [
            0x09, 0x02, 0x5E, 0x00, // CONFIGURATION, wTotalLength 94
            0x02,                   // two interfaces
            0x01,                   // bConfigurationValue
            0x00,                   // iConfiguration
            0x80,                   // bus powered
            0x32,                   // 100 mA
            // Interface association: interfaces 0 and 1 are one CDC-NCM function,
            // which is what makes Windows load usbccgp and match usbncm.inf.
            0x08, 0x0B, 0x00, 0x02, 0x02, 0x0D, 0x00, 0x00,
            0x09, 0x04, 0x00, 0x00, 0x01, 0x02, 0x0D, 0x00, 0x00, // comm, alt 0
            0x05, 0x24, 0x00, 0x10, 0x01,                         // CDC header 1.10
            0x05, 0x24, 0x06, 0x00, 0x01,                         // union 0 -> 1
            0x0D, 0x24, 0x0F, 0x03, 0x00, 0x00, 0x00, 0x00,       // ethernet networking
            0xEA, 0x05,                                           // wMaxSegmentSize 1514
            0x00, 0x00, 0x00,                                     // no filters
            0x06, 0x24, 0x1A, 0x00, 0x01, 0x00,                   // NCM 1.00
            0x07, 0x05, 0x81, 0x03, 0x10, 0x00, 0x08,             // interrupt IN 16
            0x09, 0x04, 0x01, 0x00, 0x00, 0x0A, 0x00, 0x01, 0x00, // data, alt 0, NTB protocol
            0x09, 0x04, 0x01, 0x01, 0x02, 0x0A, 0x00, 0x01, 0x00, // data, alt 1, NTB protocol
            0x07, 0x05, 0x82, 0x02, 0x00, 0x02, 0x00,             // bulk IN 512
            0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00              // bulk OUT 512
        ])
        #expect(bundle?.count == 94)
        #expect(device.configurationDescriptor(1) == nil)
    }

    @Test("The interface association descriptor groups interfaces 0 and 1 as NCM")
    func interfaceAssociation() throws {
        let bundle = try #require(device().configurationDescriptor(0))
        let association = Array(bundle[9..<17])

        #expect(association == [0x08, 0x0B, 0x00, 0x02, 0x02, 0x0D, 0x00, 0x00])
        #expect(association[2] == 0x00)   // bFirstInterface
        #expect(association[3] == 0x02)   // bInterfaceCount
        #expect(association[4] == 0x02)   // bFunctionClass: communications
        #expect(association[5] == 0x0D)   // bFunctionSubClass: NCM
        #expect(association[6] == 0x00)   // bFunctionProtocol
        #expect(association[7] == 0x00)   // iFunction
    }

    @Test("Every descriptor length adds up to the configuration total")
    func descriptorChain() throws {
        let bundle = try #require(device().configurationDescriptor(0))
        #expect(readLittleEndian16(bundle, at: 2) == UInt16(bundle.count))

        var offset = 0
        while offset < bundle.count {
            let length = Int(bundle[offset])
            #expect(length >= 2, "descriptor at \(offset) has length \(length)")
            offset += length
        }
        #expect(offset == bundle.count)
    }

    @Test("The communication interface uses class 02, subclass 0D, protocol 00")
    func communicationInterface() throws {
        let bundle = try #require(device().configurationDescriptor(0))
        let interface = Array(bundle[17..<26])

        #expect(interface[1] == 0x04)
        #expect(interface[2] == 0x00)   // interface number 0
        #expect(interface[3] == 0x00)   // alternate 0
        #expect(interface[4] == 0x01)   // one endpoint
        #expect(interface[5] == 0x02)   // communications class
        #expect(interface[6] == 0x0D)   // network control model subclass
        #expect(interface[7] == 0x00)
    }

    @Test("The functional descriptors carry NCM 1.0 values")
    func functionalDescriptors() throws {
        let bundle = try #require(device().configurationDescriptor(0))

        let header = Array(bundle[26..<31])
        #expect(header == [0x05, 0x24, 0x00, 0x10, 0x01])

        let union = Array(bundle[31..<36])
        #expect(union == [0x05, 0x24, 0x06, 0x00, 0x01])

        let ethernet = Array(bundle[36..<49])
        #expect(ethernet[0] == 0x0D)
        #expect(ethernet[2] == 0x0F)
        #expect(readLittleEndian16(ethernet, at: 8) == 1514)
        #expect(ethernet[1] == 0x24)

        let ncm = Array(bundle[49..<55])
        #expect(ncm == [0x06, 0x24, 0x1A, 0x00, 0x01, 0x00])
    }

    @Test("The data interface offers alternate 0 without endpoints and alternate 1 with the bulk pair")
    func dataInterface() throws {
        let bundle = try #require(device().configurationDescriptor(0))
        let alt0 = Array(bundle[62..<71])
        let alt1 = Array(bundle[71..<80])
        let bulkInDescriptor = Array(bundle[80..<87])
        let bulkOutDescriptor = Array(bundle[87..<94])

        // bInterfaceProtocol 01h: the NTB data interface of NCM 1.0.
        #expect(alt0 == [0x09, 0x04, 0x01, 0x00, 0x00, 0x0A, 0x00, 0x01, 0x00])
        #expect(alt1 == [0x09, 0x04, 0x01, 0x01, 0x02, 0x0A, 0x00, 0x01, 0x00])
        #expect(bulkInDescriptor == [0x07, 0x05, 0x82, 0x02, 0x00, 0x02, 0x00])
        #expect(bulkOutDescriptor == [0x07, 0x05, 0x01, 0x02, 0x00, 0x02, 0x00])
    }

    @Test("The data endpoints cover the notification and both bulk pipes")
    func dataEndpoints() {
        let device = device()
        let endpoints = device.dataEndpoints

        #expect(endpoints.count == 3)
        #expect(endpoints[0].address == notificationIn)
        #expect(endpoints[0].transferType == 3)
        #expect(endpoints[0].maxPacketSize == 16)
        #expect(endpoints[0].interval == 8)
        #expect(endpoints[1].address == bulkIn)
        #expect(endpoints[1].transferType == 2)
        #expect(endpoints[1].maxPacketSize == 512)
        #expect(endpoints[2].address == bulkOut)
        #expect(endpoints[2].transferType == 2)
        #expect(endpoints[2].maxPacketSize == 512)
    }

    @Test("The device qualifier describes the same interface association at the other speed")
    func deviceQualifier() {
        let setup = USBSetup(requestType: 0x80, request: 0x06, value: 0x0600,
                             index: 0, length: 10)
        guard case .dataIn(let bytes) = device().controlTransfer(setup: setup,
                                                                 dataOut: [],
                                                                 dataInCapacity: 10) else {
            Issue.record("expected a device qualifier")
            return
        }
        #expect(bytes == [
            0x0A, 0x06,             // bLength, DEVICE_QUALIFIER
            0x00, 0x02,             // bcdUSB 2.00
            0xEF, 0x02, 0x01,       // the same Miscellaneous / Common Class / IAD
            0x40,                   // bMaxPacketSize0 64
            0x01,                   // bNumConfigurations
            0x00                    // bReserved
        ])
    }

    @Test("The manufacturer and product strings identify Intersect Ethernet")
    func identityStrings() throws {
        let device = device()
        let manufacturer = try #require(device.stringDescriptor(1, language: 0x0409))
        let product = try #require(device.stringDescriptor(2, language: 0x0409))

        let manufacturerText = String(decoding: stride(from: 2, to: manufacturer.count, by: 2).map {
            UInt8(manufacturer[$0])
        }, as: UTF8.self)
        let productText = String(decoding: stride(from: 2, to: product.count, by: 2).map {
            UInt8(product[$0])
        }, as: UTF8.self)

        #expect(manufacturerText == "Intersect")
        #expect(productText == "Intersect Ethernet")
    }

    @Test("The MAC address string is twelve upper-case hex digits of the guest's own MAC")
    func macString() throws {
        let device = device()
        let descriptor = try #require(device.stringDescriptor(3, language: 0x0409))

        #expect(descriptor[0] == UInt8(descriptor.count))
        #expect(descriptor[1] == 0x03)
        let text = String(decoding: stride(from: 2, to: descriptor.count, by: 2).map {
            UInt8(descriptor[$0])
        }, as: UTF8.self)
        // iMACAddress is the address of the device itself: the guest's NIC must
        // not take on the host-side peer's address.
        #expect(text == "02005A4E434E")

        #expect(device.stringDescriptor(0, language: 0x0409) == [0x04, 0x03, 0x09, 0x04])
        #expect(device.stringDescriptor(3, language: 0x0411) == nil)
        #expect(device.stringDescriptor(9, language: 0x0409) == nil)
    }

    @Test("GET_DESCRIPTOR(STRING 0) answers the LANGID table, whatever the request's wIndex")
    func languageTableOnTheWire() {
        let device = device()
        // USB 2.0 §9.6.7: string index 0 names no language, so the request's
        // wIndex is 0, and the device must answer with its LANGID table. A
        // device that answers only for a supported LANGID stalls here, and
        // Windows' UsbNcm then never reads the iMACAddress string.
        let answer = device.controlTransfer(
            setup: USBSetup(requestType: 0x80, request: 0x06, value: 0x0300, index: 0, length: 255),
            dataOut: [],
            dataInCapacity: 255)
        #expect(answer == .dataIn([0x04, 0x03, 0x09, 0x04]))
    }

    @Test("The device reports the MAC addresses it was built with")
    func macAddresses() {
        let device = device()
        #expect(device.guestMACAddress == guestMAC)
        #expect(device.hostMACAddress == hostMAC)
    }

    @Test("A device built without an address uses a locally administered guest MAC")
    func defaultGuestMACAddress() throws {
        let device = USBNCMDevice()
        let address = device.guestMACAddress

        #expect(address.count == 6)
        #expect(address[0] & 0x02 == 0x02)   // locally administered
        #expect(address[0] & 0x01 == 0x00)   // unicast
        #expect(address != device.hostMACAddress)

        // iMACAddress reports that same address, never the host-side peer's.
        let descriptor = try #require(device.stringDescriptor(3, language: 0x0409))
        let text = String(decoding: stride(from: 2, to: descriptor.count, by: 2).map {
            UInt8(descriptor[$0])
        }, as: UTF8.self)
        #expect(text == "02005A4E434E")
    }
}

// MARK: - Class requests

@Suite("USB NCM class requests")
struct USBNCMClassRequestTests {
    @Test("GET_NTB_PARAMETERS returns the 28-byte NTB16 parameter block")
    func getNtbParameters() throws {
        let device = device()
        guard case .dataIn(let bytes) = classRequest(device,
                                                   request: requestGetNtbParameters,
                                                   directionIn: true,
                                                   length: 28) else {
            Issue.record("expected a data stage")
            return
        }

        #expect(bytes.count == 28)
        #expect(readLittleEndian16(bytes, at: 0) == 28)
        #expect(readLittleEndian16(bytes, at: 2) == 1)              // NTB16 only
        #expect(readLittleEndian32(bytes, at: 4) == 16_384)         // dwNtbInMaxSize
        #expect(readLittleEndian16(bytes, at: 8) == 4)              // wNdpInDivisor
        #expect(readLittleEndian16(bytes, at: 10) == 0)             // wNdpInPayloadRemainder
        #expect(readLittleEndian16(bytes, at: 12) == 4)             // wNdpInAlignment
        #expect(readLittleEndian16(bytes, at: 14) == 0)             // wReserved
        #expect(readLittleEndian32(bytes, at: 16) == 16_384)        // dwNtbOutMaxSize
        #expect(readLittleEndian16(bytes, at: 20) == 4)             // wNdpOutDivisor
        #expect(readLittleEndian16(bytes, at: 22) == 0)             // wNdpOutPayloadRemainder
        #expect(readLittleEndian16(bytes, at: 24) == 4)             // wNdpOutAlignment
        #expect(readLittleEndian16(bytes, at: 26) == 0)             // wNtbOutMaxDatagrams
    }

    @Test("GET_NTB_INPUT_SIZE reports the current input size and SET_NTB_INPUT_SIZE stores it")
    func ntbInputSize() throws {
        let device = device()
        guard case .dataIn(let initial) = classRequest(device,
                                                      request: requestGetNtbInputSize,
                                                      directionIn: true,
                                                      length: 8) else {
            Issue.record("expected a data stage")
            return
        }
        #expect(initial.count == 8)
        #expect(readLittleEndian32(initial, at: 0) == 16_384)

        #expect(classRequest(device,
                             request: requestSetNtbInputSize,
                             directionIn: false,
                             length: 8,
                             dataOut: littleEndian(UInt32(4096)) + [0x00, 0x00, 0x00, 0x00]) == .none)

        guard case .dataIn(let updated) = classRequest(device,
                                                      request: requestGetNtbInputSize,
                                                      directionIn: true,
                                                      length: 8) else {
            Issue.record("expected a data stage")
            return
        }
        #expect(readLittleEndian32(updated, at: 0) == 4096)
        #expect(device.ntbInputSize == 4096)

        // Larger than the advertised maximum is a host error.
        #expect(classRequest(device,
                             request: requestSetNtbInputSize,
                             directionIn: false,
                             length: 8,
                             dataOut: littleEndian(UInt32(32_768)) + [0x00, 0x00, 0x00, 0x00]) == .stall)
        #expect(device.ntbInputSize == 4096)
    }

    @Test("GET_NTB_FORMAT reports NTB16 and SET_NTB_FORMAT refuses NTB32")
    func ntbFormat() throws {
        let device = device()
        guard case .dataIn(let format) = classRequest(device,
                                                     request: requestGetNtbFormat,
                                                     directionIn: true,
                                                     length: 2) else {
            Issue.record("expected a data stage")
            return
        }
        #expect(format == [0x00, 0x00])

        #expect(classRequest(device,
                             request: requestSetNtbFormat,
                             directionIn: false,
                             length: 0,
                             value: 0) == .none)
        #expect(classRequest(device,
                             request: requestSetNtbFormat,
                             directionIn: false,
                             length: 0,
                             value: 1) == .stall)

        guard case .dataIn(let unchanged) = classRequest(device,
                                                        request: requestGetNtbFormat,
                                                        directionIn: true,
                                                        length: 2) else {
            Issue.record("expected a data stage")
            return
        }
        #expect(unchanged == [0x00, 0x00])
    }

    @Test("SET_ETHERNET_PACKET_FILTER is accepted and remembered")
    func packetFilter() {
        let device = device()
        #expect(device.packetFilter == 0)

        #expect(classRequest(device,
                             request: requestSetEthernetPacketFilter,
                             directionIn: false,
                             length: 0,
                             value: 0x000C) == .none)
        #expect(device.packetFilter == 0x000C)

        #expect(classRequest(device,
                             request: requestSetEthernetPacketFilter,
                             directionIn: false,
                             length: 0,
                             value: 0x0000) == .none)
        #expect(device.packetFilter == 0)
    }

    @Test("The datagram-size requests stall because the device advertises no capabilities")
    func maxDatagramSize() {
        let device = device()
        #expect(classRequest(device,
                             request: requestGetMaxDatagramSize,
                             directionIn: true,
                             length: 2) == .stall)
        #expect(classRequest(device,
                             request: requestSetMaxDatagramSize,
                             directionIn: false,
                             length: 0,
                             value: 1514) == .stall)
    }

    @Test("An unknown class request stalls the control pipe")
    func unknownClassRequest() {
        let device = device()
        #expect(classRequest(device,
                             request: 0x99,
                             directionIn: true,
                             length: 4) == .stall)
    }
}

// MARK: - Notifications

@Suite("USB NCM notifications")
struct USBNCMNotificationTests {
    @Test("Enabling the data interface queues NETWORK_CONNECTION then CONNECTION_SPEED_CHANGE")
    func connectionNotifications() throws {
        let device = device()
        #expect(setDataInterface(device, alternate: 1) == .none)

        let connected = try #require(notification(device.endpointIn(address: notificationIn)))
        #expect(connected.code == 0x00)
        #expect(connected.value == 1)
        #expect(connected.index == 0)
        #expect(connected.payload.isEmpty)

        let speed = try #require(notification(device.endpointIn(address: notificationIn)))
        #expect(speed.code == 0x2A)
        #expect(speed.value == 0)
        #expect(speed.index == 0)
        #expect(speed.payload.count == 8)
        #expect(readLittleEndian32(speed.payload, at: 0) == 1_000_000_000)
        #expect(readLittleEndian32(speed.payload, at: 4) == 1_000_000_000)

        #expect(device.endpointIn(address: notificationIn) == .noData)
        #expect(device.isDataInterfaceActive)
    }

    @Test("No notifications are queued while alternate 0 is selected")
    func noNotificationsBeforeAltOne() {
        let device = device()
        #expect(device.endpointIn(address: notificationIn) == .noData)
        #expect(!device.isDataInterfaceActive)

        _ = setDataInterface(device, alternate: 1)
        _ = setDataInterface(device, alternate: 0)
        #expect(device.endpointIn(address: notificationIn) == .noData)
    }

    @Test("Switching back to alternate 0 clears the queued notifications")
    func altZeroClearsNotifications() {
        let device = device()
        _ = setDataInterface(device, alternate: 1)
        #expect(device.endpointIn(address: notificationIn) != .noData)
        _ = setDataInterface(device, alternate: 0)
        #expect(device.endpointIn(address: notificationIn) == .noData)
    }

    @Test("GET_INTERFACE reports the selected alternate setting of the data interface")
    func getInterface() {
        let device = device()
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0A, directionIn: true, index: 1),
                                       dataOut: [], dataInCapacity: 1) == .dataIn([0]))
        _ = setDataInterface(device, alternate: 1)
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0A, directionIn: true, index: 1),
                                       dataOut: [], dataInCapacity: 1) == .dataIn([1]))
    }

    @Test("Only the two alternate settings of interface 1 exist")
    func invalidInterfaceRequests() {
        let device = device()
        #expect(setDataInterface(device, alternate: 2) == .stall)
        #expect(device.controlTransfer(setup: interfaceSetup(request: 0x0B, directionIn: false,
                                                             value: 1, index: 0),
                                       dataOut: [], dataInCapacity: 0) == .stall)
    }
}

// MARK: - Guest to host

@Suite("USB NCM bulk OUT")
struct USBNCMBulkOutTests {
    @Test("One datagram in one NTB reaches the host")
    func singleFrame() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let payload = frame(0x11)
        #expect(feed(device, makeNTB16(frames: [payload])) == .accepted)

        #expect(received == [payload])
        #expect(device.droppedNTBs == 0)
    }

    @Test("An NTB carrying several datagrams delivers them in order")
    func multipleFrames() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let frames = [frame(0x21), frame(0x22, count: 1514), frame(0x23, count: 14)]
        #expect(feed(device, makeNTB16(frames: frames)) == .accepted)

        #expect(received == frames)
    }

    @Test("A multi-packet NTB is reassembled before it is parsed")
    func chunkedTransfer() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let frames = [frame(0x31, count: 1500), frame(0x32, count: 1500)]
        let ntb = makeNTB16(frames: frames)
        #expect(ntb.count > packet)
        #expect(feed(device, ntb) == .accepted)

        #expect(received == frames)
        #expect(device.droppedNTBs == 0)
    }

    @Test("An NTB that ends exactly on a packet boundary is completed by the zero-length packet")
    func zeroLengthPacket() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let frames = [frame(0x41, count: 500), frame(0x42, count: 492)]
        let ntb = makeNTB16(frames: frames)
        #expect(ntb.count == 1024)
        #expect(hostPackets(ntb).last?.isEmpty == true)

        for chunk in hostPackets(ntb) {
            #expect(device.endpointOut(address: bulkOut, data: chunk) == .accepted)
        }
        #expect(received == frames)
    }

    @Test("A 517-byte transfer in one call is split at wBlockLength, not at 512 bytes")
    func unalignedSingleDelivery() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        // The block is 516 bytes (486-byte datagram); the host rounds the
        // transfer up to 517, and the controller hands it over in one piece.
        let payload = frame(0x43, count: 486)
        let ntb = makeNTB16(frames: [payload]) + [0x00]
        #expect(ntb.count == 517)

        #expect(device.endpointOut(address: bulkOut, data: ntb) == .accepted)
        #expect(received == [payload])
        #expect(device.droppedNTBs == 0)

        // Nothing of the padding may leak into the next block.
        let next = frame(0x49)
        #expect(device.endpointOut(address: bulkOut, data: makeNTB16(frames: [next])) == .accepted)
        #expect(received == [payload, next])
    }

    @Test("An 8 KiB NTB delivered as two 4 KiB transfers is reassembled")
    func wholeNtbInTwoTransfers() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let frames = [frame(0x44, count: 4080), frame(0x45, count: 4080)]
        let ntb = makeNTB16(frames: frames)
        #expect(ntb.count == 8192)

        // Neither half is a full packet multiple, and neither reaches
        // dwNtbOutMaxSize, so only the block length can complete the block.
        #expect(device.endpointOut(address: bulkOut, data: Array(ntb[0..<4096])) == .accepted)
        #expect(received.isEmpty)
        #expect(device.endpointOut(address: bulkOut, data: Array(ntb[4096..<8192])) == .accepted)
        #expect(received == frames)
        #expect(device.droppedNTBs == 0)
    }

    @Test("An NTH16 split across two transfers is joined before the length is read")
    func splitHeader() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let payload = frame(0x46, count: 100)
        let ntb = makeNTB16(frames: [payload])

        #expect(device.endpointOut(address: bulkOut, data: Array(ntb[0..<6])) == .accepted)
        #expect(received.isEmpty)
        #expect(device.endpointOut(address: bulkOut, data: Array(ntb[6...])) == .accepted)
        #expect(received == [payload])
        #expect(device.droppedNTBs == 0)
    }

    @Test("A transfer of exactly wBlockLength leaves nothing behind for the next NTB")
    func exactBlockLength() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        // A 512-byte block delivered as one 512-byte TRB must complete on the
        // block length itself, not wait for a short packet that never comes.
        let payload = frame(0x4A, count: 482)
        let ntb = makeNTB16(frames: [payload])
        #expect(ntb.count == 512)

        #expect(device.endpointOut(address: bulkOut, data: ntb) == .accepted)
        #expect(received == [payload])
        #expect(device.droppedNTBs == 0)

        let next = frame(0x4B)
        #expect(device.endpointOut(address: bulkOut, data: makeNTB16(frames: [next])) == .accepted)
        #expect(received == [payload, next])
    }

    @Test("An impossible wBlockLength discards what was buffered instead of wedging the pipe")
    func impossibleBlockLength() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        // Shorter than the NTH16 it claims to describe.
        #expect(device.endpointOut(address: bulkOut,
                                   data: makeNTB16(frames: [frame(0x4C)], blockLength: 11)) == .accepted)
        // Larger than dwNtbOutMaxSize: no such block can be waiting.
        #expect(device.endpointOut(address: bulkOut,
                                   data: makeNTB16(frames: [frame(0x4D)], blockLength: 20_000)) == .accepted)
        #expect(received.isEmpty)
        #expect(device.droppedNTBs == 2)

        // The pipe still parses the next well-formed block.
        let payload = frame(0x4E)
        #expect(device.endpointOut(address: bulkOut, data: makeNTB16(frames: [payload])) == .accepted)
        #expect(received == [payload])
    }

    @Test("Two NTBs in one transfer are delivered in order and leave nothing behind")
    func twoNtbsInOneTransfer() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let first = frame(0x47)
        let second = frame(0x48)
        let bytes = makeNTB16(frames: [first], sequence: 0)
            + makeNTB16(frames: [second], sequence: 1)

        #expect(device.endpointOut(address: bulkOut, data: bytes) == .accepted)
        #expect(received == [first, second])
        #expect(device.droppedNTBs == 0)
    }

    @Test("Two NTBs back to back with no padding both complete")
    func twoNtbsWithNoPadding() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let first = frame(0x4B, count: 484)
        let second = frame(0x4C, count: 484)
        let firstNTB = makeNTB16(frames: [first], sequence: 0)
        let secondNTB = makeNTB16(frames: [second], sequence: 1)
        #expect(firstNTB.count == 512)
        #expect(secondNTB.count == 512)

        // The first block ends on its own length; the remainder is a whole
        // second block, so it must be parsed rather than taken for padding.
        #expect(device.endpointOut(address: bulkOut, data: firstNTB + secondNTB) == .accepted)
        #expect(received == [first, second])
        #expect(device.droppedNTBs == 0)
    }

    @Test("Twelve or more bytes of junk after a block are dropped and the pipe resynchronises")
    func junkAfterBlock() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let first = frame(0x4D, count: 484)
        let ntb = makeNTB16(frames: [first])
        #expect(ntb.count == 512)

        // Sixteen bytes that cannot start an NTH16 follow the block: too many
        // to be a split signature, and not padding inside the block either.
        let junk: [UInt8] = (0..<16).map { UInt8(0x90 &+ $0) }
        #expect(device.endpointOut(address: bulkOut, data: ntb + junk) == .accepted)
        #expect(received == [first])
        #expect(device.droppedNTBs == 0)

        // The next block is parsed normally: the pipe did not wedge.
        let second = frame(0x4E)
        let next = makeNTB16(frames: [second], sequence: 1)
        #expect(device.endpointOut(address: bulkOut, data: next) == .accepted)
        #expect(received == [first, second])
        #expect(device.droppedNTBs == 0)
    }

    @Test("An NTB with a bad signature is dropped and counted")
    func badSignature() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        #expect(feed(device, makeNTB16(frames: [frame(0x51)],
                                       signature: [0x4E, 0x43, 0x4D, 0x58])) == .accepted)

        #expect(received.isEmpty)
        #expect(device.droppedNTBs == 1)
    }

    @Test("An NTB whose block length lies about the transfer is dropped")
    func badBlockLength() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        let tooLong = makeNTB16(frames: [frame(0x61)], blockLength: 1024)
        #expect(feed(device, tooLong) == .accepted)
        #expect(received.isEmpty)

        let tooShort = makeNTB16(frames: [frame(0x62)], blockLength: 20)
        #expect(feed(device, tooShort) == .accepted)
        #expect(received.isEmpty)

        #expect(device.droppedNTBs == 2)
    }

    @Test("An NDP outside the NTB or before the NTH16 is dropped")
    func badNdpPosition() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        // Not four-byte aligned.
        #expect(feed(device, makeNTB16(frames: [frame(0x71)], ndpIndex: 13)) == .accepted)
        // Inside the header.
        #expect(feed(device, makeNTB16(frames: [frame(0x72)], ndpIndex: 8)) == .accepted)
        // Past the block.
        #expect(feed(device, makeNTB16(frames: [frame(0x73)], ndpIndex: 2000)) == .accepted)

        #expect(received.isEmpty)
        #expect(device.droppedNTBs == 3)
    }

    @Test("A bad NDP signature or length is dropped")
    func badNdpHeader() {
        let device = device()
        activate(device)
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }

        #expect(feed(device, makeNTB16(frames: [frame(0x74)],
                                       ndpSignature: [0x4E, 0x43, 0x4D, 0x39])) == .accepted)
        // Not a multiple of four, as NCM 1.0 table 3-3 requires.
        #expect(feed(device, makeNTB16(frames: [frame(0x75)], ndpLength: 13)) == .accepted)

        #expect(received.isEmpty)
        #expect(device.droppedNTBs == 2)
    }
}

// MARK: - Host to guest

@Suite("USB NCM bulk IN")
struct USBNCMBulkInTests {
    @Test("An empty receive queue leaves the bulk IN transfer pending")
    func emptyQueue() {
        let device = device()
        activate(device)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("A received frame leaves as one NTB16 datagram")
    func singleFrame() throws {
        let device = device()
        activate(device)
        let payload = frame(0x81, count: 100)
        device.receive(frame: payload)

        guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        let decoded = try #require(decodeNTB(bytes))
        #expect(decoded.frames == [payload])
        #expect(decoded.blockLength == bytes.count)
        #expect(decoded.blockLength <= ntbInMaxSize)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("Several queued frames are packed into one NTB in order and on four-byte boundaries")
    func multipleFrames() throws {
        let device = device()
        activate(device)
        let frames = [frame(0x91, count: 61), frame(0x92, count: 62), frame(0x93, count: 63)]
        for item in frames {
            device.receive(frame: item)
        }

        guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        let decoded = try #require(decodeNTB(bytes))
        #expect(decoded.frames == frames)

        // Every datagram starts on a four-byte boundary.
        let ndpIndex = Int(readLittleEndian16(bytes, at: 10))
        let ndpLength = Int(readLittleEndian16(bytes, at: ndpIndex + 4))
        var entry = ndpIndex + 8
        var entryCount = 0
        while entry + 4 <= ndpIndex + ndpLength {
            let index = Int(readLittleEndian16(bytes, at: entry))
            if index == 0 { break }
            #expect(index % 4 == 0)
            entryCount += 1
            entry += 4
        }
        #expect(entryCount == frames.count)
    }

    @Test("The receive queue keeps the oldest 1024 frames (tail drop) and counts the discarded ones")
    func queueLimit() throws {
        let device = device()
        activate(device)
        for index in 0..<1324 {
            device.receive(frame: frame(UInt8(truncatingIfNeeded: index), count: 20))
        }
        #expect(device.droppedReceiveFrames == 300)

        var delivered: [[UInt8]] = []
        while case .data(let bytes) = device.endpointIn(address: bulkIn) {
            let decoded = try #require(decodeNTB(bytes))
            delivered.append(contentsOf: decoded.frames)
        }

        #expect(delivered.count == 1024)
        #expect(delivered.first == frame(0, count: 20))
        #expect(delivered.last == frame(UInt8(truncatingIfNeeded: 1023), count: 20))
    }

    @Test("Queueing a frame announces data-ready")
    func dataReadyCallback() {
        let device = device()
        let counter = NCMThreadRecorder()
        device.notificationExecutor = { body in announcementQueue.async(execute: body) }
        device.setDataReady { _ in counter.record() }
        device.receive(frame: frame(0xA1))
        // The announcement leaves the caller's thread, so it is awaited.
        #expect(counter.waitForCount(1))
        #expect(counter.count == 1)
    }

    @Test("A large batch is split so that no NTB exceeds dwNtbInMaxSize")
    func maximumNtbSize() throws {
        let device = device()
        activate(device)
        for index in 0..<64 {
            device.receive(frame: frame(UInt8(truncatingIfNeeded: index), count: 1514))
        }

        var delivered: [[UInt8]] = []
        while case .data(let bytes) = device.endpointIn(address: bulkIn) {
            #expect(bytes.count <= ntbInMaxSize)
            let decoded = try #require(decodeNTB(bytes))
            for item in decoded.frames {
                #expect(item.count == 1514)
            }
            delivered.append(contentsOf: decoded.frames)
        }
        #expect(delivered.count == 64)
    }

    @Test("SET_NTB_INPUT_SIZE limits the size of the next NTB")
    func inputSizeLimitsNtb() throws {
        let device = device()
        activate(device)
        #expect(classRequest(device,
                             request: requestSetNtbInputSize,
                             directionIn: false,
                             length: 8,
                             dataOut: littleEndian(UInt32(2048)) + [0x00, 0x00, 0x00, 0x00]) == .none)
        for index in 0..<8 {
            device.receive(frame: frame(UInt8(truncatingIfNeeded: index), count: 500))
        }

        var delivered: [[UInt8]] = []
        while case .data(let bytes) = device.endpointIn(address: bulkIn) {
            #expect(bytes.count <= 2048)
            let decoded = try #require(decodeNTB(bytes))
            delivered.append(contentsOf: decoded.frames)
        }
        #expect(delivered.count == 8)
    }

    @Test("The sequence number of successive NTBs increases and wraps in 16 bits")
    func sequenceNumbers() throws {
        let device = device()
        activate(device)
        device.receive(frame: frame(0xB1))
        guard case .data(let first) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        device.receive(frame: frame(0xB2))
        guard case .data(let second) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected a second NTB")
            return
        }
        let firstNTB = try #require(decodeNTB(first))
        let secondNTB = try #require(decodeNTB(second))
        #expect(firstNTB.sequence == 0)
        #expect(secondNTB.sequence == firstNTB.sequence &+ 1)
    }

    @Test("The sequence number wraps from 0xFFFF to zero")
    func sequenceNumberWrap() throws {
        let device = device()
        activate(device)

        // One small NTB per sequence number; the 65 536th must come back to
        // zero rather than trapping or skipping.
        var last: UInt16 = 0xFFFF
        for _ in 0..<65_536 {
            device.receive(frame: frame(0xB3, count: 20))
            guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
                Issue.record("expected an NTB")
                return
            }
            last = try #require(decodeNTB(bytes)).sequence
        }
        #expect(last == 0xFFFF)

        device.receive(frame: frame(0xB4, count: 20))
        guard case .data(let wrapped) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB after the wrap")
            return
        }
        #expect(try #require(decodeNTB(wrapped)).sequence == 0)
    }

    @Test("Selecting alternate 0 restarts the sequence number at zero")
    func sequenceReset() throws {
        let device = device()
        activate(device)
        device.receive(frame: frame(0xB5))
        _ = device.endpointIn(address: bulkIn)
        device.receive(frame: frame(0xB6))
        guard case .data(let second) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        #expect(try #require(decodeNTB(second)).sequence == 1)

        _ = setDataInterface(device, alternate: 0)
        _ = setDataInterface(device, alternate: 1)
        device.receive(frame: frame(0xB7))
        guard case .data(let restarted) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB after the reset")
            return
        }
        #expect(try #require(decodeNTB(restarted)).sequence == 0)
    }

    @Test("A frame larger than dwNtbInMaxSize is dropped and counted, not sent oversized")
    func oversizedFrameDropped() throws {
        let device = device()
        activate(device)
        #expect(classRequest(device,
                             request: requestSetNtbInputSize,
                             directionIn: false,
                             length: 8,
                             dataOut: littleEndian(UInt32(1024)) + [0x00, 0x00, 0x00, 0x00]) == .none)

        // 1514 bytes plus the headers cannot be framed in 1024, so the frame is
        // dropped: an oversized NTB would be discarded by the host anyway.
        let oversized = frame(0xB8, count: 1514)
        device.receive(frame: oversized)
        let fits = frame(0xB9, count: 20)
        device.receive(frame: fits)

        guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        #expect(bytes.count <= 1024)
        #expect(try #require(decodeNTB(bytes)).frames == [fits])
        #expect(device.droppedReceiveFrames == 1)
        #expect(device.endpointIn(address: bulkIn) == .noData)
    }

    @Test("Switching to alternate 1 two frames deep re-arms the queue without losing a frame")
    func alternateToggleRearmsQueue() throws {
        let device = device()
        let counter = NCMThreadRecorder()
        device.notificationExecutor = { body in announcementQueue.async(execute: body) }
        device.setDataReady { _ in counter.record() }

        device.receive(frame: frame(0xBA))
        _ = setDataInterface(device, alternate: 1)
        // Once on receive, once on the re-arm; both leave the caller's thread.
        #expect(counter.waitForCount(2))

        guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected the queued frame")
            return
        }
        #expect(try #require(decodeNTB(bytes)).frames == [frame(0xBA)])
    }

    @Test("Frames queued before leaving alternate 1 do not survive the round trip")
    func alternateToggleDropsQueuedFrames() throws {
        let device = device()
        activate(device)
        device.receive(frame: frame(0xBB))
        device.receive(frame: frame(0xBC))

        _ = setDataInterface(device, alternate: 0)
        _ = setDataInterface(device, alternate: 1)
        #expect(device.endpointIn(address: bulkIn) == .noData)

        device.receive(frame: frame(0xBD))
        guard case .data(let bytes) = device.endpointIn(address: bulkIn) else {
            Issue.record("expected an NTB")
            return
        }
        #expect(try #require(decodeNTB(bytes)).frames == [frame(0xBD)])
    }
}

// MARK: - Alternate setting gating

@Suite("USB NCM alternate setting gating")
struct USBNCMAlternateSettingTests {
    @Test("While alternate 0 is selected the bulk pipes carry no data")
    func altZeroBlocksData() {
        let device = device()
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }
        device.receive(frame: frame(0xC1))

        // A bulk OUT while the pipe is closed is a NAK, not a halt: the TD may
        // already be queued when the host toggles the alternate setting.
        #expect(device.endpointOut(address: bulkOut, data: makeNTB16(frames: [frame(0xC2)])) == .notReady)
        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(received.isEmpty)
    }

    @Test("After SET_INTERFACE(1, 1) both bulk pipes work and after SET_INTERFACE(1, 0) they stop")
    func altOneEnablesData() {
        let device = device()
        var received: [[UInt8]] = []
        device.onTransmit = { received.append($0) }
        _ = setDataInterface(device, alternate: 1)

        let payload = frame(0xD1)
        #expect(feed(device, makeNTB16(frames: [payload])) == .accepted)
        #expect(received == [payload])
        #expect(device.endpointIn(address: bulkIn) == .noData)

        _ = setDataInterface(device, alternate: 0)
        #expect(device.endpointOut(address: bulkOut, data: makeNTB16(frames: [frame(0xD2)])) == .notReady)
        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(received == [payload])
    }

    @Test("A port reset returns to alternate 0 and clears the queues")
    func reset() {
        let device = device()
        activate(device)
        device.receive(frame: frame(0xE1))
        device.reset()

        #expect(!device.isDataInterfaceActive)
        #expect(device.endpointIn(address: bulkIn) == .noData)
        #expect(device.endpointIn(address: notificationIn) == .noData)
        #expect(device.packetFilter == 0)
        #expect(device.ntbInputSize == UInt32(ntbInMaxSize))
    }
}

// MARK: - Data-ready announcements

/// Runs the announcements of the tests that wait for them. A queue of its own,
/// because blocking tests can exhaust the global pool in the same process.
private let announcementQueue = DispatchQueue(label: "vmm.tests.usb-ncm.announcements")

/// Records each data-ready announcement and the thread it ran on.
private final class NCMThreadRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var runThreads: [Thread] = []

    var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return runThreads.count
    }

    var threads: [Thread] {
        condition.lock()
        defer { condition.unlock() }
        return runThreads
    }

    func record() {
        condition.lock()
        runThreads.append(Thread.current)
        condition.broadcast()
        condition.unlock()
    }

    /// Waits until `target` announcements have run, or the timeout expires.
    func waitForCount(_ target: Int, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while runThreads.count < target {
            if !condition.wait(until: deadline) { break }
        }
        return runThreads.count >= target
    }
}

/// Queues the announcements a substituted `notificationExecutor` is handed, so
/// a test decides when they run.
private final class NCMDeferredExecutor: @unchecked Sendable {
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

@Suite("USB NCM data-ready announcements")
struct USBNCMAnnouncementTests {
    @Test("A queued frame's announcement leaves the caller's thread through the executor")
    func receiveAnnouncesOffThread() {
        let device = device()
        let recorder = NCMThreadRecorder()
        device.notificationExecutor = { body in announcementQueue.async(execute: body) }
        device.setDataReady { _ in recorder.record() }
        defer { device.setDataReady(nil) }

        device.receive(frame: frame(0xA1))
        #expect(recorder.waitForCount(1))
        #expect(recorder.threads.first !== Thread.current)
    }

    @Test("SET_INTERFACE with frames queued announces off the control transfer's thread")
    func setInterfaceAnnouncesOffThread() {
        // The controller calls controlTransfer with its own lock held, and an
        // inline announcement would poll it again and deadlock. The
        // announcement must therefore run on another thread, after the
        // transfer has returned.
        let device = device()
        let recorder = NCMThreadRecorder()
        device.notificationExecutor = { body in announcementQueue.async(execute: body) }
        device.setDataReady { _ in recorder.record() }
        defer { device.setDataReady(nil) }

        // Alternate 0 keeps the frame queued; its own announcement runs first.
        device.receive(frame: frame(0xA2))
        #expect(recorder.waitForCount(1))

        let caller = Thread.current
        _ = setDataInterface(device, alternate: 1)
        #expect(recorder.waitForCount(2))
        #expect(recorder.threads.last !== caller)
    }

    @Test("SET_INTERFACE hands its announcement to the executor instead of running it")
    func setInterfaceUsesExecutor() {
        let device = device()
        let deferred = NCMDeferredExecutor()
        let recorder = NCMThreadRecorder()
        device.notificationExecutor = { body in deferred.enqueue(body) }
        device.setDataReady { _ in recorder.record() }
        defer { device.setDataReady(nil) }

        device.receive(frame: frame(0xA3))
        deferred.runAll()
        #expect(recorder.count == 1)

        _ = setDataInterface(device, alternate: 1)
        #expect(recorder.count == 1)
        #expect(deferred.pending == 1)

        deferred.runAll()
        #expect(recorder.count == 2)
    }

    @Test("An announcement queued before reset() is dropped and never reaches the controller")
    func announcementAcrossResetIsDropped() {
        let device = device()
        let deferred = NCMDeferredExecutor()
        let recorder = NCMThreadRecorder()
        device.notificationExecutor = { body in deferred.enqueue(body) }
        device.setDataReady { _ in recorder.record() }
        defer { device.setDataReady(nil) }

        device.receive(frame: frame(0xA4))
        #expect(deferred.pending == 1)

        // The reset discards the frame the announcement names.
        device.reset()
        deferred.runAll()
        #expect(recorder.count == 0)

        // A frame received after the reset is announced again.
        device.receive(frame: frame(0xA5))
        #expect(deferred.pending == 1)
        deferred.runAll()
        #expect(recorder.count == 1)
    }
}
