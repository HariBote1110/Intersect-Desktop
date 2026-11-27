import Testing

@testable import SecantCore

/// Tests for the device-side USB value types shared by every USB device model.
@Suite("USBDevice")
struct USBDeviceTests {
    // MARK: - USBSetup: the 8-byte packet

    /// GET_DESCRIPTOR(Device): bmRequestType 0x80, bRequest 0x06, wValue 0x0100,
    /// wIndex 0x0000, wLength 0x0012 (USB 2.0 §9.4.3).
    @Test func decodesGetDescriptorDevice() {
        let setup = USBSetup(bytes: [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00])

        #expect(setup.requestType == 0x80)
        #expect(setup.request == 0x06)
        #expect(setup.value == 0x0100)
        #expect(setup.index == 0x0000)
        #expect(setup.length == 0x0012)
    }

    /// GET_DESCRIPTOR(Configuration) with a full 255-byte request: the little
    /// endian wValue (0x0200) and wLength (0x00FF) must not be swapped.
    @Test func decodesLittleEndianFields() {
        let setup = USBSetup(bytes: [0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0xFF, 0x00])

        #expect(setup.value == 0x0200)
        #expect(setup.index == 0x0000)
        #expect(setup.length == 0x00FF)
    }

    /// wIndex carries a language ID on string descriptors; both bytes matter.
    @Test func decodesNonZeroIndexAndLength() {
        let setup = USBSetup(bytes: [0x80, 0x06, 0x01, 0x03, 0x09, 0x04, 0x40, 0x00])

        #expect(setup.value == 0x0301)
        #expect(setup.index == 0x0409)
        #expect(setup.length == 0x0040)
    }

    /// SET_CONFIGURATION: host-to-device, standard, device recipient, no data stage.
    @Test func decodesSetConfiguration() {
        let setup = USBSetup(bytes: [0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00])

        #expect(setup.requestType == 0x00)
        #expect(setup.request == 0x09)
        #expect(setup.value == 0x0001)
        #expect(setup.index == 0x0000)
        #expect(setup.length == 0x0000)
    }

    @Test func memberwiseInitMatchesTheDecodedForm() {
        let decoded = USBSetup(bytes: [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00])
        let built = USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, index: 0x0000, length: 0x0012)

