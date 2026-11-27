import Testing

@testable import SecantCore

/// Tests for `MacKeyCodeMap`, which turns macOS virtual key codes into USB HID
/// keyboard usages, and for the modifier flags that become modifier usages.
@Suite("MacKeyCodeMap")
struct MacKeyCodeMapTests {
    // MARK: - Keys

    @Test func aIsHIDA() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x00) == 0x04)
    }

    @Test func digitsAreHIDDigits() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x12) == 0x1E)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x1D) == 0x27)
    }

    @Test func returnIsHIDEnter() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x24) == 0x28)
    }

    @Test func escapeIsHIDEscape() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x35) == 0x29)
    }

    @Test func leftArrowIsHIDLeft() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x7B) == 0x50)
    }

    @Test func f10IsHIDF10() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x6D) == 0x43)
    }

    @Test func punctuationFollowsUSANSI() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x1B) == 0x2D)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x2C) == 0x38)
    }

    @Test func jisKanaAndEisuAreLanguageKeys() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x68) == 0x90)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x66) == 0x91)
    }

    @Test func jisYenAndUnderscoreAreInternationalKeys() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x5D) == 0x89)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x5E) == 0x87)
    }

    @Test func unknownKeyCodeIsNil() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0xFF) == nil)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x3F) == nil)
    }

    // MARK: - Modifiers

    @Test func noFlagsGiveNoModifiers() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: 0) == [])
    }

    @Test func shiftIsLeftShift() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: MacModifierFlags.shift) == [0xE1])
    }

    @Test func controlIsLeftControl() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: MacModifierFlags.control) == [0xE0])
    }

    @Test func optionIsLeftAlt() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: MacModifierFlags.option) == [0xE2])
    }

    @Test func commandIsLeftWindows() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: MacModifierFlags.command) == [0xE3])
    }

    @Test func allFourModifiersGiveAllFourUsagesInOrder() {
        let flags = MacModifierFlags.shift | MacModifierFlags.control
            | MacModifierFlags.option | MacModifierFlags.command
        #expect(MacKeyCodeMap.modifierUsages(forFlags: flags) == [0xE0, 0xE1, 0xE2, 0xE3])
    }

    @Test func capsLockAndOtherBitsAreIgnored() {
        #expect(MacKeyCodeMap.modifierUsages(forFlags: 1 << 16) == [])
    }
}
