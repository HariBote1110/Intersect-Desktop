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
    /// The modifier usages, in the order the HID report's bitmap names them
    /// (0xE0...0xE3).
    public static let leftControl: UInt8 = 0xE0
    /// Left shift, the modifier `buttonPressed` style hosts usually send.
    public static let leftShift: UInt8 = 0xE1
    public static let leftAlt: UInt8 = 0xE2
    /// Left GUI, which a guest with a PC keyboard layout sees as the Windows
    /// key.
    public static let leftGUI: UInt8 = 0xE3

    /// One key press: the usage to report and which modifiers must be held
    /// around it.
    public struct Key: Equatable, Sendable {
        public var usage: UInt8
        public var shift: Bool
        public var control: Bool
        public var alt: Bool
        public var meta: Bool

        public init(usage: UInt8,
                    shift: Bool = false,
                    control: Bool = false,
                    alt: Bool = false,
                    meta: Bool = false) {
            self.usage = usage
            self.shift = shift
            self.control = control
            self.alt = alt
            self.meta = meta
        }
    }

    /// One state change of a key press: a usage and whether it goes down or up.
    public struct Stroke: Equatable, Sendable {
        public var usage: UInt8
        public var down: Bool

        public init(usage: UInt8, down: Bool) {
            self.usage = usage
            self.down = down
        }
    }

    /// The state changes that deliver `key` to the guest, in the order they
    /// must be reported.
    ///
    /// The modifiers go down first — control, shift, alt, meta, the order the
    /// report's modifier bitmap names them — then the key itself, and the
    /// release undoes that in the reverse order. A HID report only names a
    /// chord while every part of it is held, so the key must never travel
    /// without its modifiers, and the modifiers must stay down until the key is
    /// released.
    public static func pressSequence(for key: Key) -> [Stroke] {
        var modifiers: [UInt8] = []
        if key.control { modifiers.append(leftControl) }
        if key.shift { modifiers.append(leftShift) }
        if key.alt { modifiers.append(leftAlt) }
        if key.meta { modifiers.append(leftGUI) }

        var strokes = modifiers.map { Stroke(usage: $0, down: true) }
        strokes.append(Stroke(usage: key.usage, down: true))
        strokes.append(Stroke(usage: key.usage, down: false))
        strokes.append(contentsOf: modifiers.reversed().map { Stroke(usage: $0, down: false) })
        return strokes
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

    /// `ESC [ ... <final>`: arrows, Home/End in their letter form, the numbered
    /// editing and function keys, and the xterm modifier forms that name a
    /// chord (`ESC [ 21 ; 2 ~` is Shift-F10, `ESC [ 1 ; 2 A` is Shift-Up).
    ///
    /// In the modifier forms the second parameter is `m`, where `m - 1` is a
    /// bitmap of the held modifiers: 1 Shift, 2 Alt, 4 Ctrl, 8 Meta (which a
    /// guest sees as the GUI/Windows key). Everything else, including a chord
    /// bit the model cannot express, is dropped whole.
    private static func key(forControlSequence final: UInt8,
                            parameters: [UInt8]) -> USBKeymap.Key? {
        // `ESC [ Z` is Shift-Tab: the one chord with no parameter of its own.
        if final == UInt8(ascii: "Z") {
            return parameters.isEmpty ? USBKeymap.Key(usage: 0x2B, shift: true) : nil
        }

        guard let fields = numericFields(parameters) else { return nil }

        // Bare `ESC [ <final>`: the unmodified sequences, unchanged.
        if fields.isEmpty {
            switch final {
            case UInt8(ascii: "A"): return USBKeymap.Key(usage: Usage.up)
            case UInt8(ascii: "B"): return USBKeymap.Key(usage: Usage.down)
            case UInt8(ascii: "C"): return USBKeymap.Key(usage: Usage.right)
            case UInt8(ascii: "D"): return USBKeymap.Key(usage: Usage.left)
            case UInt8(ascii: "H"): return USBKeymap.Key(usage: Usage.home)
            case UInt8(ascii: "F"): return USBKeymap.Key(usage: Usage.end)
            default: return nil
            }
        }

        // A single bare number: only the `~` form has one.
        if fields.count == 1 {
            guard final == UInt8(ascii: "~"),
                  let number = UInt8(fields[0]), String(number) == fields[0],
                  let usage = numberedUsage(number) else {
                return nil
            }
            return USBKeymap.Key(usage: usage)
        }

        guard fields.count == 2,
              let number = UInt8(fields[0]), String(number) == fields[0],
              let modifier = UInt8(fields[1]), String(modifier) == fields[1],
              let held = modifiers(from: modifier) else {
            return nil
        }

        let usage: UInt8
        if final == UInt8(ascii: "~") {
            guard let numbered = numberedUsage(number) else { return nil }
            usage = numbered
        } else {
            // The cursor and function key form always starts with 1.
            guard number == 1, let letter = letterUsage(final) else { return nil }
            usage = letter
        }
        return USBKeymap.Key(usage: usage, shift: held.shift, control: held.control,
                             alt: held.alt, meta: held.meta)
    }

    /// Splits the parameter bytes on `;`, rejecting anything that is not a run
    /// of digits.
    private static func numericFields(_ parameters: [UInt8]) -> [String]? {
        if parameters.isEmpty { return [] }
        var fields: [String] = []
        var field: [UInt8] = []
        for byte in parameters {
            if byte == UInt8(ascii: ";") {
                guard !field.isEmpty else { return nil }
                fields.append(String(decoding: field, as: UTF8.self))
                field = []
            } else if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                field.append(byte)
            } else {
                return nil
            }
        }
        guard !field.isEmpty else { return nil }
        fields.append(String(decoding: field, as: UTF8.self))
        return fields
    }

    /// The modifiers `m` names, or nil when `m - 1` has a bit outside the four
    /// the HID report keyboard can hold.
    private static func modifiers(from value: UInt8)
        -> (shift: Bool, control: Bool, alt: Bool, meta: Bool)? {
        // m = 1 means no modifier at all, which is how xterm repeats a plain
        // key in the parameterised form.
        guard value >= 1, value <= 16 else { return nil }
        let bits = value - 1
        return (shift: bits & 1 != 0, control: bits & 4 != 0,
                alt: bits & 2 != 0, meta: bits & 8 != 0)
    }

    /// The usage `ESC [ <n> ~` names.
    private static func numberedUsage(_ number: UInt8) -> UInt8? {
        switch number {
        case 1: return Usage.home
        case 2: return Usage.insert
        case 3: return Usage.delete
        case 4: return Usage.end
        case 5: return Usage.pageUp
        case 6: return Usage.pageDown
        case 15: return Usage.f1 + 4    // F5
        case 17: return Usage.f1 + 5    // F6
        case 18: return Usage.f1 + 6    // F7
        case 19: return Usage.f1 + 7    // F8
        case 20: return Usage.f1 + 8    // F9
        case 21: return Usage.f1 + 9    // F10
        case 23: return Usage.f1 + 10   // F11
        case 24: return Usage.f1 + 11   // F12
        default: return nil
        }
    }

    /// The usage the final byte of `ESC [ 1 ; <m> <final>` names.
    private static func letterUsage(_ final: UInt8) -> UInt8? {
        switch final {
        case UInt8(ascii: "A"): return Usage.up
        case UInt8(ascii: "B"): return Usage.down
        case UInt8(ascii: "C"): return Usage.right
        case UInt8(ascii: "D"): return Usage.left
        case UInt8(ascii: "H"): return Usage.home
        case UInt8(ascii: "F"): return Usage.end
        case UInt8(ascii: "P"): return Usage.f1
        case UInt8(ascii: "Q"): return Usage.f1 + 1
        case UInt8(ascii: "R"): return Usage.f1 + 2
        case UInt8(ascii: "S"): return Usage.f1 + 3
        default: return nil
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
