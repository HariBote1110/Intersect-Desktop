import Foundation

/// Decides what a keyUp sends for the Japanese keys Eisu (kVK 0x66) and Kana
/// (kVK 0x68). macOS uses their keyDown to switch the input source and does not
/// pass it on, so a keyUp that arrives without a held key is sent as a tap: one
/// press immediately followed by a release. A keyDown that does arrive is sent
/// as usual, and its keyUp releases the key, so the guest never sees two taps.
public enum LanguageKeyPolicy {
    /// What a keyUp should send to the guest.
    public enum KeyUpAction: Equatable, Sendable {
        /// Send the release of a key that a keyDown pressed.
        case release
        /// Send a press and then a release, for a key whose keyDown never arrived.
        case tap
        /// Send nothing.
        case none
    }

    /// Key codes whose keyDown macOS consumes.
    public static let keyCodes: Set<UInt16> = [0x66, 0x68]

    /// The action for a keyUp. `wasHeld` is true when a keyDown pressed the key
    /// and that press has not yet been released.
    public static func keyUpAction(keyCode: UInt16, wasHeld: Bool) -> KeyUpAction {
        if wasHeld { return .release }
        return keyCodes.contains(keyCode) ? .tap : .none
    }
}
