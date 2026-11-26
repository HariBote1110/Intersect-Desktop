import Foundation

/// The firmware boot-menu wait: `--boot-menu-wait-ms`.
///
/// edk2's `GetFrontPageTimeoutFromQemu` (OvmfPkg/Library/QemuBootOrderLib)
/// reads the fw_cfg item `QemuFwCfgItemBootMenu` (selector `0x000e`) as a 16 bit
/// value. When it is zero the firmware waits on its own default, the UEFI
/// `Timeout` variable, which is 5 s on a fresh store. When it is non-zero and
/// the file `etc/boot-menu-wait` holds exactly two bytes, the timeout becomes
/// that little endian value in milliseconds, rounded up to whole seconds.
///
/// Secant always serves both: selector `0x000e` as 1 (the menu is enabled) and
/// the file as the requested wait lb (little endian). With the default wait of
/// 0 the timeout becomes `(0 + 999) / 1000`, i.e. 0 s, so the Boot Manager does
/// not linger waiting for a key.
public enum BootMenuWait {
    /// The wait when `--boot-menu-wait-ms` is not given: boot at once.
    public static let defaultMilliseconds: UInt16 = 0

    /// fw_cfg selector of the boot menu flag, `QemuFwCfgItemBootMenu`.
    public static let menuSelector: UInt16 = 0x000E

    /// fw_cfg file holding the wait in milliseconds, `etc/boot-menu-wait`.
    public static let fileName = "etc/boot-menu-wait"

    /// Whether the boot menu is enabled, little endian: the value `1` that makes
    /// edk2 look at `etc/boot-menu-wait` at all.
    public static var menuEnabledContents: [UInt8] { contents(1) }

    /// The two byte little endian contents of `etc/boot-menu-wait` for
    /// `milliseconds`.
    public static func contents(_ milliseconds: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: milliseconds),
         UInt8(truncatingIfNeeded: milliseconds >> 8)]
    }

    /// Parses the `--boot-menu-wait-ms` value: a plain decimal number in
    /// 0...65535, as a `UInt16` accepts it. Returns `nil` for anything else,
    /// including signs, spaces and suffixes.
    public static func parse(_ text: String) -> UInt16? {
        guard !text.isEmpty,
              text.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return UInt16(text)
    }
}
