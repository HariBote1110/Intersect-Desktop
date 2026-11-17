import Foundation

/// Turns a byte from the host terminal into a HID keyboard usage.
///
/// The table covers the printable ASCII range plus the control keys a boot
/// manager listens for (Enter, Escape, Backspace, Tab), which is everything the
/// V4d integration needs to press a key at edk2's "press any key" prompt or to
/// type a short command on a serial-less guest. Usages are the keyboard/keypad
/// page numbers of HID Usage Tables 1.12 chapter 10, the same values
/// `USBKeyboard.keyDown(usage:)` expects.
///
/// A shifted character is returned as the unshifted usage plus `shift = true`,
/// because the report carries the modifier bitmap and the usage separately.
public enum USBKeymap {
    /// Left shift, the modifier `buttonPressed` style hosts usually send.
    public static let leftShift: UInt8 = 0xE1

    /// One key press: the usage to report and whether shift must be held.
    public struct Key: Equatable, Sendable {
        public var usage: UInt8
        public var shift: Bool

        public init(usage: UInt8, shift: Bool) {
            self.usage = usage
            self.shift = shift
        }
    }

    /// The key for `byte`, or nil for a byte that has no keyboard usage (a
    /// function key sequence, an unprintable control code, a truncated UTF-8
    /// byte).
    public static func key(for byte: UInt8) -> Key? {
        switch byte {
        // Control characters the guests care about.
        case 0x08, 0x7F: return Key(usage: 0x2A, shift: false)   // Backspace
        case 0x09: return Key(usage: 0x2B, shift: false)         // Tab
        case 0x0A, 0x0D: return Key(usage: 0x28, shift: false)   // Enter
        case 0x1B: return Key(usage: 0x29, shift: false)         // Escape
        case 0x20: return Key(usage: 0x2C, shift: false)         // Space

        // Letters: a..z is 0x04..0x1D.
        case UInt8(ascii: "a") ... UInt8(ascii: "z"):
            return Key(usage: 0x04 + (byte - UInt8(ascii: "a")), shift: false)
        case UInt8(ascii: "A") ... UInt8(ascii: "Z"):
            return Key(usage: 0x04 + (byte - UInt8(ascii: "A")), shift: true)

        // Digits: 1..9 is 0x1E..0x26, 0 is 0x27.
        case UInt8(ascii: "1") ... UInt8(ascii: "9"):
            return Key(usage: 0x1E + (byte - UInt8(ascii: "1")), shift: false)
        case UInt8(ascii: "0"):
            return Key(usage: 0x27, shift: false)

        // The shifted digits.
        case UInt8(ascii: "!"): return Key(usage: 0x1E, shift: true)
        case UInt8(ascii: "@"): return Key(usage: 0x1F, shift: true)
        case UInt8(ascii: "#"): return Key(usage: 0x20, shift: true)
        case UInt8(ascii: "$"): return Key(usage: 0x21, shift: true)
        case UInt8(ascii: "%"): return Key(usage: 0x22, shift: true)
        case UInt8(ascii: "^"): return Key(usage: 0x23, shift: true)
        case UInt8(ascii: "&"): return Key(usage: 0x24, shift: true)
        case UInt8(ascii: "*"): return Key(usage: 0x25, shift: true)
        case UInt8(ascii: "("): return Key(usage: 0x26, shift: true)
        case UInt8(ascii: ")"): return Key(usage: 0x27, shift: true)

        // Punctuation, US layout.
        case UInt8(ascii: "-"): return Key(usage: 0x2D, shift: false)
        case UInt8(ascii: "_"): return Key(usage: 0x2D, shift: true)
        case UInt8(ascii: "="): return Key(usage: 0x2E, shift: false)
        case UInt8(ascii: "+"): return Key(usage: 0x2E, shift: true)
        case UInt8(ascii: "["): return Key(usage: 0x2F, shift: false)
        case UInt8(ascii: "{"): return Key(usage: 0x2F, shift: true)
        case UInt8(ascii: "]"): return Key(usage: 0x30, shift: false)
        case UInt8(ascii: "}"): return Key(usage: 0x30, shift: true)
        case UInt8(ascii: "\\"): return Key(usage: 0x31, shift: false)
        case UInt8(ascii: "|"): return Key(usage: 0x31, shift: true)
        case UInt8(ascii: ";"): return Key(usage: 0x33, shift: false)
        case UInt8(ascii: ":"): return Key(usage: 0x33, shift: true)
        case UInt8(ascii: "'"): return Key(usage: 0x34, shift: false)
        case UInt8(ascii: "\""): return Key(usage: 0x34, shift: true)
        case UInt8(ascii: "`"): return Key(usage: 0x35, shift: false)
        case UInt8(ascii: "~"): return Key(usage: 0x35, shift: true)
        case UInt8(ascii: ","): return Key(usage: 0x36, shift: false)
        case UInt8(ascii: "<"): return Key(usage: 0x36, shift: true)
        case UInt8(ascii: "."): return Key(usage: 0x37, shift: false)
        case UInt8(ascii: ">"): return Key(usage: 0x37, shift: true)
        case UInt8(ascii: "/"): return Key(usage: 0x38, shift: false)
        case UInt8(ascii: "?"): return Key(usage: 0x38, shift: true)

        default:
            return nil
        }
    }
}
