import Foundation
import Testing

@testable import SecantCore

// The descriptor bytes pinned by §7.2 of the V4d design. The design fixes the
// report descriptor length (0x47 = 71 bytes) and the 8-byte report; the report
// itself is buttons + X + Y + wheel + two constant padding bytes.
private let tabletDeviceDescriptor: [UInt8] = [
    0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
    0x27, 0x06, 0x02, 0x00, 0x00, 0x01, 0x01, 0x02, 0x00, 0x01
]

private let tabletConfigurationDescriptor: [UInt8] = [
    0x09, 0x02, 0x22, 0x00, 0x01, 0x01, 0x00, 0xA0, 0x32,
    0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00,
    0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x8C, 0x00,
    0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x08
]

/// 140 bytes. The pointer collection holds three button bits with five bits of
/// constant padding and absolute 16-bit X and Y (0...0x7FFF). The wheel and AC
/// Pan each sit in a logical collection that first declares a 2-bit Resolution
/// Multiplier feature (physical 1...120) and then the relative input item. A
/// 4-bit constant feature pad completes the one-byte feature report, and one
/// constant input byte completes the eight-byte input report.
private let tabletReportDescriptor: [UInt8] = [
    0x05, 0x01,
    0x09, 0x02,
    0xA1, 0x01,
    0x09, 0x01,
    0xA1, 0x00,
    0x05, 0x09,
    0x19, 0x01,
    0x29, 0x03,
    0x15, 0x00,
    0x25, 0x01,
    0x95, 0x03,
    0x75, 0x01,
    0x81, 0x02,
    0x95, 0x05,
    0x75, 0x01,
    0x81, 0x01,
    0x05, 0x01,
    0x09, 0x30,
    0x09, 0x31,
    0x15, 0x00,
    0x26, 0xFF, 0x7F,
    0x75, 0x10,
    0x95, 0x02,
    0x81, 0x02,
    0xC0,
    0xA1, 0x02,
    0x05, 0x01,
    0x09, 0x48,
    0x15, 0x00,
    0x25, 0x01,
    0x35, 0x01,
    0x45, 0x78,
    0x75, 0x02,
    0x95, 0x01,
    0xB1, 0x02,
    0x35, 0x00,
    0x45, 0x00,
    0x09, 0x38,
    0x15, 0x81,
    0x25, 0x7F,
    0x75, 0x08,
    0x95, 0x01,
    0x81, 0x06,
    0xC0,
    0xA1, 0x02,
    0x05, 0x01,
    0x09, 0x48,
    0x15, 0x00,
    0x25, 0x01,
    0x35, 0x01,
    0x45, 0x78,
    0x75, 0x02,
    0x95, 0x01,
    0xB1, 0x02,
    0x35, 0x00,
    0x45, 0x00,
    0x05, 0x0C,
    0x0A, 0x38, 0x02,
    0x15, 0x81,
    0x25, 0x7F,
    0x75, 0x08,
    0x95, 0x01,
    0x81, 0x06,
    0xC0,
    0x75, 0x04,
    0x95, 0x01,
    0xB1, 0x03,
    0x95, 0x01,
    0x75, 0x08,
    0x81, 0x03,
    0xC0
]

/// The HID item layout of a report descriptor: for every Main item with the
/// given tag (8 = Input, 11 = Feature), `[bit offset, bit count]` in declaration
/// order. Only the global Report Size and Report Count are tracked, which is all
/// the layout needs.
private func mainItemLayout(_ descriptor: [UInt8], tag wanted: UInt8) -> [[Int]] {
    var items: [[Int]] = []
    var reportSize = 0
    var reportCount = 0
    var position = 0
    var index = 0
    while index < descriptor.count {
        let prefix = descriptor[index]
        let dataLength = [0, 1, 2, 4][Int(prefix & 0x03)]
        let type = (prefix >> 2) & 0x03
        let tag = prefix >> 4
        var value = 0
        for offset in 0..<dataLength {
            value |= Int(descriptor[index + 1 + offset]) << (8 * offset)
        }
        if type == 1 && tag == 7 { reportSize = value }
        if type == 1 && tag == 9 { reportCount = value }
        if type == 0 && tag == wanted {
            items.append([position, reportSize * reportCount])
            position += reportSize * reportCount
        }
        index += 1 + dataLength
    }
    return items
}

