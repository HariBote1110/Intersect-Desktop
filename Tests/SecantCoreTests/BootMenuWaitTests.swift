import Testing

@testable import SecantCore

/// The firmware boot-menu wait: `--boot-menu-wait-ms` and the two fw_cfg items
/// edk2's `GetFrontPageTimeoutFromQemu` reads.
@Suite("BootMenuWait")
struct BootMenuWaitTests {
    @Test("The default wait is zero milliseconds")
    func defaultIsZero() {
        #expect(BootMenuWait.defaultMilliseconds == 0)
    }

    @Test("A decimal value in 0...65535 parses")
    func parsesInRange() throws {
        #expect(BootMenuWait.parse("0") == 0)
        #expect(BootMenuWait.parse("1") == 1)
        #expect(BootMenuWait.parse("5000") == 5_000)
        #expect(BootMenuWait.parse("65535") == 65_535)
    }

    @Test("Values outside 0...65535 are rejected")
    func rejectsOutOfRange() {
        #expect(BootMenuWait.parse("65536") == nil)
        #expect(BootMenuWait.parse("100000") == nil)
        #expect(BootMenuWait.parse("-1") == nil)
    }

    @Test("Anything that is not a plain decimal number is rejected")
    func rejectsNonDecimal() {
        #expect(BootMenuWait.parse("") == nil)
        #expect(BootMenuWait.parse("abc") == nil)
        #expect(BootMenuWait.parse("5s") == nil)
        #expect(BootMenuWait.parse(" 5") == nil)
        #expect(BootMenuWait.parse("+5") == nil)
        #expect(BootMenuWait.parse("0x10") == nil)
    }

    @Test("The wait is served little endian in two bytes")
    func contentsAreLittleEndian() {
        #expect(BootMenuWait.contents(0) == [0x00, 0x00])
        #expect(BootMenuWait.contents(1) == [0x01, 0x00])
        #expect(BootMenuWait.contents(5_000) == [0x88, 0x13])
        #expect(BootMenuWait.contents(65_535) == [0xFF, 0xFF])
    }

    @Test("The menu enable item is one, little endian")
    func menuEnabledItem() {
        #expect(BootMenuWait.menuEnabledContents == [0x01, 0x00])
    }

    @Test("The fw_cfg selector and file name are the ones edk2 reads")
    func names() {
        #expect(BootMenuWait.menuSelector == 0x000E)
        #expect(BootMenuWait.fileName == "etc/boot-menu-wait")
    }
}
