import Testing

@testable import SecantCore

/// The Generic Event Device's event-selector register: a 32 bit read returns the
/// pending bits and clears them; writes are ignored; other accesses read zero.
@Suite("GenericEventDevice")
struct GenericEventDeviceTests {
    @Test func powerDownSetsBitTwoAndReadClearsIt() {
        let device = GenericEventDevice()
        #expect(device.requestPowerDown())
        #expect(device.read(offset: 0, width: 4) == 0x2)
        #expect(device.read(offset: 0, width: 4) == 0x0)
    }

    @Test func writesAreIgnored() {
        let device = GenericEventDevice()
        _ = device.requestPowerDown()
        device.write(offset: 0, width: 4, value: 0xFFFF_FFFF)
        #expect(device.read(offset: 0, width: 4) == 0x2)
    }

    @Test func otherOffsetsAndWidthsReadZeroAndDoNotClear() {
        let device = GenericEventDevice()
        _ = device.requestPowerDown()
        #expect(device.read(offset: 0, width: 1) == 0)
        #expect(device.read(offset: 0, width: 2) == 0)
        #expect(device.read(offset: 4, width: 4) == 0)
        #expect(device.read(offset: 0, width: 4) == 0x2)
    }

    @Test func secondRequestBeforeTheReadDoesNotPulseAgain() {
        let device = GenericEventDevice()
        #expect(device.requestPowerDown())
        #expect(!device.requestPowerDown())
        #expect(device.read(offset: 0, width: 4) == 0x2)
        #expect(device.requestPowerDown())
    }
}