/// Builds the expected 8-byte report for the tablet's layout.
private func tabletReport(x: UInt16, y: UInt16, buttons: UInt8, wheel: Int8, pan: Int8 = 0) -> [UInt8] {
    [
        buttons & 0x07,
        UInt8(truncatingIfNeeded: x),
        UInt8(truncatingIfNeeded: x >> 8),
        UInt8(truncatingIfNeeded: y),
        UInt8(truncatingIfNeeded: y >> 8),
        UInt8(bitPattern: wheel),
        UInt8(bitPattern: pan),
        0x00
    ]
}

private func tabletRequest(
    _ requestType: UInt8,
    _ request: UInt8,
    value: UInt16 = 0,
    index: UInt16 = 0,
    length: UInt16 = 0
) -> USBSetup {
    USBSetup(requestType: requestType, request: request, value: value, index: index, length: length)
}

private func tabletGetDescriptor(_ value: UInt16, requestType: UInt8 = 0x80, index: UInt16 = 0) -> USBSetup {
    tabletRequest(requestType, 0x06, value: value, index: index, length: 255)
}

private func decodeUTF16(_ bytes: [UInt8]) -> String {
    var units: [UInt16] = []
    var index = 2
    while index + 1 < bytes.count {
        units.append(UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8))
        index += 2
    }
    return String(decoding: units, as: UTF16.self)
}

private final class TabletReadyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private var results: [USBInResult] = []
    private var senders: [ObjectIdentifier] = []

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }

    var popped: [USBInResult] {
        lock.lock()
        defer { lock.unlock() }
        return results
    }

    var senderCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return senders.count
    }

    func recordCall() {
        lock.lock()
        callCount += 1
        lock.unlock()
    }

    func recordResult(_ result: USBInResult) {
        lock.lock()
        results.append(result)
        lock.unlock()
    }

    func recordSender(_ device: USBDevice) {
        lock.lock()
        senders.append(ObjectIdentifier(device))
        lock.unlock()
    }
}

@Suite("USBTablet")
struct USBTabletTests {
    @Test("Device descriptor matches the design and advertises product 0x0002")
    func deviceDescriptorBytes() {
        let tablet = USBTablet()
        #expect(tablet.deviceDescriptor == tabletDeviceDescriptor)
        #expect(tablet.deviceDescriptor.count == 18)
        // Full speed: the descriptor declares bcdUSB 0110h and no chirp.
        #expect(tablet.speed == .fullSpeed)
        #expect(Array(tablet.deviceDescriptor[2..<4]) == [0x10, 0x01])
        #expect(tablet.deviceDescriptor[7] == 8 || tablet.deviceDescriptor[7] == 64)
        #expect(UInt16(tablet.deviceDescriptor[8]) | (UInt16(tablet.deviceDescriptor[9]) << 8) == 0x0627)
        #expect(UInt16(tablet.deviceDescriptor[10]) | (UInt16(tablet.deviceDescriptor[11]) << 8) == 0x0002)
        // The interrupt endpoint keeps its millisecond interval.
        #expect(tablet.dataEndpoints == [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 8)])
    }

    @Test("Configuration bundle matches the design and its lengths are consistent")
    func configurationDescriptorBytes() {
        let tablet = USBTablet()
        let bundle = tablet.configurationDescriptor(0)
        #expect(bundle == tabletConfigurationDescriptor)
        #expect(bundle?.count == 34)
        guard let bundle else { return }

        #expect(Int(bundle[2]) | (Int(bundle[3]) << 8) == bundle.count)

        var offset = 0
        while offset < bundle.count {
            let length = Int(bundle[offset])
            #expect(length >= 2)
            offset += length
        }
        #expect(offset == bundle.count)

        #expect(bundle[1] == 0x02)          // configuration
        #expect(bundle[9 + 1] == 0x04)      // interface
        #expect(bundle[9 + 5] == 0x03)      // HID class
        // Not a boot device: subclass 0, protocol 0.
        #expect(bundle[9 + 6] == 0x00)      // subclass
        #expect(bundle[9 + 7] == 0x00)      // protocol
        #expect(bundle[18 + 1] == 0x21)     // HID descriptor
        #expect(bundle[27 + 1] == 0x05)     // endpoint

        // The HID descriptor's report length must equal the report descriptor.
        #expect(Int(bundle[25]) | (Int(bundle[26]) << 8) == tabletReportDescriptor.count)

        #expect(tablet.configurationDescriptor(1) == nil)
    }

