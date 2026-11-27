import Testing

@testable import SecantCore

/// macOS consumes the keyDown of Eisu (0x66) and Kana (0x68) to switch the input
/// source and reports only the keyUp, so a keyUp with no held key must send a tap.
@Suite("Eisu and Kana send a tap when only their keyUp reaches the view")
struct LanguageKeyPolicyTests {
    @Test("A keyUp for Eisu or Kana that was not held is a tap")
    func unheldKeyUpTaps() {
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x66, wasHeld: false) == .tap)
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x68, wasHeld: false) == .tap)
    }

    @Test("A keyUp for a key that the keyDown pressed is a plain release, so nothing is sent twice")
    func heldKeyUpReleases() {
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x66, wasHeld: true) == .release)
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x68, wasHeld: true) == .release)
    }

    @Test("Other keys never tap on a keyUp they did not press")
    func otherKeysDoNothing() {
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x00, wasHeld: false) == .none)
        #expect(LanguageKeyPolicy.keyUpAction(keyCode: 0x24, wasHeld: false) == .none)
    }

    @Test("Eisu and Kana map to LANG2 0x91 and LANG1 0x90 through the key map")
    func mappedUsages() {
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x66) == 0x91)
        #expect(MacKeyCodeMap.usage(forKeyCode: 0x68) == 0x90)
    }
}
