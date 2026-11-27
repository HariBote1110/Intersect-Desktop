import Testing

@testable import SecantCore

/// Tests for `USBKeymap`, which turns a terminal byte into a HID keyboard usage,
/// and for `TerminalKeyDecoder`, which folds the multi-byte escape sequences a
/// terminal sends for the arrow and editing keys into a single key press.
///
/// The expected usages are the Keyboard page of HID Usage Tables 1.4:
/// Right 0x4F, Left 0x50, Down 0x51, Up 0x52, Insert 0x49, Home 0x4A,
/// PageUp 0x4B, Delete 0x4C, End 0x4D, PageDown 0x4E, Escape 0x29 and
/// F1...F12 0x3A...0x45.
@Suite("USBKeymap")
struct USBKeymapTests {
    // MARK: - Helpers

    private static let escape: UInt8 = 0x1B
    private static let csi: UInt8 = UInt8(ascii: "[")
    private static let ss3: UInt8 = UInt8(ascii: "O")

    /// Feeds `bytes` as one read chunk and returns every key the decoder
    /// confirmed, including the one `flush()` may produce at the end of the
    /// chunk.
    private func keys(_ bytes: [UInt8]) -> [USBKeymap.Key] {
        var decoder = TerminalKeyDecoder()
        var confirmed: [USBKeymap.Key] = []
        for byte in bytes {
            if let key = decoder.feed(byte) { confirmed.append(key) }
        }
        if let key = decoder.flush() { confirmed.append(key) }
        return confirmed
    }

    private func key(_ usage: UInt8) -> USBKeymap.Key {
        USBKeymap.Key(usage: usage, shift: false)
    }

    // MARK: - Plain bytes

    @Test func mapsPrintableASCII() {
        #expect(keys([UInt8(ascii: "a")]) == [key(0x04)])
        #expect(keys([UInt8(ascii: "A")]) == [USBKeymap.Key(usage: 0x04, shift: true)])
        #expect(keys([0x0D]) == [key(0x28)])
    }

    /// A byte with no keyboard usage is dropped rather than guessed at.
    @Test func dropsUnmappedBytes() {
        #expect(keys([0x01, 0xC3]) == [])
    }

    /// The escape byte on its own is the Escape key: the end of the read chunk
    /// confirms it, so no timer is needed.
    @Test func loneEscapeBecomesEscape() {
        #expect(keys([Self.escape]) == [key(0x29)])
        #expect(keys([Self.escape, Self.escape]) == [key(0x29), key(0x29)])
    }

    // MARK: - Arrows