        #expect(decoded == built)
    }

    // MARK: - USBSetup: computed properties

    @Test func deviceToHostFollowsBit7() {
        #expect(USBSetup(bytes: [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00]).isDeviceToHost)
        // 0xA1 = device-to-host GET_REPORT from the keyboard.
        #expect(USBSetup(bytes: [0xA1, 0x01, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00]).isDeviceToHost)
        // 0xC0 = device-to-host vendor request.
        #expect(USBSetup(bytes: [0xC0, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).isDeviceToHost)
        // Host-to-device requests and the exactly-0x7F direction bit clear case.
        #expect(!USBSetup(bytes: [0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]).isDeviceToHost)
        #expect(!USBSetup(bytes: [0x7F, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).isDeviceToHost)
    }

    @Test func recipientIsTheLowFiveBits() {
        // 0x00: device recipient.
        #expect(USBSetup(bytes: [0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]).recipient == 0)
        // 0xA1: interface recipient.
        #expect(USBSetup(bytes: [0xA1, 0x01, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00]).recipient == 1)
        // 0x82: endpoint recipient, device-to-host.
        #expect(USBSetup(bytes: [0x82, 0x00, 0x00, 0x00, 0x81, 0x00, 0x02, 0x00]).recipient == 2)
        // 0x23: "other" recipient (3) plus class type (1).
        let other = USBSetup(bytes: [0x23, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])
        #expect(other.recipient == 3)
        // The recipient field never depends on the direction bit.
        #expect(USBSetup(bytes: [0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).recipient == 0x1F)
    }

    @Test func typeIsBitsSixToFive() {
        // Standard requests: GET_DESCRIPTOR and SET_CONFIGURATION.
        #expect(USBSetup(bytes: [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00]).type == 0)
        #expect(USBSetup(bytes: [0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 0)
        // Class requests: GET_REPORT (0xA1) and SET_IDLE (0x21).
        #expect(USBSetup(bytes: [0xA1, 0x01, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00]).type == 1)
        #expect(USBSetup(bytes: [0x21, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 1)
        // Vendor requests: 0x40 and 0xC0.
        #expect(USBSetup(bytes: [0x40, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 2)
        #expect(USBSetup(bytes: [0xC0, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 2)
        // Type field 3 and the direction bit never leaking into the type.
        #expect(USBSetup(bytes: [0x60, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 3)
        #expect(USBSetup(bytes: [0xFF, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]).type == 3)
    }

    // MARK: - USBEndpoint

    @Test func endpointEqualityCoversEveryField() {
        let keyboard = USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10)

        #expect(keyboard == USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 10))
        #expect(keyboard != USBEndpoint(address: 0x82, transferType: 3, maxPacketSize: 8, interval: 10))
        #expect(keyboard != USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 8, interval: 10))
        #expect(keyboard != USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 64, interval: 10))
        #expect(keyboard != USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 1))
    }

    @Test func endpointKeepsItsAddressDirectionBit() {
        // 0x81 and 0x01 name the same endpoint number with opposite directions
        // and must remain distinct values.
        let inEndpoint = USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0)
        let outEndpoint = USBEndpoint(address: 0x01, transferType: 2, maxPacketSize: 512, interval: 0)

        #expect(inEndpoint.address == 0x81)
        #expect(outEndpoint.address == 0x01)
        #expect(inEndpoint != outEndpoint)
    }

    // MARK: - BOTStatusInfo

    @Test func botStatusInfoEqualityCoversEveryField() {
        let sense = BOTStatusInfo(senseKey: 0x05, asc: 0x24, ascq: 0x00)

        #expect(sense == BOTStatusInfo(senseKey: 0x05, asc: 0x24, ascq: 0x00))
        #expect(sense != BOTStatusInfo(senseKey: 0x06, asc: 0x24, ascq: 0x00))
        #expect(sense != BOTStatusInfo(senseKey: 0x05, asc: 0x20, ascq: 0x00))
        #expect(sense != BOTStatusInfo(senseKey: 0x05, asc: 0x24, ascq: 0x01))
    }

    @Test func botStatusInfoKeepsItsFields() {
        let sense = BOTStatusInfo(senseKey: 0x00, asc: 0x00, ascq: 0x00)

        #expect(sense.senseKey == 0x00)
        #expect(sense.asc == 0x00)
        #expect(sense.ascq == 0x00)
        // NO SENSE is the value the CD-ROM clears to after a GOOD command.
        #expect(sense == BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0))
    }

    // MARK: - BOTMediaResult

    @Test func botMediaResultDistinguishesDataFromStatus() {
        let data = BOTMediaResult.dataIn([0x00, 0x80, 0x00])
        let good = BOTMediaResult.status(phase: BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0))

        #expect(data == .dataIn([0x00, 0x80, 0x00]))
        #expect(data != .dataIn([0x00, 0x80, 0x01]))
        #expect(good == .status(phase: BOTStatusInfo(senseKey: 0, asc: 0, ascq: 0)))
        #expect(data != good)
    }

    // MARK: - USBControlResponse / USBInResult / USBOutResult

    @Test func controlResponseCasesCarryTheirPayload() {
        #expect(USBControlResponse.dataIn([0x12, 0x01]) == .dataIn([0x12, 0x01]))
        #expect(USBControlResponse.dataIn([0x12, 0x01]) != .dataIn([0x12, 0x02]))
        #expect(USBControlResponse.dataIn([0x12, 0x01]) != .none)
        #expect(USBControlResponse.dataAccepted(count: 1) == .dataAccepted(count: 1))
        #expect(USBControlResponse.dataAccepted(count: 1) != .dataAccepted(count: 2))
        #expect(USBControlResponse.stall == .stall)
    }

    @Test func transferResultsAreDistinct() {
        #expect(USBInResult.data([0x01]) == .data([0x01]))
        #expect(USBInResult.data([0x01]) != .noData)
        #expect(USBInResult.noData != .stalled)
        #expect(USBOutResult.accepted == .accepted)
        #expect(USBOutResult.accepted != .notReady)
        #expect(USBOutResult.notReady != .stalled)
    }

    // MARK: - USBSpeed

    @Test func speedUsesThePortSpeedEncoding() {
        #expect(USBSpeed.fullSpeed.rawValue == 1)
        #expect(USBSpeed.lowSpeed.rawValue == 2)
        #expect(USBSpeed.highSpeed.rawValue == 3)
    }
}
