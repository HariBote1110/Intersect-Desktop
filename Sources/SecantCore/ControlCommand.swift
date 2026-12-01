import Foundation

/// A pointer position in pixels of the ramfb frame, top left origin.
public struct PointerPosition: Equatable, Sendable {
    public var x: Int
    public var y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// A pointer button, with its bit in the tablet report's button byte.
public enum PointerButton: Equatable, Sendable {
    case left
    case right

    /// Bit 0 is the first button (left), bit 1 the second (right).
    public var mask: UInt8 {
        switch self {
        case .left: return 0x01
        case .right: return 0x02
        }
    }
}

/// One line of the `--control-fifo` input, already parsed.
///
/// The syntax is ASCII, one command per line. Blank lines and lines starting
/// with `#` are not commands, and `parse` returns nil for them as it does for a
/// malformed line.
public enum ControlCommand: Equatable, Sendable {
    /// Press the modifiers in order, press the key, release it, then release the
    /// modifiers in reverse order. Usages are HID Keyboard/Keypad page values.
    case key(modifiers: [UInt8], usage: UInt8)
    /// Wait before the next command, in milliseconds.
    case hold(milliseconds: Int)
    /// Type the text with the ASCII keymap, spaces included.
    case type(text: String)
    /// Move the pointer to an absolute position in frame pixels.
    case move(PointerPosition)
    /// Optionally move, then press and release a button.
    case click(button: PointerButton, at: PointerPosition?)
    /// Optionally move, then click the left button twice in quick succession.
    case doubleClick(at: PointerPosition?)
    /// Press the virtual power button: the guest gets an ACPI power-down event.
    case powerButton
    /// Ask the guest to switch its display to `width` × `height` pixels, through
    /// the virtio-gpu device. Without one, the command does nothing.
    case resize(width: Int, height: Int)

    /// The longest `hold` the parser accepts.
    public static let maximumHoldMilliseconds = 10_000

    /// The frame size assumed when no ramfb configuration exists yet.
    public static let defaultFrameWidth = 1024
    public static let defaultFrameHeight = 768

    // MARK: - Parsing

    /// Parses one line, or returns nil for a blank line, a comment or a
    /// malformed line. The verb is case-insensitive; `type` keeps its text as
    /// written.
    public static func parse(_ line: String) -> ControlCommand? {
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = body.first, first != "#" else { return nil }

        let verbEnd = body.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? body.endIndex
        let verb = body[body.startIndex..<verbEnd].lowercased()
        let rest = verbEnd < body.endIndex ? String(body[body.index(after: verbEnd)...]) : ""

        if verb == "type" {
            // The text is the rest of the line, one separator after the verb
            // removed, so inner and trailing spaces survive.
            return rest.isEmpty ? nil : .type(text: rest)
        }

        let tokens = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        switch verb {
        case "key":
            return parseKey(tokens)
        case "hold":
            guard tokens.count == 1, let ms = Int(tokens[0]),
                  (0...maximumHoldMilliseconds).contains(ms) else { return nil }
            return .hold(milliseconds: ms)
        case "move":
            guard tokens.count == 2, let position = parsePosition(tokens) else { return nil }
            return .move(position)
        case "click":
            return parseClick(tokens)
        case "dblclick":
            guard let position = parseOptionalPosition(tokens) else { return nil }
            return .doubleClick(at: position)
        case "power":
            return tokens.isEmpty ? .powerButton : nil
        case "resize":
            guard let position = parsePosition(tokens), position.x > 0, position.y > 0 else {
                return nil
            }
            return .resize(width: position.x, height: position.y)
        default:
            return nil
        }
    }

    /// `key <combo>`: `+`-joined names, the last one the key, the rest modifiers.
    private static func parseKey(_ tokens: [String]) -> ControlCommand? {
        guard tokens.count == 1 else { return nil }
        let names = tokens[0].lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map(String.init)
        guard let keyName = names.last, let usage = KeyTable.keyUsage(for: keyName) else {
            return nil
        }
        var modifiers: [UInt8] = []
        for name in names.dropLast() {
            guard let modifier = KeyTable.modifierUsage(for: name),
                  !modifiers.contains(modifier) else { return nil }
            modifiers.append(modifier)
        }
        return .key(modifiers: modifiers, usage: usage)
    }

