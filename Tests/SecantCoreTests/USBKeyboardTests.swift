import Foundation
import Testing

@testable import SecantCore

// The descriptor bytes pinned by §7.1 of the V4d design.
private let keyboardDeviceDescriptor: [UInt8] = [
    0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
    0x27, 0x06, 0x01, 0x00, 0x00, 0x01, 0x01, 0x02, 0x00, 0x01
]

private let keyboardConfigurationDescriptor: [UInt8] = [
    0x09, 0x02, 0x22, 0x00, 0x01, 0x01, 0x00, 0xA0, 0x32,
    0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x01, 0x01, 0x00,
    0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x3F, 0x00,
    0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x0A
]

private let keyboardReportDescriptor: [UInt8] = [
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x75, 0x01,
    0x95, 0x08, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7,
    0x15, 0x00, 0x25, 0x01, 0x81, 0x02, 0x95, 0x01,
    0x75, 0x08, 0x81, 0x01, 0x95, 0x05, 0x75, 0x01,
    0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
    0x95, 0x01, 0x75, 0x03, 0x91, 0x01, 0x95, 0x06,
    0x75, 0x08, 0x15, 0x00, 0x25, 0xFF, 0x05, 0x07,
    0x19, 0x00, 0x29, 0xFF, 0x81, 0x00, 0xC0
]

private let emptyReport: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

private func keyboardRequest(
    _ requestType: UInt8,
    _ request: UInt8,
    value: UInt16 = 0,
    index: UInt16 = 0,
    length: UInt16 = 0
) -> USBSetup {
    USBSetup(requestType: requestType, request: request, value: value, index: index, length: length)
}

private func keyboardGetDescriptor(_ value: UInt16, requestType: UInt8 = 0x80, index: UInt16 = 0) -> USBSetup {
    keyboardRequest(requestType, 0x06, value: value, index: index, length: 255)
}

private func decodeUTF16String(_ bytes: [UInt8]) -> String {
    var units: [UInt16] = []
    var index = 2
    while index + 1 < bytes.count {
        units.append(UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8))
        index += 2
    }
    return String(decoding: units, as: UTF16.self)
}

/// Counts data-ready callbacks; the test may also pop a report from inside the
/// callback, which is what proves the callback runs outside the device lock.
private final class KeyboardReadyRecorder: @unchecked Sendable {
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

@Suite("USBKeyboard")
struct USBKeyboardTests {
    @Test("Device descriptor matches the design byte for byte")
    func deviceDescriptorBytes() {
        let keyboard = USBKeyboard()
        #expect(keyboard.deviceDescriptor == keyboardDeviceDescriptor)
        #expect(keyboard.deviceDescriptor.count == 18)
        // Full speed, not high speed: no high-speed chirp is advertised.
        #expect(keyboard.speed == .fullSpeed)
        // bcdUSB is 0110h, the full-speed 2.0 device release.
        #expect(Array(keyboard.deviceDescriptor[2..<4]) == [0x10, 0x01])
        // bMaxPacketSize0 is 8 or 64 at full speed.
        #expect(keyboard.deviceDescriptor[7] == 8 || keyboard.deviceDescriptor[7] == 64)
        // The interrupt endpoint keeps its millisecond interval.
        #expect(keyboard.dataEndpoints.first?.interval == 10)
    }

    @Test("Configuration bundle matches the design and its lengths are consistent")
    func configurationDescriptorBytes() {
        let keyboard = USBKeyboard()
        let bundle = keyboard.configurationDescriptor(0)
        #expect(bundle == keyboardConfigurationDescriptor)
        #expect(bundle?.count == 34)
        guard let bundle else { return }

        // wTotalLength must equal the real bundle size.
        #expect(Int(bundle[2]) | (Int(bundle[3]) << 8) == bundle.count)

        // Every descriptor's bLength must walk the bundle exactly.
        var offset = 0
        while offset < bundle.count {
            let length = Int(bundle[offset])
            #expect(length >= 2)
            offset += length
        }
        #expect(offset == bundle.count)

        // A descriptor type walk: configuration, interface, HID, endpoint.
        #expect(bundle[1] == 0x02)
        #expect(bundle[9 + 1] == 0x04)
        #expect(bundle[18 + 1] == 0x21)
        #expect(bundle[27 + 1] == 0x05)

        // The HID descriptor's report length must equal the report descriptor.
        #expect(Int(bundle[25]) | (Int(bundle[26]) << 8) == keyboardReportDescriptor.count)

        #expect(keyboard.configurationDescriptor(1) == nil)
    }

