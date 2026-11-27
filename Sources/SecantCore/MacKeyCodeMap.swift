import Foundation

/// The modifier bits of `NSEvent.ModifierFlags`, as plain values so that this
/// pure module does not need AppKit. The values are the device-independent
/// bits AppKit documents: shift 1 << 17, control 1 << 18, option 1 << 19 and
/// command 1 << 20. Caps Lock (1 << 16) is not a modifier here.
public enum MacModifierFlags {
    public static let shift: UInt = 1 << 17
    public static let control: UInt = 1 << 18
    public static let option: UInt = 1 << 19
    public static let command: UInt = 1 << 20
}

/// Maps macOS virtual key codes (`NSEvent.keyCode`, the `kVK_` constants of
/// Carbon's HIToolbox) to USB HID usages on the Keyboard/Keypad page, and the
/// host's modifier flags to the HID modifier usages 0xE0...0xE7.
///
/// The table covers the keys a Windows guest needs from a window: letters,
/// digits, F1 to F12, the editing and navigation keys, the US ANSI punctuation,
/// and the JIS keys that have a HID usage. Keys outside the table give nil, and
/// the window drops them.
public enum MacKeyCodeMap {
    /// The HID usage for a macOS virtual key code, or nil when it is not mapped.
    public static func usage(forKeyCode code: UInt16) -> UInt8? {
        table[code]
    }

    /// The HID modifier usages held by `flags`, in ascending usage order:
    /// control (0xE0), shift (0xE1), option (0xE2), command (0xE3). Command is
    /// the Windows key, and option is Alt, which is how a Windows guest reads
    /// them.
    public static func modifierUsages(forFlags flags: UInt) -> [UInt8] {
        var usages: [UInt8] = []
        if flags & MacModifierFlags.control != 0 { usages.append(0xE0) }
        if flags & MacModifierFlags.shift != 0 { usages.append(0xE1) }
        if flags & MacModifierFlags.option != 0 { usages.append(0xE2) }
        if flags & MacModifierFlags.command != 0 { usages.append(0xE3) }
        return usages
    }

    /// Key code to usage pairs. `Dictionary(uniqueKeysWithValues:)` traps on a
    /// duplicate key code, so a clash is caught the first time the table is used.
    private static let table: [UInt16: UInt8] = Dictionary(uniqueKeysWithValues: pairs)

    private static let pairs: [(UInt16, UInt8)] = [
        // Letters, a...z (HID 0x04...0x1D); the key codes follow the keyboard
        // rows, not the alphabet.
        (0x00, 0x04), (0x01, 0x16), (0x02, 0x07), (0x03, 0x09), (0x04, 0x0B),
        (0x05, 0x0A), (0x06, 0x1D), (0x07, 0x1B), (0x08, 0x06), (0x09, 0x19),
        (0x0B, 0x05), (0x0C, 0x14), (0x0D, 0x1A), (0x0E, 0x08), (0x0F, 0x15),
        (0x10, 0x1C), (0x11, 0x17), (0x1F, 0x12),
        (0x20, 0x18), (0x22, 0x0C), (0x23, 0x13), (0x25, 0x0F), (0x26, 0x0D),
        (0x28, 0x0E), (0x2D, 0x11), (0x2E, 0x10),
        // Digits: 1...9 are HID 0x1E...0x26, 0 is 0x27.
        (0x12, 0x1E), (0x13, 0x1F), (0x14, 0x20), (0x15, 0x21), (0x16, 0x23),
        (0x17, 0x22), (0x1A, 0x24), (0x1C, 0x25), (0x19, 0x26), (0x1D, 0x27),
        // Punctuation of the US ANSI layout.
        (0x1B, 0x2D), (0x18, 0x2E), (0x21, 0x2F), (0x1E, 0x30), (0x2A, 0x31),
        (0x29, 0x33), (0x27, 0x34), (0x32, 0x35), (0x2B, 0x36), (0x2F, 0x37),
        (0x2C, 0x38),
        // Editing and whitespace.
        (0x24, 0x28), (0x35, 0x29), (0x33, 0x2A), (0x30, 0x2B), (0x31, 0x2C),
        (0x75, 0x4C),
        // Function keys F1...F12 (HID 0x3A...0x45).
        (0x7A, 0x3A), (0x78, 0x3B), (0x63, 0x3C), (0x76, 0x3D), (0x60, 0x3E),
        (0x61, 0x3F), (0x62, 0x40), (0x64, 0x41), (0x65, 0x42), (0x6D, 0x43),
        (0x67, 0x44), (0x6F, 0x45),
        // Navigation.
        (0x73, 0x4A), (0x74, 0x4B), (0x77, 0x4D), (0x79, 0x4E),
        (0x7C, 0x4F), (0x7B, 0x50), (0x7D, 0x51), (0x7E, 0x52),
        // JIS keys: ¥ is HID International3, _ is International1, 英数 is Lang2
        // and かな is Lang1.
        (0x5D, 0x89), (0x5E, 0x87), (0x66, 0x91), (0x68, 0x90),
    ]
}