    @Test("The interface descriptor is exactly the non-boot HID shape")
    func interfaceDescriptorBytes() {
        let tablet = USBTablet()
        guard let bundle = tablet.configurationDescriptor(0) else {
            Issue.record("configuration descriptor missing")
            return
        }
        #expect(Array(bundle[9..<18]) == [0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00])
        // wTotalLength matches what the configuration actually contains.
        #expect(Int(bundle[2]) | (Int(bundle[3]) << 8) == bundle.count)
    }

    @Test("The report descriptor declares three buttons and five padding bits")
    func reportDescriptorButtonCount() {
        let descriptor = tabletReportDescriptor
        // The button input item is the first "81 02" (Input, Data/Variable).
        guard let buttonInput = descriptor.indices.first(where: {
            descriptor[$0] == 0x81 && $0 + 1 < descriptor.count && descriptor[$0 + 1] == 0x02
        }), buttonInput >= 10 else {
            Issue.record("button input item missing")
            return
        }
        // 29 03: Usage Maximum 3, 95 03: Report Count 3.
        #expect(Array(descriptor[(buttonInput - 10)..<(buttonInput - 8)]) == [0x29, 0x03])
        #expect(Array(descriptor[(buttonInput - 4)..<(buttonInput - 2)]) == [0x95, 0x03])
        // The three button bits are followed by five constant padding bits.
        #expect(Array(descriptor[(buttonInput + 2)..<(buttonInput + 5)]) == [0x95, 0x05, 0x75])
        #expect(descriptor[buttonInput + 5] == 0x01)
        #expect(Array(descriptor[(buttonInput + 6)..<(buttonInput + 8)]) == [0x81, 0x01])
    }

    @Test("Report descriptor is 140 bytes as declared in the HID descriptor")
    func reportDescriptorBytes() {
        let tablet = USBTablet()
        #expect(tabletReportDescriptor.count == 0x8C)

        let response = tablet.controlTransfer(
            setup: tabletGetDescriptor(0x2200, requestType: 0x81),
            dataOut: [],
            dataInCapacity: 255
        )
        #expect(response == .dataIn(tabletReportDescriptor))
    }

    /// The input report stays eight bytes: buttons, X, Y, wheel at byte 5, AC
    /// Pan at byte 6 and one constant byte.
    @Test("The input report is still eight bytes with the wheel at byte 5 and AC Pan at byte 6")
    func inputReportLayout() {
        let items = mainItemLayout(tabletReportDescriptor, tag: 8)
        #expect(items == [[0, 3], [3, 5], [8, 32], [40, 8], [48, 8], [56, 8]])
        #expect(items.reduce(0) { $0 + $1[1] } == 64)
        #expect(items[3][0] / 8 == 5)
        #expect(items[4][0] / 8 == 6)
    }

    /// Bits 0-1 hold the wheel's multiplier, bits 2-3 the pan's, bits 4-7 are
    /// constant, so the feature report is exactly one byte.
    @Test("The feature report is one byte: two 2-bit multipliers and 4 bits of padding")
    func featureReportLayout() {
        let items = mainItemLayout(tabletReportDescriptor, tag: 11)
        #expect(items == [[0, 2], [2, 2], [4, 4]])
        #expect(items.reduce(0) { $0 + $1[1] } == 8)
    }

    /// Each multiplier is declared in its own logical collection with explicit
    /// ranges, so neither depends on globals left by the other item.
    @Test("Both resolution multipliers declare their own logical collection and range")
    func multiplierCollections() {
        let multiplier: [UInt8] = [
            0x05, 0x01, 0x09, 0x48, 0x15, 0x00, 0x25, 0x01,
            0x35, 0x01, 0x45, 0x78, 0x75, 0x02, 0x95, 0x01, 0xB1, 0x02
        ]
        let descriptor = tabletReportDescriptor
        var found = 0
        for start in 0...(descriptor.count - multiplier.count)
        where Array(descriptor[start..<(start + multiplier.count)]) == multiplier {
            found += 1
            #expect(descriptor[start - 2] == 0xA1 && descriptor[start - 1] == 0x02)
        }
        #expect(found == 2)
    }