    @Test("Report descriptor matches the design byte for byte")
    func reportDescriptorBytes() {
        let keyboard = USBKeyboard()
        let response = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x2200, requestType: 0x81),
            dataOut: [],
            dataInCapacity: 255
        )
        #expect(response == .dataIn(keyboardReportDescriptor))
        #expect(keyboardReportDescriptor.count == 63)
    }

    @Test("HID descriptor is returned for descriptor type 0x21")
    func hidDescriptorBytes() {
        let keyboard = USBKeyboard()
        let response = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x2100, requestType: 0x81),
            dataOut: [],
            dataInCapacity: 255
        )
        #expect(response == .dataIn([0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x3F, 0x00]))
    }

    @Test("String descriptors use language 0x0409 at indices 0 to 3")
    func stringDescriptors() {
        let keyboard = USBKeyboard()
        #expect(keyboard.stringDescriptor(0, language: 0x0409) == [0x04, 0x03, 0x09, 0x04])

        guard let manufacturer = keyboard.stringDescriptor(1, language: 0x0409) else {
            Issue.record("manufacturer string missing")
            return
        }
        #expect(manufacturer[0] == UInt8(manufacturer.count))
        #expect(manufacturer[1] == 0x03)
        #expect(decodeUTF16String(manufacturer) == "Intersect")

        guard let product = keyboard.stringDescriptor(2, language: 0x0409) else {
            Issue.record("product string missing")
            return
        }
        #expect(product[0] == UInt8(product.count))
        #expect(decodeUTF16String(product) == "Intersect USB Keyboard")

        guard let serial = keyboard.stringDescriptor(3, language: 0x0409) else {
            Issue.record("serial string missing")
            return
        }
        #expect(decodeUTF16String(serial) == "0")

        #expect(keyboard.stringDescriptor(4, language: 0x0409) == nil)
        #expect(keyboard.stringDescriptor(1, language: 0x0407) == nil)
    }

    /// The LANGID list of index 0 is not language-specific: it must answer for
    /// any wIndex (USB 2.0 §9.6.7).
    @Test("String descriptor zero answers for any language index")
    func languageListIgnoresTheIndex() {
        let keyboard = USBKeyboard()
        #expect(keyboard.stringDescriptor(0, language: 0x0000) == [0x04, 0x03, 0x09, 0x04])
        #expect(keyboard.stringDescriptor(0, language: 0x0407) == [0x04, 0x03, 0x09, 0x04])

        let response = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x0300, index: 0x0000),
            dataOut: [],
            dataInCapacity: 255
        )
        #expect(response == .dataIn([0x04, 0x03, 0x09, 0x04]))
    }

    @Test("String descriptors are served through GET_DESCRIPTOR as well")
    func stringDescriptorRequest() {
        let keyboard = USBKeyboard()
        let response = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x0301, index: 0x0409),
            dataOut: [],
            dataInCapacity: 255
        )
        guard case let .dataIn(bytes) = response else {
            Issue.record("expected a string descriptor, got \(response)")
            return
        }
        #expect(decodeUTF16String(bytes) == "Intersect")
    }

    @Test("GET_DESCRIPTOR serves the device and configuration descriptors")
    func getDescriptorRequests() {
        let keyboard = USBKeyboard()

        let device = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x0100), dataOut: [], dataInCapacity: 64
        )
        #expect(device == .dataIn(keyboardDeviceDescriptor))

        let configuration = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x0200), dataOut: [], dataInCapacity: 255
        )
        #expect(configuration == .dataIn(keyboardConfigurationDescriptor))

        let unknown = keyboard.controlTransfer(
            setup: keyboardGetDescriptor(0x0600), dataOut: [], dataInCapacity: 255
        )
        #expect(unknown == .stall)
    }

    @Test("SET_CONFIGURATION latches configuration 1 and GET_CONFIGURATION reports it")
    func configurationRequests() {
        let keyboard = USBKeyboard()

        let defaults = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(defaults == .dataIn([0x00]))

        let set = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x09, value: 1), dataOut: [], dataInCapacity: 0
        )
        #expect(set == .none)

        let readBack = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(readBack == .dataIn([0x01]))

        let unconfigure = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x09, value: 0), dataOut: [], dataInCapacity: 0
        )
        #expect(unconfigure == .none)

        let readAgain = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(readAgain == .dataIn([0x00]))

        let invalid = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x09, value: 2), dataOut: [], dataInCapacity: 0
        )
        #expect(invalid == .stall)
    }

    @Test("GET_STATUS returns two zero bytes for the interface")
    func getStatusRequests() {
        let keyboard = USBKeyboard()

        let device = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(device == .dataIn([0x00, 0x00]))

        let interface = keyboard.controlTransfer(
            setup: keyboardRequest(0x81, 0x00, index: 0, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(interface == .dataIn([0x00, 0x00]))
    }

    /// DEVICE_REMOTE_WAKEUP (feature selector 1) is reflected in bit 1 of the
    /// device's GET_STATUS until CLEAR_FEATURE turns it off again.
    @Test("GET_STATUS reflects DEVICE_REMOTE_WAKEUP")
    func remoteWakeupStatus() {
        let keyboard = USBKeyboard()

        let set = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x03, value: 0x0001), dataOut: [], dataInCapacity: 0
        )
        #expect(set == .none)

        let armed = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(armed == .dataIn([0x02, 0x00]))

        // The interface status is unaffected by a device feature.
        let interface = keyboard.controlTransfer(
            setup: keyboardRequest(0x81, 0x00, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(interface == .dataIn([0x00, 0x00]))

        let clear = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x01, value: 0x0001), dataOut: [], dataInCapacity: 0
        )
        #expect(clear == .none)

        let disarmed = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(disarmed == .dataIn([0x00, 0x00]))
    }

    @Test("SET_ADDRESS and SET_FEATURE are accepted without a data stage")
    func addressAndFeatureRequests() {
        let keyboard = USBKeyboard()

        let address = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x05, value: 3), dataOut: [], dataInCapacity: 0
        )
        #expect(address == .none)

        let feature = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x03, value: 1), dataOut: [], dataInCapacity: 0
        )
        #expect(feature == .none)

        let clear = keyboard.controlTransfer(
            setup: keyboardRequest(0x02, 0x01, value: 0, index: 0x81), dataOut: [], dataInCapacity: 0
        )
        #expect(clear == .none)
    }

    @Test("An unknown standard request stalls the control pipe")
    func unknownStandardRequest() {
        let keyboard = USBKeyboard()
        let response = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x0C, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(response == .stall)
    }

    @Test("An unknown class request stalls the control pipe")
    func unknownClassRequest() {
        let keyboard = USBKeyboard()
        let response = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x7F, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(response == .stall)
    }

    @Test("keyDown and keyUp sequence the boot report through the queue")
    func keyDownAndKeyUp() {
        let keyboard = USBKeyboard()

        keyboard.keyDown(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))

        keyboard.keyUp(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .data(emptyReport))
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("A repeated keyDown does not queue a second report")
    func repeatedKeyDown() {
        let keyboard = USBKeyboard()

        keyboard.keyDown(usage: 0x04)
        keyboard.keyDown(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("Releasing a key that is not pressed is ignored")
    func keyUpUnpressed() {
        let keyboard = USBKeyboard()
        keyboard.keyUp(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("Modifier usage IDs set and clear the modifier bitmap")
    func modifierKeys() {
        let keyboard = USBKeyboard()

        keyboard.keyDown(usage: 0xE1)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))

        keyboard.keyDown(usage: 0xE0)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))

        keyboard.keyUp(usage: 0xE1)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))

        keyboard.keyUp(usage: 0xE0)
        #expect(keyboard.endpointIn(address: 0x81) == .data(emptyReport))
    }

    @Test("A seventh simultaneous key gives the ErrorRollOver report")
    func rollOver() {
        let keyboard = USBKeyboard()
        for usage: UInt8 in [0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A] {
            keyboard.keyDown(usage: usage)
        }

        var last: USBInResult = .noData
        for _ in 0..<7 {
            last = keyboard.endpointIn(address: 0x81)
        }
        #expect(last == .data([0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01]))

        // Dropping back to six held keys leaves the roll-over state.
        keyboard.keyUp(usage: 0x04)
        #expect(
            keyboard.endpointIn(address: 0x81)
                == .data([0x00, 0x00, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A])
        )
    }

    @Test("A press and release that overlap before delivery are both queued")
    func pressReleaseFifo() {
        let keyboard = USBKeyboard()

        keyboard.keyDown(usage: 0x04)
        keyboard.keyUp(usage: 0x04)

        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(keyboard.endpointIn(address: 0x81) == .data(emptyReport))
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("The report FIFO keeps the newest 32 changes")
    func queueCapacity() {
        let keyboard = USBKeyboard()
        for _ in 0..<20 {
            keyboard.keyDown(usage: 0x04)
            keyboard.keyUp(usage: 0x04)
        }

        // 40 state changes were queued; 8 of the oldest were dropped.
        var reports: [USBInResult] = []
        while true {
            let result = keyboard.endpointIn(address: 0x81)
            if result == .noData { break }
            reports.append(result)
        }
        #expect(reports.count == 32)
        // The kept window starts with the ninth change, a press.
        #expect(reports.first == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        // The newest queued report reflects the current (released) state.
        #expect(reports.last == .data(emptyReport))
    }

    @Test("releaseAll queues an all-zero report")
    func releaseAllQueuesZeroReport() {
        let keyboard = USBKeyboard()

        keyboard.keyDown(usage: 0x04)
        keyboard.keyDown(usage: 0xE2)
        keyboard.releaseAll()

        let results = [
            keyboard.endpointIn(address: 0x81),
            keyboard.endpointIn(address: 0x81),
            keyboard.endpointIn(address: 0x81)
        ]
        #expect(results[0] == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(results[1] == .data([0x04, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(results[2] == .data(emptyReport))
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("GET_REPORT reflects the current report without popping the queue")
    func getReportDoesNotPop() {
        let keyboard = USBKeyboard()
        keyboard.keyDown(usage: 0x04)

        let report = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x01, value: 0x0100, length: 8),
            dataOut: [],
            dataInCapacity: 8
        )
        #expect(report == .dataIn([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))

        // The queued change is still there.
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }

    @Test("SET_REPORT stores the LED byte")
    func setReportStoresLEDs() {
        let keyboard = USBKeyboard()

        let accepted = keyboard.controlTransfer(
            setup: keyboardRequest(0x21, 0x09, value: 0x0200, length: 1),
            dataOut: [0x02],
            dataInCapacity: 0
        )
        #expect(accepted == .dataAccepted(count: 1))

        let leds = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x01, value: 0x0200, length: 1),
            dataOut: [],
            dataInCapacity: 1
        )
        #expect(leds == .dataIn([0x02]))
    }

    @Test("SET_REPORT of a non-output report type is accepted but ignored")
    func setReportIgnoresNonOutputTypes() {
        let keyboard = USBKeyboard()

        // Establish a known LED state first.
        _ = keyboard.controlTransfer(
            setup: keyboardRequest(0x21, 0x09, value: 0x0200, length: 1),
            dataOut: [0x01],
            dataInCapacity: 0
        )

        // Report type 1 (input) and 3 (feature) must not touch the LEDs.
        for type: UInt16 in [0x0100, 0x0300] {
            let accepted = keyboard.controlTransfer(
                setup: keyboardRequest(0x21, 0x09, value: type, length: 1),
                dataOut: [0xFF],
                dataInCapacity: 0
            )
            #expect(accepted == .dataAccepted(count: 1))
        }

        let leds = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x01, value: 0x0200, length: 1),
            dataOut: [],
            dataInCapacity: 1
        )
        #expect(leds == .dataIn([0x01]))
    }

    /// The keyboard has no feature report, so GET_REPORT of that type still stalls.
    @Test("GET_REPORT of the feature type stalls on the keyboard")
    func getFeatureReportStalls() {
        let keyboard = USBKeyboard()
        #expect(
            keyboard.controlTransfer(
                setup: keyboardRequest(0xA1, 0x01, value: 0x0300, length: 1),
                dataOut: [],
                dataInCapacity: 1
            ) == .stall
        )
    }

    @Test("SET_IDLE and GET_IDLE latch the duration")
    func idleRequests() {
        let keyboard = USBKeyboard()

        let defaults = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x02, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(defaults == .dataIn([0x00]))

        let set = keyboard.controlTransfer(
            setup: keyboardRequest(0x21, 0x0A, value: 0x7F00), dataOut: [], dataInCapacity: 0
        )
        #expect(set == .none)

        let readBack = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x02, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(readBack == .dataIn([0x7F]))
    }

    @Test("SET_PROTOCOL and GET_PROTOCOL latch but reports stay in boot format")
    func protocolRequests() {
        let keyboard = USBKeyboard()

        let defaults = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(defaults == .dataIn([0x00]))

        let set = keyboard.controlTransfer(
            setup: keyboardRequest(0x21, 0x0B, value: 1), dataOut: [], dataInCapacity: 0
        )
        #expect(set == .none)

        let readBack = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(readBack == .dataIn([0x01]))

        keyboard.keyDown(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test("reset clears the queue, the modifiers and the protocol")
    func resetClearsState() {
        let keyboard = USBKeyboard()
        keyboard.keyDown(usage: 0x04)
        keyboard.keyDown(usage: 0xE1)
        _ = keyboard.controlTransfer(
            setup: keyboardRequest(0x21, 0x0B, value: 1), dataOut: [], dataInCapacity: 0
        )
        _ = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x09, value: 1), dataOut: [], dataInCapacity: 0
        )
        _ = keyboard.controlTransfer(
            setup: keyboardRequest(0x00, 0x03, value: 0x0001), dataOut: [], dataInCapacity: 0
        )

        keyboard.reset()

        #expect(keyboard.endpointIn(address: 0x81) == .noData)

        let protocolValue = keyboard.controlTransfer(
            setup: keyboardRequest(0xA1, 0x03, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(protocolValue == .dataIn([0x00]))

        let configuration = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x08, length: 1), dataOut: [], dataInCapacity: 1
        )
        #expect(configuration == .dataIn([0x00]))

        // A remote-wakeup arm does not survive the reset either.
        let status = keyboard.controlTransfer(
            setup: keyboardRequest(0x80, 0x00, length: 2), dataOut: [], dataInCapacity: 2
        )
        #expect(status == .dataIn([0x00, 0x00]))

        // A press after the reset starts from an empty state again.
        keyboard.keyDown(usage: 0x04)
        #expect(keyboard.endpointIn(address: 0x81) == .data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test("Only the interrupt IN endpoint exists")
    func endpointAddresses() {
        let keyboard = USBKeyboard()
        #expect(keyboard.dataEndpoints == [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)])
        #expect(keyboard.endpointIn(address: 0x82) == .stalled)
        #expect(keyboard.endpointOut(address: 0x01, data: [0x00]) == .stalled)
    }

    @Test("The data-ready callback fires once when the queue leaves the empty state")
    func dataReadyCallbackCount() {
        let keyboard = USBKeyboard()
        let recorder = KeyboardReadyRecorder()
        keyboard.setDataReady { device in
            recorder.recordCall()
            recorder.recordSender(device)
        }

        keyboard.keyDown(usage: 0x04)
        #expect(recorder.calls == 1)
        #expect(recorder.senderCount == 1)

        // The queue is already non-empty, so no further callback.
        keyboard.keyDown(usage: 0x05)
        #expect(recorder.calls == 1)

        #expect(keyboard.endpointIn(address: 0x81) != .noData)
        #expect(keyboard.endpointIn(address: 0x81) != .noData)

        keyboard.keyDown(usage: 0x06)
        #expect(recorder.calls == 2)
    }

    @Test("The data-ready callback runs outside the device lock")
    func dataReadyCallbackWithoutLock() {
        let keyboard = USBKeyboard()
        let recorder = KeyboardReadyRecorder()
        keyboard.setDataReady { device in
            recorder.recordCall()
            // Popping a report from inside the callback would deadlock on a
            // non-recursive lock held across the call.
            recorder.recordResult(device.endpointIn(address: 0x81))
        }

        let finished = DispatchSemaphore(value: 0)
        // A dedicated thread rather than the GCD pool, which a loaded test run can saturate.
        // The bound is only an upper limit: the wait returns as soon as keyDown returns.
        Thread {
            keyboard.keyDown(usage: 0x04)
            finished.signal()
        }.start()

        #expect(finished.wait(timeout: .now() + 30) == .success)
        #expect(recorder.calls == 1)
        #expect(recorder.popped == [.data([0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00])])
        #expect(keyboard.endpointIn(address: 0x81) == .noData)
    }
}
