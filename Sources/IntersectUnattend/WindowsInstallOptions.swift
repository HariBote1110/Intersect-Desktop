/// Keyboard hardware the Windows guest should be set up for.
public enum WindowsKeyboardLayout: Sendable {
    case us
    /// JIS 106/109 keyboard.
    case japanese
}

/// Typed options for an unattended Windows 11 ARM64 install.
public struct WindowsInstallOptions: Sendable, Equatable {
    /// /IMAGE/INDEX from the ISO's WIM (sources/install.wim or .esd).
    public var imageIndex: Int
    /// Windows UI and system language, e.g. "ja-JP".
    public var uiLanguage: String
    /// Windows input locale, e.g. "0411:00000411".
    public var inputLocale: String
    public var keyboard: WindowsKeyboardLayout
    /// Windows time-zone ID, e.g. "Tokyo Standard Time".
    public var timeZone: String
    /// 1 to 15 characters: A-Z, a-z, 0-9 and '-', not all digits.
    public var computerName: String
    /// 1 to 20 characters, none of " / \ [ ] : ; | = , + * ? < > @, not ending with '.'.
    public var userName: String
    /// May be empty.
    public var password: String

    public init(
        imageIndex: Int,
        uiLanguage: String,
        inputLocale: String,
        keyboard: WindowsKeyboardLayout,
        timeZone: String,
        computerName: String,
        userName: String,
        password: String
    ) {
        self.imageIndex = imageIndex
        self.uiLanguage = uiLanguage
        self.inputLocale = inputLocale
        self.keyboard = keyboard
        self.timeZone = timeZone
        self.computerName = computerName
        self.userName = userName
        self.password = password
    }
}

/// One case per invalid field.
public enum WindowsInstallOptionsIssue: Equatable, Sendable {
    case imageIndex
    case uiLanguage
    case inputLocale
    case timeZone
    case computerName
    case userName
}

private let computerNameAllowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
private let userNameForbidden = Set("\"/\\[]:;|=,+*?<>@")

extension WindowsInstallOptions {
    /// Every field that would produce an unusable answer file. Empty when the options are valid.
    public func issues() -> [WindowsInstallOptionsIssue] {
        var found: [WindowsInstallOptionsIssue] = []
        if imageIndex < 1 { found.append(.imageIndex) }
        if uiLanguage.isEmpty { found.append(.uiLanguage) }
        if !Self.isValidInputLocale(inputLocale) { found.append(.inputLocale) }
        if timeZone.isEmpty { found.append(.timeZone) }
        if !Self.isValidComputerName(computerName) { found.append(.computerName) }
        if !Self.isValidUserName(userName) { found.append(.userName) }
        return found
    }

    private static func isValidComputerName(_ name: String) -> Bool {
        guard (1...15).contains(name.count), name.allSatisfy(computerNameAllowed.contains) else { return false }
        return !name.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private static func isValidUserName(_ name: String) -> Bool {
        guard (1...20).contains(name.count) else { return false }
        guard !name.contains(where: userNameForbidden.contains) else { return false }
        return !name.hasSuffix(".")
    }

    /// "LLLL:KKKKKKKK", both parts hexadecimal, with lengths 4 and 8.
    private static func isValidInputLocale(_ locale: String) -> Bool {
        let parts = locale.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 8 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }
}