    @Test("String descriptors name the tablet")
    func stringDescriptors() {
        let tablet = USBTablet()
        #expect(tablet.stringDescriptor(0, language: 0x0409) == [0x04, 0x03, 0x09, 0x04])

        guard let product = tablet.stringDescriptor(2, language: 0x0409) else {
            Issue.record("product string missing")
            return
        }
        #expect(product[0] == UInt8(product.count))
        #expect(decodeUTF16(product) == "Intersect USB Tablet")

        guard let manufacturer = tablet.stringDescriptor(1, language: 0x0409) else {
            Issue.record("manufacturer string missing")
            return
        }
        #expect(decodeUTF16(manufacturer) == "Intersect")

        #expect(tablet.stringDescriptor(7, language: 0x0409) == nil)
        #expect(tablet.stringDescriptor(2, language: 0x0404) == nil)
    }

    /// The LANGID list of index 0 is not language-specific (USB 2.0 §9.6.7).
    @Test("String descriptor zero answers for any language index")
    func languageListIgnoresTheIndex() {
        let tablet = USBTablet()
        #expect(tablet.stringDescriptor(0, language: 0x0000) == [0x04, 0x03, 0x09, 0x04])
        #expect(tablet.stringDescriptor(0, language: 0x0404) == [0x04, 0x03, 0x09, 0x04])

        let response = tablet.controlTransfer(
            setup: tabletGetDescriptor(0x0300, index: 0x0000),
            dataOut: [],
            dataInCapacity: 255
        )
        #expect(response == .dataIn([0x04, 0x03, 0x09, 0x04]))
    }