    @Test func arrowKeysInCSIForm() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "A")]) == [key(0x52)])   // Up
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "B")]) == [key(0x51)])   // Down
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "C")]) == [key(0x4F)])   // Right
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "D")]) == [key(0x50)])   // Left
    }

    @Test func arrowKeysInSS3Form() {
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "A")]) == [key(0x52)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "B")]) == [key(0x51)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "C")]) == [key(0x4F)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "D")]) == [key(0x50)])
    }

    // MARK: - Editing keys

    @Test func homeAndEnd() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "H")]) == [key(0x4A)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "F")]) == [key(0x4D)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "H")]) == [key(0x4A)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "F")]) == [key(0x4D)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: "~")]) == [key(0x4A)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "4"), UInt8(ascii: "~")]) == [key(0x4D)])
    }

    @Test func insertDeletePageUpPageDown() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "2"), UInt8(ascii: "~")]) == [key(0x49)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "3"), UInt8(ascii: "~")]) == [key(0x4C)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "5"), UInt8(ascii: "~")]) == [key(0x4B)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "6"), UInt8(ascii: "~")]) == [key(0x4E)])
    }

    // MARK: - Function keys

    @Test func functionKeysF1ToF4() {
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "P")]) == [key(0x3A)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "Q")]) == [key(0x3B)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "R")]) == [key(0x3C)])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "S")]) == [key(0x3D)])
    }

    @Test func functionKeysF5ToF12() {
        let expected: [(String, UInt8)] = [
            ("15", 0x3E), ("17", 0x3F), ("18", 0x40), ("19", 0x41),
            ("20", 0x42), ("21", 0x43), ("23", 0x44), ("24", 0x45),
        ]
        for (number, usage) in expected {
            var sequence: [UInt8] = [Self.escape, Self.csi]
            sequence.append(contentsOf: number.utf8)
            sequence.append(UInt8(ascii: "~"))
            #expect(keys(sequence) == [key(usage)])
        }
    }

    // MARK: - Modified keys

    /// `ESC [ 21 ; 2 ~` is Shift-F10, the chord Windows Setup opens a command
    /// prompt with. `m - 1` is a bitmap of the held modifiers.
    @Test func shiftF10() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "2"), UInt8(ascii: "1"),
                      UInt8(ascii: ";"), UInt8(ascii: "2"), UInt8(ascii: "~")])
                == [USBKeymap.Key(usage: 0x43, shift: true)])
    }

    /// `m = 7` is Shift and Alt and Ctrl set together, minus Shift: Alt+Ctrl.
    @Test func ctrlAltDelete() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "3"), UInt8(ascii: ";"),
                      UInt8(ascii: "7"), UInt8(ascii: "~")])
                == [USBKeymap.Key(usage: 0x4C, control: true, alt: true)])
    }

    /// The `ESC [ 1 ; <m> <final>` form carries the modifiers of a cursor or
    /// function key.
    @Test func shiftUpAndShiftF1() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "2"), UInt8(ascii: "A")])
                == [USBKeymap.Key(usage: 0x52, shift: true)])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "2"), UInt8(ascii: "P")])
                == [USBKeymap.Key(usage: 0x3A, shift: true)])
    }

    /// `ESC [ Z` is the one sequence that names a chord without a modifier
    /// parameter.
    @Test func shiftTab() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "Z")])
                == [USBKeymap.Key(usage: 0x2B, shift: true)])
    }

    /// Bit 8 of `m - 1` is Meta, which a guest sees as the GUI (Windows) key.
    @Test func metaIsTheWindowsKey() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "9"), UInt8(ascii: "A")])
                == [USBKeymap.Key(usage: 0x52, meta: true)])
    }

    /// A modifier parameter on a cursor key is the same bitmap, so `m = 5` is
    /// Ctrl-Up.
    @Test func ctrlUp() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "5"), UInt8(ascii: "A")])
                == [USBKeymap.Key(usage: 0x52, control: true)])
    }

    /// A modified sequence may be split across read chunks like any other.
    @Test func modifiedSequenceMaySpanReadChunks() {
        var decoder = TerminalKeyDecoder()

        for byte in [Self.escape, Self.csi] + Array("21;2".utf8) {
            #expect(decoder.feed(byte) == nil)
        }
        #expect(decoder.feed(UInt8(ascii: "~")) == USBKeymap.Key(usage: 0x43, shift: true))
        #expect(decoder.flush() == nil)
    }

    /// Only the four low bits of `m - 1` have a meaning, so `m` has to fall in
    /// 1...16; anything else is a sequence the decoder does not know.
    @Test func outOfRangeModifiersAreDropped() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "0"), UInt8(ascii: "A")]) == [])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1"), UInt8(ascii: ";"),
                      UInt8(ascii: "1"), UInt8(ascii: "7"), UInt8(ascii: "A")]) == [])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "2"), UInt8(ascii: "1"),
                      UInt8(ascii: ";"), UInt8(ascii: "0"), UInt8(ascii: "~")]) == [])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "2"), UInt8(ascii: "1"),
                      UInt8(ascii: ";"), UInt8(ascii: "1"), UInt8(ascii: "7"),
                      UInt8(ascii: "~")]) == [])
    }

    // MARK: - Unknown sequences

    /// A sequence the model does not know must vanish, not fall through as
    /// `Escape`, `[` and a shifted letter.
    @Test func unknownSequencesAreDropped() {
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "9"), UInt8(ascii: "~")]) == [])
        #expect(keys([Self.escape, Self.ss3, UInt8(ascii: "X")]) == [])
    }

    /// A truncated sequence (`ESC [`) confirms nothing when the chunk ends.
    @Test func incompleteSequenceIsDroppedOnFlush() {
        #expect(keys([Self.escape, Self.csi]) == [])
        #expect(keys([Self.escape, Self.csi, UInt8(ascii: "1")]) == [])
        #expect(keys([Self.escape, Self.ss3]) == [])
    }

    // MARK: - Chunk boundaries and mixed input

    /// `ESC` and `[A` may arrive in separate read chunks: the decoder keeps
    /// its state until the chunk-end flush, so the three bytes still make one
    /// arrow key.
    @Test func sequenceMaySpanReadChunks() {
        var decoder = TerminalKeyDecoder()

        #expect(decoder.feed(Self.escape) == nil)
        #expect(decoder.feed(Self.csi) == nil)
        #expect(decoder.feed(UInt8(ascii: "A")) == key(0x52))
        #expect(decoder.flush() == nil)
    }

    /// Once the chunk-end flush has turned the `ESC` into Escape, a later `[A`
    /// is ordinary text: the flush is the boundary, not a timestamp.
    @Test func escapeIsConfirmedByFlushBeforeLaterBytes() {
        var decoder = TerminalKeyDecoder()

        #expect(decoder.feed(Self.escape) == nil)
        #expect(decoder.flush() == key(0x29))
        #expect(decoder.feed(Self.csi) == key(0x2F))
        #expect(decoder.feed(UInt8(ascii: "A")) == USBKeymap.Key(usage: 0x04, shift: true))
    }

    // MARK: - Press sequences

    /// Ctrl+Alt+Delete: the modifiers go down in HID bitmap order and come up in
    /// the reverse order, so the guest never sees the key without them.
    @Test func ctrlAltDeletePressSequence() {
        let key = USBKeymap.Key(usage: 0x4C, control: true, alt: true)
        #expect(USBKeymap.pressSequence(for: key) == [
            USBKeymap.Stroke(usage: USBKeymap.leftControl, down: true),
            USBKeymap.Stroke(usage: USBKeymap.leftAlt, down: true),
            USBKeymap.Stroke(usage: 0x4C, down: true),
            USBKeymap.Stroke(usage: 0x4C, down: false),
            USBKeymap.Stroke(usage: USBKeymap.leftAlt, down: false),
            USBKeymap.Stroke(usage: USBKeymap.leftControl, down: false)
        ])
    }

    /// Shift+F10, the chord Windows Setup opens a command prompt with.
    @Test func shiftF10PressSequence() {
        let key = USBKeymap.Key(usage: 0x43, shift: true)
        #expect(USBKeymap.pressSequence(for: key) == [
            USBKeymap.Stroke(usage: USBKeymap.leftShift, down: true),
            USBKeymap.Stroke(usage: 0x43, down: true),
            USBKeymap.Stroke(usage: 0x43, down: false),
            USBKeymap.Stroke(usage: USBKeymap.leftShift, down: false)
        ])
    }

    /// Meta+R: the GUI key is pressed last of the modifiers and released first.
    @Test func metaRPressSequence() {
        let key = USBKeymap.Key(usage: 0x15, meta: true)
        #expect(USBKeymap.pressSequence(for: key) == [
            USBKeymap.Stroke(usage: USBKeymap.leftGUI, down: true),
            USBKeymap.Stroke(usage: 0x15, down: true),
            USBKeymap.Stroke(usage: 0x15, down: false),
            USBKeymap.Stroke(usage: USBKeymap.leftGUI, down: false)
        ])
    }

    /// A plain 'a' is one press and one release, with no modifier around it.
    @Test func plainAPressSequence() {
        let key = USBKeymap.Key(usage: 0x04)
        #expect(USBKeymap.pressSequence(for: key) == [
            USBKeymap.Stroke(usage: 0x04, down: true),
            USBKeymap.Stroke(usage: 0x04, down: false)
        ])
    }

    /// Typed text around a sequence keeps its order and does not leak the
    /// sequence bytes.
    @Test func textMixedWithSequences() {
        let bytes: [UInt8] = Array("ls".utf8)
            + [Self.escape, Self.csi, UInt8(ascii: "A")]
            + Array("x".utf8)

        #expect(keys(bytes) == [key(0x0F), key(0x16), key(0x52), key(0x1B)])
    }
}
