import Foundation
import Testing

@testable import SecantCore

@Suite("--display-size: the initial ramfb frame size")
struct RamFBDisplaySizeTests {
    @Test("WxH is parsed into width and height")
    func parsesWidthAndHeight() throws {
        let size = try #require(RamFBDisplaySize.parse("1920x1080"))

        #expect(size.width == 1920)
        #expect(size.height == 1080)
    }

    @Test("Malformed sizes are rejected")
    func rejectsMalformedSizes() {
        #expect(RamFBDisplaySize.parse("") == nil)
        #expect(RamFBDisplaySize.parse("1920") == nil)
        #expect(RamFBDisplaySize.parse("1920X1080") == nil)
        #expect(RamFBDisplaySize.parse("1920x1080x3") == nil)
        #expect(RamFBDisplaySize.parse("1920x") == nil)
        #expect(RamFBDisplaySize.parse("x1080") == nil)
        #expect(RamFBDisplaySize.parse("-1x1080") == nil)
        #expect(RamFBDisplaySize.parse("abcx1080") == nil)
    }

    @Test("Width must be a multiple of 8")
    func rejectsWidthNotMultipleOf8() {
        #expect(RamFBDisplaySize.parse("1366x768") == nil)
        #expect(RamFBDisplaySize.parse("1361x768") == nil)
        #expect(RamFBDisplaySize.parse("1920x1080") != nil)
        #expect(RamFBDisplaySize.parse("1368x768") != nil)
    }

    @Test("Width is 320...7680 and height is 240...4320")
    func rejectsSizesOutsideBounds() {
        #expect(RamFBDisplaySize.parse("312x240") == nil)
        #expect(RamFBDisplaySize.parse("320x240") != nil)
        #expect(RamFBDisplaySize.parse("7680x4320") != nil)
        #expect(RamFBDisplaySize.parse("7688x4320") == nil)
        #expect(RamFBDisplaySize.parse("320x239") == nil)
        #expect(RamFBDisplaySize.parse("320x4328") == nil)
        #expect(RamFBDisplaySize.parse("16384x16384") == nil)
        #expect(RamFBDisplaySize.parse("8192x8192") == nil)
    }

    @Test("The fw_cfg item holds the size as ASCII WxH without a terminator")
    func fwCfgContentsAreASCII() throws {
        let size = try #require(RamFBDisplaySize.parse("2560x1440"))

        #expect(RamFBDisplaySize.fwCfgContents(of: size) == Array("2560x1440".utf8))
        #expect(RamFBDisplaySize.fwCfgName == "opt/org.secant/ramfb-resolution")
    }
}