    /// `click [left|right] [<x> <y>]`.
    private static func parseClick(_ tokens: [String]) -> ControlCommand? {
        var remaining = tokens[...]
        var button = PointerButton.left
        if let word = remaining.first?.lowercased(), word == "left" || word == "right" {
            button = word == "left" ? .left : .right
            remaining = remaining.dropFirst()
        }
        guard let position = parseOptionalPosition(Array(remaining)) else { return nil }
        return .click(button: button, at: position)
    }

    /// Zero tokens give `.some(nil)` (no position), two integers give
    /// `.some(position)`, and any other shape gives nil (malformed).
    private static func parseOptionalPosition(_ tokens: [String]) -> PointerPosition?? {
        if tokens.isEmpty { return .some(nil) }
        guard let position = parsePosition(tokens) else { return nil }
        return .some(position)
    }

    private static func parsePosition(_ tokens: [String]) -> PointerPosition? {
        guard tokens.count == 2, let x = Int(tokens[0]), let y = Int(tokens[1]) else {
            return nil
        }
        return PointerPosition(x: x, y: y)
    }

    // MARK: - Conversion

    /// Converts a pixel position in a `width` × `height` frame to the tablet's
    /// absolute range (0...`USBTablet.maximumCoordinate`). Positions outside the
    /// frame are clamped to its edges, and the last pixel maps to the maximum.
    public static func scaled(x: Int, y: Int, width: Int, height: Int) -> (UInt16, UInt16) {
        func axis(_ value: Int, _ size: Int) -> UInt16 {
            let span = max(size - 1, 1)
            let clamped = min(max(value, 0), span)
            return UInt16(clamped * Int(USBTablet.maximumCoordinate) / span)
        }
        return (axis(x, width), axis(y, height))
    }

    /// The state changes that press `usage` with `modifiers` held around it:
    /// modifiers down, key down and up, then modifiers up in reverse.
    public static func keyStrokes(modifiers: [UInt8], usage: UInt8) -> [USBKeymap.Stroke] {
        var strokes = modifiers.map { USBKeymap.Stroke(usage: $0, down: true) }
        strokes.append(USBKeymap.Stroke(usage: usage, down: true))
        strokes.append(USBKeymap.Stroke(usage: usage, down: false))
        strokes.append(contentsOf: modifiers.reversed().map { USBKeymap.Stroke(usage: $0, down: false) })
        return strokes
    }
}

/// Names of keys and modifiers and their HID usages (Keyboard/Keypad page,
/// HID Usage Tables 1.4 section 10).
enum KeyTable {
    static func modifierUsage(for name: String) -> UInt8? {
        switch name {
        case "ctrl": return 0xE0
        case "shift": return 0xE1
        case "alt": return 0xE2
        case "win": return 0xE3
        default: return nil
        }
    }

    static func keyUsage(for name: String) -> UInt8? {
        if name.count == 1, let scalar = name.unicodeScalars.first {
            switch scalar {
            case "a"..."z":
                return 0x04 + UInt8(scalar.value - UInt32(UInt8(ascii: "a")))
            case "1"..."9":
                return 0x1E + UInt8(scalar.value - UInt32(UInt8(ascii: "1")))
            case "0":
                return 0x27
            default:
                return nil
            }
        }
        if name.hasPrefix("f"), let number = Int(name.dropFirst()), (1...12).contains(number) {
            return UInt8(0x3A + number - 1)
        }
        return named[name]
    }

    private static let named: [String: UInt8] = [
        "enter": 0x28, "esc": 0x29, "tab": 0x2B, "space": 0x2C,
        "backspace": 0x2A, "delete": 0x4C,
        "up": 0x52, "down": 0x51, "left": 0x50, "right": 0x4F,
        "home": 0x4A, "end": 0x4D, "pageup": 0x4B, "pagedown": 0x4E,
        // Japanese keyboard keys: 0x90/0x91 are LANG1/LANG2 (kana, eisu on a
        // Japanese layout); 0x87...0x8B are the International keys.
        "lang1": 0x90, "kana": 0x90, "lang2": 0x91, "eisu": 0x91,
        "intl1": 0x87, "intl2": 0x88, "intl3": 0x89, "intl4": 0x8A, "intl5": 0x8B
    ]
}