    @Test("GET_DESCRIPTOR serves the device and configuration descriptors")
    func getDescriptorRequests() {
        let tablet = USBTablet()

        #expect(
            tablet.controlTransfer(
                setup: tabletGetDescriptor(0x0100), dataOut: [], dataInCapacity: 64
            ) == .dataIn(tabletDeviceDescriptor)
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletGetDescriptor(0x0200), dataOut: [], dataInCapacity: 255
            ) == .dataIn(tabletConfigurationDescriptor)
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletGetDescriptor(0x0301, index: 0x0409), dataOut: [], dataInCapacity: 255
            ) != .stall
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletGetDescriptor(0x0600), dataOut: [], dataInCapacity: 255
            ) == .stall
        )
    }

    @Test("SET_CONFIGURATION latches configuration 1 and GET_CONFIGURATION reports it")
    func configurationRequests() {
        let tablet = USBTablet()

        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x00, 0x09, value: 1), dataOut: [], dataInCapacity: 0
            ) == .none
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x01])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x00, 0x09, value: 3), dataOut: [], dataInCapacity: 0
            ) == .stall
        )
    }

    @Test("GET_STATUS returns two zero bytes for the interface")
    func getStatusRequests() {
        let tablet = USBTablet()
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
            ) == .dataIn([0x00, 0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x81, 0x00, length: 2), dataOut: [], dataInCapacity: 2
            ) == .dataIn([0x00, 0x00])
        )
    }

    /// DEVICE_REMOTE_WAKEUP (feature selector 1) shows up in bit 1 of the
    /// device's GET_STATUS until CLEAR_FEATURE turns it off again.
    @Test("GET_STATUS reflects DEVICE_REMOTE_WAKEUP")
    func remoteWakeupStatus() {
        let tablet = USBTablet()

        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x00, 0x03, value: 0x0001), dataOut: [], dataInCapacity: 0
            ) == .none
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
            ) == .dataIn([0x02, 0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x00, 0x01, value: 0x0001), dataOut: [], dataInCapacity: 0
            ) == .none
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
            ) == .dataIn([0x00, 0x00])
        )
    }

    /// The feature report is one byte: bits 0-1 the wheel's resolution
    /// multiplier, bits 2-3 the pan's. Logical 1 means 120 units per detent.
    @Test("The feature report stores the multipliers and the units per detent follow it")
    func featureReportControl() {
        let tablet = USBTablet()
        let getFeature = tabletRequest(0xA1, 0x01, value: 0x0300, length: 1)
        let setFeature = tabletRequest(0x21, 0x09, value: 0x0300, length: 1)

        #expect(tablet.controlTransfer(setup: getFeature, dataOut: [], dataInCapacity: 1) == .dataIn([0x00]))
        #expect(tablet.wheelUnitsPerDetent == 1)
        #expect(tablet.panUnitsPerDetent == 1)

        #expect(
            tablet.controlTransfer(setup: setFeature, dataOut: [0x05], dataInCapacity: 0) == .dataAccepted(count: 1)
        )
        #expect(tablet.controlTransfer(setup: getFeature, dataOut: [], dataInCapacity: 1) == .dataIn([0x05]))
        #expect(tablet.wheelUnitsPerDetent == 120)
        #expect(tablet.panUnitsPerDetent == 120)

        _ = tablet.controlTransfer(setup: setFeature, dataOut: [0x01], dataInCapacity: 0)
        #expect(tablet.controlTransfer(setup: getFeature, dataOut: [], dataInCapacity: 1) == .dataIn([0x01]))
        #expect(tablet.wheelUnitsPerDetent == 120)
        #expect(tablet.panUnitsPerDetent == 1)

        tablet.reset()
        #expect(tablet.controlTransfer(setup: getFeature, dataOut: [], dataInCapacity: 1) == .dataIn([0x00]))
        #expect(tablet.wheelUnitsPerDetent == 1)
        #expect(tablet.panUnitsPerDetent == 1)
    }

    @Test("Unknown requests stall the control pipe")
    func unknownRequests() {
        let tablet = USBTablet()
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x0C, length: 2), dataOut: [], dataInCapacity: 2
            ) == .stall
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x7E, length: 1), dataOut: [], dataInCapacity: 1
            ) == .stall
        )
    }

    @Test("Coordinates and wheel are clamped and laid out little endian")
    func positionClamping() {
        let tablet = USBTablet()

        tablet.pointerMove(x: 12_345, y: 54_321, buttons: 0, wheel: 5)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data([0x00, 0x39, 0x30, 0xFF, 0x7F, 0x05, 0x00, 0x00])
        )

        tablet.pointerMove(x: 0, y: 0, buttons: 0, wheel: 0)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        )

        // 0xFFFF clamps to 0x7FFF and a negative wheel is two's complement.
        tablet.pointerMove(x: 0xFFFF, y: 0xFFFF, buttons: 0, wheel: -1)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data([0x00, 0xFF, 0x7F, 0xFF, 0x7F, 0xFF, 0x00, 0x00])
        )

        tablet.pointerMove(x: 32_767, y: 32_768, buttons: 0, wheel: 127)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 32_767, y: 32_767, buttons: 0, wheel: 127))
        )

        // The descriptor's logical range for the wheel is -127...127, so the
        // Int8 minimum is clamped to -127 rather than sent out of range.
        tablet.pointerMove(x: 0, y: 0, buttons: 0, wheel: Int8.min)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 0, y: 0, buttons: 0, wheel: -127))
        )
    }

    @Test("Buttons occupy the low bits of byte 0")
    func buttonBits() {
        let tablet = USBTablet()

        tablet.pointerMove(x: 1, y: 2, buttons: 0x04, wheel: 0)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 1, y: 2, buttons: 0x04, wheel: 0))
        )

        tablet.pointerMove(x: 1, y: 2, buttons: 0x05, wheel: 0)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data([0x05, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        )
    }

    @Test("AC Pan is byte 6 with a signed range, and byte 7 stays padding")
    func panByte() {
        let tablet = USBTablet()
        tablet.pointerMove(x: 1, y: 2, buttons: 0, wheel: 0, pan: -3)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0, pan: -3)))
        tablet.pointerMove(x: 1, y: 2, buttons: 0, wheel: 0, pan: Int8.max)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0, pan: 127)))
    }

    @Test("A scroll detent is a wheel report then a neutral report, and repeats are not dropped")
    func scrollDetentPairs() {
        let tablet = USBTablet()
        tablet.scrollDetent(x: 10, y: 20, buttons: 0, wheel: 1, pan: 0)
        tablet.scrollDetent(x: 10, y: 20, buttons: 0, wheel: 1, pan: 0)
        tablet.scrollDetent(x: 10, y: 20, buttons: 0, wheel: 0, pan: 1)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 1)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 1)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 0, pan: 1)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 0, pan: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A zero scroll detent queues nothing")
    func zeroScrollDetent() {
        let tablet = USBTablet()
        tablet.scrollDetent(x: 1, y: 1, buttons: 0, wheel: 0, pan: 0)
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A high-resolution wheel scroll is split into chunks of at most 127 and ends with a neutral report")
    func scrollWheelChunks() {
        let tablet = USBTablet()
        tablet.scroll(x: 10, y: 20, buttons: 0, wheelUnits: 300, panUnits: 0)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 127)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 127)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 46)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 10, y: 20, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("Pan scrolls split the same way, and both axes share a report when both have units left")
    func scrollPanAndSharedReports() {
        let tablet = USBTablet()
        tablet.scroll(x: 1, y: 2, buttons: 0, wheelUnits: 200, panUnits: -50)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 127, pan: -50)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 73)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .noData)

        tablet.scroll(x: 1, y: 2, buttons: 0, wheelUnits: 0, panUnits: -200)
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0, pan: -127)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0, pan: -73)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 2, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A zero scroll queues nothing")
    func zeroScrollQueuesNothing() {
        let tablet = USBTablet()
        tablet.scroll(x: 1, y: 1, buttons: 0, wheelUnits: 0, panUnits: 0)
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("Identical consecutive scrolls are both delivered")
    func repeatedScrollsKept() {
        let tablet = USBTablet()
        tablet.scroll(x: 5, y: 5, buttons: 0, wheelUnits: 120, panUnits: 0)
        tablet.scroll(x: 5, y: 5, buttons: 0, wheelUnits: 120, panUnits: 0)
        for _ in 0..<2 {
            #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 5, y: 5, buttons: 0, wheel: 120)))
            #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 5, y: 5, buttons: 0, wheel: 0)))
        }
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    /// A scroll is never merged into a motion report before it, and motion that
    /// follows a scroll is not merged into the neutral report that ends it.
    @Test("Scroll reports never coalesce with motion in either direction")
    func scrollsDoNotCoalesce() {
        let tablet = USBTablet()
        tablet.pointerMove(x: 1, y: 1, buttons: 0, wheel: 0)
        tablet.scroll(x: 2, y: 2, buttons: 0, wheelUnits: 120, panUnits: 0)
        tablet.pointerMove(x: 3, y: 3, buttons: 0, wheel: 0)

        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 1, y: 1, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 2, y: 2, buttons: 0, wheel: 120)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 2, y: 2, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .data(tabletReport(x: 3, y: 3, buttons: 0, wheel: 0)))
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A scroll onto an empty queue fires the data-ready callback once")
    func scrollDataReadyCallback() {
        let tablet = USBTablet()
        let recorder = TabletReadyRecorder()
        tablet.setDataReady { device in
            recorder.recordCall()
            recorder.recordSender(device)
        }
        tablet.scroll(x: 1, y: 1, buttons: 0, wheelUnits: 120, panUnits: 0)
        #expect(recorder.calls == 1)
        tablet.scroll(x: 1, y: 1, buttons: 0, wheelUnits: 120, panUnits: 0)
        #expect(recorder.calls == 1)
    }

    /// At capacity the oldest motion-only report goes first, so no scroll step
    /// is lost while a pure motion report is still queued. The queue holds 32
    /// reports, so the 33rd append drops the motion report.
    @Test("A full queue drops the oldest motion-only report before any scroll step")
    func overflowDropsMotionFirst() {
        let tablet = USBTablet()
        tablet.pointerMove(x: 1, y: 1, buttons: 0, wheel: 0)
        for _ in 0..<16 {
            tablet.scroll(x: 1, y: 1, buttons: 0, wheelUnits: 1, panUnits: 0)
        }

        var reports: [USBInResult] = []
        while true {
            let result = tablet.endpointIn(address: 0x81)
            if result == .noData { break }
            reports.append(result)
        }
        #expect(reports.count == 32)
        #expect(reports.first == .data(tabletReport(x: 1, y: 1, buttons: 0, wheel: 1)))
        let steps = reports.filter { report in
            if case .data(let bytes) = report { return bytes[5] == 1 }
            return false
        }
        #expect(steps.count == 16)
    }

    @Test("Pure motion coalesces into the newest undelivered report")
    func coalescing() {
        let tablet = USBTablet()

        tablet.pointerMove(x: 1, y: 2, buttons: 0, wheel: 0)
        tablet.pointerMove(x: 3, y: 4, buttons: 0, wheel: 0)

        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 3, y: 4, buttons: 0, wheel: 0))
        )
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A button change is always appended and never coalesced away")
    func buttonChangeAppends() {
        let tablet = USBTablet()

        tablet.pointerMove(x: 1, y: 1, buttons: 0, wheel: 0)
        tablet.pointerMove(x: 2, y: 2, buttons: 0, wheel: 0)   // coalesced
        tablet.pointerMove(x: 3, y: 3, buttons: 1, wheel: 0)   // button press

        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 2, y: 2, buttons: 0, wheel: 0))
        )
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 3, y: 3, buttons: 1, wheel: 0))
        )
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("A wheel movement is appended and a following move does not swallow it")
    func wheelAppends() {
        let tablet = USBTablet()

        tablet.pointerMove(x: 10, y: 10, buttons: 0, wheel: -2)
        tablet.pointerMove(x: 20, y: 20, buttons: 1, wheel: 0)
        tablet.pointerMove(x: 30, y: 30, buttons: 1, wheel: 0)   // coalesced

        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 10, y: 10, buttons: 0, wheel: -2))
        )
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 30, y: 30, buttons: 1, wheel: 0))
        )
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("The report FIFO keeps the newest 32 reports")
    func queueCapacity() {
        let tablet = USBTablet()
        for index in 0..<40 {
            // Alternate the button bit so every move is appended; the
            // coordinates start at 1 because a move to the initial all-zero
            // state would not be a change at all.
            tablet.pointerMove(
                x: UInt16(index + 1), y: UInt16(index + 1), buttons: UInt8(index & 1), wheel: 0
            )
        }

        var reports: [USBInResult] = []
        while true {
            let result = tablet.endpointIn(address: 0x81)
            if result == .noData { break }
            reports.append(result)
        }
        #expect(reports.count == 32)
        #expect(
            reports.first
                == .data(tabletReport(x: 9, y: 9, buttons: 0, wheel: 0))
        )
        #expect(
            reports.last
                == .data(tabletReport(x: 40, y: 40, buttons: 1, wheel: 0))
        )
    }

    @Test("GET_REPORT reflects the current report without popping the queue")
    func getReportDoesNotPop() {
        let tablet = USBTablet()
        tablet.pointerMove(x: 7, y: 8, buttons: 1, wheel: 0)
        tablet.pointerMove(x: 9, y: 10, buttons: 1, wheel: 0)   // coalesced

        let response = tablet.controlTransfer(
            setup: tabletRequest(0xA1, 0x01, value: 0x0100, length: 8),
            dataOut: [],
            dataInCapacity: 8
        )
        #expect(response == .dataIn(tabletReport(x: 9, y: 10, buttons: 1, wheel: 0)))

        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 9, y: 10, buttons: 1, wheel: 0))
        )
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }

    @Test("SET_REPORT is accepted and ignored")
    func setReportAccepted() {
        let tablet = USBTablet()
        let response = tablet.controlTransfer(
            setup: tabletRequest(0x21, 0x09, value: 0x0200, length: 1),
            dataOut: [0x03],
            dataInCapacity: 0
        )
        #expect(response == .dataAccepted(count: 1))
    }

    /// The tablet has no output report, so GET_REPORT of one stalls. The feature
    /// report answers (see featureReportControl).
    @Test("GET_REPORT of the output report type stalls")
    func getReportOfAnOutputTypeStalls() {
        let tablet = USBTablet()
        for type: UInt16 in [0x0200] {
            let response = tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x01, value: type, length: 8),
                dataOut: [],
                dataInCapacity: 8
            )
            #expect(response == .stall, "report type \(type >> 8)")
        }
        // The input report still answers.
        let input = tablet.controlTransfer(
            setup: tabletRequest(0xA1, 0x01, value: 0x0100, length: 8),
            dataOut: [],
            dataInCapacity: 8
        )
        #expect(input == .dataIn([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test("SET_IDLE and GET_IDLE latch the duration")
    func idleRequests() {
        let tablet = USBTablet()
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x02, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x21, 0x0A, value: 0x0400), dataOut: [], dataInCapacity: 0
            ) == .none
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x02, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x04])
        )
    }

    @Test("SET_PROTOCOL and GET_PROTOCOL latch the value")
    func protocolRequests() {
        let tablet = USBTablet()
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x21, 0x0B, value: 1), dataOut: [], dataInCapacity: 0
            ) == .none
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x01])
        )
    }

    @Test("reset empties the queue and returns to boot protocol and configuration 0")
    func resetClearsState() {
        let tablet = USBTablet()
        tablet.pointerMove(x: 100, y: 200, buttons: 1, wheel: 0)
        _ = tablet.controlTransfer(
            setup: tabletRequest(0x21, 0x0B, value: 1), dataOut: [], dataInCapacity: 0
        )
        _ = tablet.controlTransfer(
            setup: tabletRequest(0x00, 0x09, value: 1), dataOut: [], dataInCapacity: 0
        )
        _ = tablet.controlTransfer(
            setup: tabletRequest(0x00, 0x03, value: 0x0001), dataOut: [], dataInCapacity: 0
        )

        tablet.reset()

        #expect(tablet.endpointIn(address: 0x81) == .noData)
        // The remote-wakeup arm does not survive the reset.
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
            ) == .dataIn([0x00, 0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x00])
        )
        #expect(
            tablet.controlTransfer(
                setup: tabletRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
            ) == .dataIn([0x00])
        )

        tablet.pointerMove(x: 5, y: 6, buttons: 0, wheel: 0)
        #expect(
            tablet.endpointIn(address: 0x81)
                == .data(tabletReport(x: 5, y: 6, buttons: 0, wheel: 0))
        )
    }

    @Test("Only the interrupt IN endpoint exists")
    func endpointAddresses() {
        let tablet = USBTablet()
        #expect(tablet.dataEndpoints == [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 8)])
        #expect(tablet.endpointIn(address: 0x82) == .stalled)
        #expect(tablet.endpointOut(address: 0x01, data: [0x00]) == .stalled)
    }

    @Test("The data-ready callback fires once when the queue leaves the empty state")
    func dataReadyCallbackCount() {
        let tablet = USBTablet()
        let recorder = TabletReadyRecorder()
        tablet.setDataReady { device in
            recorder.recordCall()
            recorder.recordSender(device)
        }

        tablet.pointerMove(x: 1, y: 1, buttons: 0, wheel: 0)
        #expect(recorder.calls == 1)
        #expect(recorder.senderCount == 1)

        // Coalesced motion leaves the queue non-empty, so no second callback.
        tablet.pointerMove(x: 2, y: 2, buttons: 0, wheel: 0)
        #expect(recorder.calls == 1)

        #expect(tablet.endpointIn(address: 0x81) != .noData)

        tablet.pointerMove(x: 3, y: 3, buttons: 0, wheel: 0)
        #expect(recorder.calls == 2)
    }

    @Test("The data-ready callback runs outside the device lock")
    func dataReadyCallbackWithoutLock() {
        let tablet = USBTablet()
        let recorder = TabletReadyRecorder()
        tablet.setDataReady { device in
            recorder.recordCall()
            // Popping a report from inside the callback would deadlock on a
            // non-recursive lock held across the call.
            recorder.recordResult(device.endpointIn(address: 0x81))
        }

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            tablet.pointerMove(x: 4, y: 5, buttons: 2, wheel: 0)
            finished.signal()
        }

        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(recorder.calls == 1)
        #expect(recorder.popped == [.data(tabletReport(x: 4, y: 5, buttons: 2, wheel: 0))])
        #expect(tablet.endpointIn(address: 0x81) == .noData)
    }
}
