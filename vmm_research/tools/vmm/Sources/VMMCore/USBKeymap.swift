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

/// Folds the byte stream a terminal sends into single key presses.
///
/// A terminal encodes an arrow key as an escape sequence rather than a byte:
/// `ESC [ A` is Up, and feeding those three bytes to `USBKeymap.key(for:)` one
/// at a time would press Escape, `[` and Shift-A instead. The decoder holds the
/// pending bytes until the sequence is complete and then yields the usage from
/// the Keyboard page of HID Usage Tables 1.4.
///
/// The caller has to mark the end of each read chunk with `flush()`. No timer is
/// involved: a lone `ESC` becomes the Escape key only once the chunk is known to
/// end there, and a sequence split across chunks still decodes as one key
/// because the state survives the flush of a partial sequence.
public struct TerminalKeyDecoder: Sendable {
    /// Usages the escape sequences name, from the Keyboard/Keypad page (0x07)
    /// of HID Usage Tables 1.4.
    public enum Usage {
        public static let insert: UInt8 = 0x49
        public static let home: UInt8 = 0x4A
        public static let pageUp: UInt8 = 0x4B
        public static let delete: UInt8 = 0x4C
        public static let end: UInt8 = 0x4D
        public static let pageDown: UInt8 = 0x4E
        public static let right: UInt8 = 0x4F
        public static let left: UInt8 = 0x50
        public static let down: UInt8 = 0x51
        public static let up: UInt8 = 0x52
        /// F1; F2...F12 follow in order (0x3A...0x45).
        public static let f1: UInt8 = 0x3A
    }

    private enum State {
        /// No sequence in progress.
        case idle
        /// After `ESC`: the next byte decides between a sequence and Escape.
        case escape
        /// After `ESC [`: parameters accumulate until a final byte.
        case controlSequence(parameters: [UInt8])
        /// After `ESC O`: exactly one final byte follows.
        case singleShift
    }

    private var state: State = .idle

    public init() {}

    /// Takes the next terminal byte and returns the key it completes, or nil
    /// when the byte is only part of a sequence (or belongs to one the decoder
    /// does not know).
    public mutating func feed(_ byte: UInt8) -> USBKeymap.Key? {
        switch state {
        case .idle:
            if byte == 0x1B {
                state = .escape
                return nil
            }
            return USBKeymap.key(for: byte)

        case .escape:
            switch byte {
            case UInt8(ascii: "["):
                state = .controlSequence(parameters: [])
                return nil
            case UInt8(ascii: "O"):
                state = .singleShift
                return nil
            case 0x1B:
                // Two Escapes in a row: the first stands on its own and the
                // second opens the next sequence.
                return USBKeymap.Key(usage: 0x29, shift: false)
            default:
                // Alt-<key> and anything else starting with ESC that is not a
                // supported sequence. Pressing the trailing letter would be
                // worse than dropping it.
                state = .idle
                return nil
            }

        case .controlSequence(var parameters):
            // Parameter and intermediate bytes are 0x20...0x3F, the final byte
            // 0x40...0x7E (ECMA-48 §5.4).
            if byte >= 0x40, byte <= 0x7E {
                state = .idle
                return Self.key(forControlSequence: byte, parameters: parameters)
            }
            if byte >= 0x20, byte <= 0x3F, parameters.count < 8 {
                parameters.append(byte)
                state = .controlSequence(parameters: parameters)
                return nil
            }
            // A stray byte (a control character or a new ESC): drop the lot.
            state = .idle
            return nil

        case .singleShift:
            state = .idle
            return Self.key(forSingleShift: byte)
        }
    }

    /// Ends the current read chunk. A pending lone `ESC` becomes the Escape key;
    /// an unfinished sequence is abandoned because nothing more is coming.
    public mutating func flush() -> USBKeymap.Key? {
        let pendingEscape: Bool
        if case .escape = state { pendingEscape = true } else { pendingEscape = false }
        state = .idle
        return pendingEscape ? USBKeymap.Key(usage: 0x29, shift: false) : nil
    }

    /// `ESC [ ... <final>`: arrows, Home/End in their letter form, and the
    /// numbered editing and function keys.
    private static func key(forControlSequence final: UInt8,
                            parameters: [UInt8]) -> USBKeymap.Key? {
        func key(_ usage: UInt8) -> USBKeymap.Key {
            USBKeymap.Key(usage: usage, shift: false)
        }

        // Parameters with modifiers (ESC [ 1 ; 5 A) name a chord the keyboard
        // model cannot express, so they are dropped whole. Only bare digits
        // reach the table.
        guard parameters.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
            return nil
        }

        switch final {
        case UInt8(ascii: "A") where parameters.isEmpty: return key(Usage.up)
        case UInt8(ascii: "B") where parameters.isEmpty: return key(Usage.down)
        case UInt8(ascii: "C") where parameters.isEmpty: return key(Usage.right)
        case UInt8(ascii: "D") where parameters.isEmpty: return key(Usage.left)
        case UInt8(ascii: "H") where parameters.isEmpty: return key(Usage.home)
        case UInt8(ascii: "F") where parameters.isEmpty: return key(Usage.end)
        case UInt8(ascii: "~"):
            let digits = String(decoding: parameters, as: UTF8.self)
            guard let number = UInt8(digits), String(number) == digits else { return nil }
            switch number {
            case 1: return key(Usage.home)
            case 2: return key(Usage.insert)
            case 3: return key(Usage.delete)
            case 4: return key(Usage.end)
            case 5: return key(Usage.pageUp)
            case 6: return key(Usage.pageDown)
            case 15: return key(Usage.f1 + 4)    // F5
            case 17: return key(Usage.f1 + 5)    // F6
            case 18: return key(Usage.f1 + 6)    // F7
            case 19: return key(Usage.f1 + 7)    // F8
            case 20: return key(Usage.f1 + 8)    // F9
            case 21: return key(Usage.f1 + 9)    // F10
            case 23: return key(Usage.f1 + 10)   // F11
            case 24: return key(Usage.f1 + 11)   // F12
            default: return nil
            }
        default:
            return nil
        }
    }

    /// `ESC O <final>`: the arrows in application cursor mode and F1...F4.
    private static func key(forSingleShift final: UInt8) -> USBKeymap.Key? {
        func key(_ usage: UInt8) -> USBKeymap.Key {
            USBKeymap.Key(usage: usage, shift: false)
        }

        switch final {
        case UInt8(ascii: "A"): return key(Usage.up)
        case UInt8(ascii: "B"): return key(Usage.down)
        case UInt8(ascii: "C"): return key(Usage.right)
        case UInt8(ascii: "D"): return key(Usage.left)
        case UInt8(ascii: "H"): return key(Usage.home)
        case UInt8(ascii: "F"): return key(Usage.end)
        case UInt8(ascii: "P"): return key(Usage.f1)
        case UInt8(ascii: "Q"): return key(Usage.f1 + 1)
        case UInt8(ascii: "R"): return key(Usage.f1 + 2)
        case UInt8(ascii: "S"): return key(Usage.f1 + 3)
        default: return nil
        }
    }
}
