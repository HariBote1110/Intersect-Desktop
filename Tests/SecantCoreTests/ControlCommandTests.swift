import Testing

@testable import SecantCore

/// Tests for `ControlCommand`, the line syntax of the `--control-fifo` input:
/// key combinations, typed text, pointer moves and clicks, and holds.
@Suite("ControlCommand")
struct ControlCommandTests {
    // MARK: - key

    @Test func altTabIsAltWithTab() {
        #expect(ControlCommand.parse("key alt+tab") == .key(modifiers: [0xE2], usage: 0x2B))
    }

    @Test func ctrlAltDeleteKeepsModifierOrder() {
        #expect(ControlCommand.parse("key ctrl+alt+delete") == .key(modifiers: [0xE0, 0xE2], usage: 0x4C))
    }

    @Test func winRIsLeftGUIWithR() {
        #expect(ControlCommand.parse("key win+r") == .key(modifiers: [0xE3], usage: 0x15))
    }

    @Test func shiftF10IsShiftWithF10() {
        #expect(ControlCommand.parse("key shift+f10") == .key(modifiers: [0xE1], usage: 0x43))
    }

    @Test func bareEnterHasNoModifiers() {
        #expect(ControlCommand.parse("key enter") == .key(modifiers: [], usage: 0x28))
    }

    @Test func keyNamesAreCaseInsensitive() {
        #expect(ControlCommand.parse("key ALT+TAB") == .key(modifiers: [0xE2], usage: 0x2B))
    }

    @Test func emptyKeyIsMalformed() {
        #expect(ControlCommand.parse("key") == nil)
    }

    @Test func unknownKeyNameIsMalformed() {
        #expect(ControlCommand.parse("key foo") == nil)
    }

    @Test func modifierAloneIsMalformed() {
        #expect(ControlCommand.parse("key shift") == nil)
    }

    // MARK: - type

    @Test func typeKeepsTheSpaces() {
        #expect(ControlCommand.parse("type hello world") == .type(text: "hello world"))
    }

    // MARK: - move, click, dblclick

    @Test func moveTakesAbsolutePixels() {
        #expect(ControlCommand.parse("move 512 384") == .move(PointerPosition(x: 512, y: 384)))
    }

    @Test func moveWithNonNumbersIsMalformed() {
        #expect(ControlCommand.parse("move x y") == nil)
    }

    @Test func clickWithButtonAndPosition() {
        #expect(ControlCommand.parse("click left 10 20")
            == .click(button: .left, at: PointerPosition(x: 10, y: 20)))
    }

    @Test func bareClickIsLeftWithoutMove() {
        #expect(ControlCommand.parse("click") == .click(button: .left, at: nil))
    }

    @Test func dblclickWithoutPosition() {
        #expect(ControlCommand.parse("dblclick") == .doubleClick(at: nil))
    }

    // MARK: - hold

    @Test func holdTakesMilliseconds() {
        #expect(ControlCommand.parse("hold 500") == .hold(milliseconds: 500))
    }

    @Test func negativeHoldIsMalformed() {
        #expect(ControlCommand.parse("hold -1") == nil)
    }

    @Test func holdAboveTenSecondsIsMalformed() {
        #expect(ControlCommand.parse("hold 10001") == nil)
    }

    // MARK: - blank lines and comments

    @Test func blankLineGivesNothing() {
        #expect(ControlCommand.parse("   ") == nil)
    }

    @Test func commentGivesNothing() {
        #expect(ControlCommand.parse("# a comment") == nil)
    }

    // MARK: - scaled

    @Test func originScalesToZero() {
        let (x, y) = ControlCommand.scaled(x: 0, y: 0, width: 1024, height: 768)
        #expect(x == 0)
        #expect(y == 0)
    }

    @Test func lastPixelScalesToMaximum() {
        let (x, y) = ControlCommand.scaled(x: 1023, y: 767, width: 1024, height: 768)
        #expect(x == UInt16(USBTablet.maximumCoordinate))
        #expect(y == UInt16(USBTablet.maximumCoordinate))
    }

    @Test func middlePixelScalesToMiddleOfTabletRange() {
        // A 3×3 frame has its centre at pixel 1, halfway along the range.
        let (x, y) = ControlCommand.scaled(x: 1, y: 1, width: 3, height: 3)
        let middle = UInt16(USBTablet.maximumCoordinate / 2)
        #expect(x == middle)
        #expect(y == middle)
    }

    // MARK: - key strokes

    @Test func altTabStrokesHoldAltAroundTheKey() {
        #expect(ControlCommand.keyStrokes(modifiers: [0xE2], usage: 0x2B) == [
            USBKeymap.Stroke(usage: 0xE2, down: true),
            USBKeymap.Stroke(usage: 0x2B, down: true),
            USBKeymap.Stroke(usage: 0x2B, down: false),
            USBKeymap.Stroke(usage: 0xE2, down: false)
        ])
    }

    // MARK: - power

    @Test func powerIsThePowerButtonVerb() {
        #expect(ControlCommand.parse("power") == .powerButton)
    }

    @Test func powerVerbIsCaseInsensitive() {
        #expect(ControlCommand.parse("POWER") == .powerButton)
    }

    @Test func powerTakesNoArguments() {
        #expect(ControlCommand.parse("power now") == nil)
    }

    // MARK: - resize

    @Test func resizeTakesWidthAndHeight() {
        #expect(ControlCommand.parse("resize 1280 800") == .resize(width: 1280, height: 800))
    }

    @Test func resizeVerbIsCaseInsensitive() {
        #expect(ControlCommand.parse("RESIZE 1600 900") == .resize(width: 1600, height: 900))
    }

    @Test func resizeWithOneNumberIsMalformed() {
        #expect(ControlCommand.parse("resize 1280") == nil)
    }

    @Test func resizeWithNonNumbersIsMalformed() {
        #expect(ControlCommand.parse("resize wide tall") == nil)
    }

    @Test func resizeWithZeroOrNegativeSizeIsMalformed() {
        #expect(ControlCommand.parse("resize 0 800") == nil)
        #expect(ControlCommand.parse("resize 1280 -800") == nil)
    }
}
