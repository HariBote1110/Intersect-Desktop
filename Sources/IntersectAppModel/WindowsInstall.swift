// IntersectAppModel: the "Install Windows automatically" part of the create sheet. The answer media
// is built from the generated answer file and GuestTools, and the dependencies that touch the disk
// or hdiutil are injected so the logic can be tested with fakes.
import Foundation
import IntersectRuntime
import IntersectUnattend

/// The Windows ISO and the answer settings for an unattended install.
public struct WindowsInstallChoice: Sendable, Equatable {
    public var isoURL: URL
    public var options: WindowsInstallOptions

    public init(isoURL: URL, options: WindowsInstallOptions) {
        self.isoURL = isoURL
        self.options = options
    }
}

/// Why an automatic install is refused before anything is written.
public enum WindowsInstallError: Error, Equatable, LocalizedError {
    /// The answer settings fail `WindowsInstallOptions.issues()`.
    case invalidOptions
    /// The app bundle has no GuestTools folder, and INTERSECT_GUEST_TOOLS does not point to one.
    case guestToolsMissing
    /// Automatic install needs a Windows VM on the Secant Engine.
    case requiresSecantWindows

    public var errorDescription: String? {
        switch self {
        case .invalidOptions:
            return String(localized: "Check the Windows settings.")
        case .guestToolsMissing:
            return String(localized: "The GuestTools folder is missing from the app.")
        case .requiresSecantWindows:
            return String(localized: "Automatic install needs a Windows VM on the Secant Engine.")
        }
    }
}

/// The side effects of an automatic install (faked in tests).
public struct WindowsInstallDependencies: Sendable {
    /// The GuestTools folder that is copied into the answer media.
    public var guestTools: @Sendable () throws -> URL
    /// Writes the answer ISO at `destination`. See `AnswerMediaBuilder.build`.
    public var buildAnswerMedia: @Sendable (_ files: [String: Data], _ copying: [String: URL], _ volumeName: String, _ destination: URL) throws -> Void
    /// Deletes an answer ISO. A missing file is not an error.
    public var removeAnswerMedia: @Sendable (_ url: URL) -> Void
    /// Lists the editions in a Windows ISO.
    public var inspectImage: @Sendable (_ iso: URL) throws -> [WindowsImageInfo]

    public init(
        guestTools: @escaping @Sendable () throws -> URL,
        buildAnswerMedia: @escaping @Sendable (_ files: [String: Data], _ copying: [String: URL], _ volumeName: String, _ destination: URL) throws -> Void,
        removeAnswerMedia: @escaping @Sendable (_ url: URL) -> Void,
        inspectImage: @escaping @Sendable (_ iso: URL) throws -> [WindowsImageInfo]
    ) {
        self.guestTools = guestTools
        self.buildAnswerMedia = buildAnswerMedia
        self.removeAnswerMedia = removeAnswerMedia
        self.inspectImage = inspectImage
    }

    /// The real dependencies. GuestTools comes from the app bundle, or from INTERSECT_GUEST_TOOLS.
    public static func live() -> WindowsInstallDependencies {
        WindowsInstallDependencies(
            guestTools: { try liveGuestToolsURL(bundle: .main, environment: ProcessInfo.processInfo.environment) },
            buildAnswerMedia: { files, copying, volumeName, destination in
                try AnswerMediaBuilder.build(files: files, copying: copying, volumeName: volumeName, to: destination)
            },
            removeAnswerMedia: { url in AnswerMediaBuilder.remove(at: url) },
            inspectImage: { iso in try WindowsMediaInspector.inspect(iso: iso) }
        )
    }

    /// The bundle's GuestTools folder first, then the folder named by INTERSECT_GUEST_TOOLS.
    static func liveGuestToolsURL(bundle: Bundle, environment: [String: String]) throws -> URL {
        if let url = bundle.url(forResource: "GuestTools", withExtension: nil), isDirectory(url) {
            return url
        }
        if let path = environment["INTERSECT_GUEST_TOOLS"], !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if isDirectory(url) { return url }
        }
        throw WindowsInstallError.guestToolsMissing
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

/// The starting answers for the install form, taken from the ISO and the Mac.
public enum WindowsInstallDefaults {
    /// Options for the edition at `selectedIndex` in `images`. The Mac's language is used when the
    /// edition has it, then the edition's default, then its first language.
    public static func make(
        vmName: String,
        images: [WindowsImageInfo],
        selectedIndex: Int,
        preferredLanguage: String = Locale.preferredLanguages.first ?? "en-US",
        timeZoneIdentifier: String = TimeZone.current.identifier,
        userName: String = NSUserName()
    ) -> WindowsInstallOptions {
        let image = images.indices.contains(selectedIndex) ? images[selectedIndex] : nil
        let language = uiLanguage(for: image, preferredLanguage: preferredLanguage)
        let keyboard: WindowsKeyboardLayout = language.lowercased().hasPrefix("ja") ? .japanese : .us
        return WindowsInstallOptions(
            imageIndex: image?.index ?? 1,
            uiLanguage: language,
            inputLocale: WindowsLocaleDefaults.inputLocale(forLanguage: language, keyboardJapanese: keyboard == .japanese),
            keyboard: keyboard,
            timeZone: WindowsLocaleDefaults.windowsTimeZone(forIANA: timeZoneIdentifier),
            computerName: computerName(fromVMName: vmName),
            userName: sanitisedUserName(userName),
            password: ""
        )
    }

    static func uiLanguage(for image: WindowsImageInfo?, preferredLanguage: String) -> String {
        guard let image else { return preferredLanguage }
        if let match = image.languages.first(where: { $0.caseInsensitiveCompare(preferredLanguage) == .orderedSame }) {
            return match
        }
        if let defaultLanguage = image.defaultLanguage, !defaultLanguage.isEmpty {
            return defaultLanguage
        }
        return image.languages.first ?? "en-US"
    }

    /// A valid Windows user name: at most 20 characters, none of the forbidden ones, not ending with '.'.
    static func sanitisedUserName(_ raw: String) -> String {
        let forbidden = Set("\"/\\[]:;|=,+*?<>@")
        let kept = String(raw.filter { !forbidden.contains($0) })
        let name = trimmedEnd(String(kept.prefix(20)))
        return name.isEmpty ? "User" : name
    }

    /// A computer name from the VM name: ASCII letters, digits and hyphens, at most 15, not all digits.
    static func computerName(fromVMName vmName: String) -> String {
        let kept = String(vmName.filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" })
        let name = String(kept.prefix(15))
        if name.isEmpty || name.allSatisfy({ $0.isNumber }) {
            return "INTERSECT-VM"
        }
        return name
    }

    /// Trims surrounding white space and drops trailing dots and spaces.
    private static func trimmedEnd(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = result.last, last == "." || last.isWhitespace {
            result.removeLast()
        }
        return result
    }
}

/// The Windows part of the create sheet: the ISO, its editions, and the answers.
public struct WindowsInstallForm: Equatable, Sendable {
    /// The "Install Windows automatically" switch.
    public var isEnabled = true
    public private(set) var isoURL: URL?
    /// The ARM64 editions in the chosen ISO.
    public private(set) var images: [WindowsImageInfo] = []
    public var options = WindowsInstallOptions(
        imageIndex: 1,
        uiLanguage: "en-US",
        inputLocale: "0409:00000409",
        keyboard: .us,
        timeZone: "UTC",
        computerName: "",
        userName: "",
        password: ""
    )
    public var confirmPassword = ""

    public init() {}

    public var selectedImage: WindowsImageInfo? {
        images.first { $0.index == options.imageIndex }
    }

    /// The languages the chosen edition offers, with the current one always included.
    public var languages: [String] {
        var offered = selectedImage?.languages ?? []
        if !offered.contains(options.uiLanguage) {
            offered.append(options.uiLanguage)
        }
        return offered
    }

    public var passwordsMatch: Bool {
        options.password == confirmPassword
    }

    /// True when an ISO with editions is chosen and the answers are usable.
    public var isReady: Bool {
        isoURL != nil && !images.isEmpty && options.issues().isEmpty && passwordsMatch
    }

    /// The install to run, or nil when the switch is off or the form is not ready.
    public var choice: WindowsInstallChoice? {
        guard isEnabled, isReady, let isoURL else { return nil }
        return WindowsInstallChoice(isoURL: isoURL, options: options)
    }

    /// Takes an ISO and fills the answers from the defaults. Nothing changes when `images` is empty.
    public mutating func chooseISO(
        _ url: URL,
        images: [WindowsImageInfo],
        vmName: String,
        preferredLanguage: String = Locale.preferredLanguages.first ?? "en-US",
        timeZoneIdentifier: String = TimeZone.current.identifier,
        userName: String = NSUserName()
    ) {
        guard !images.isEmpty else { return }
        isoURL = url
        self.images = images
        options = WindowsInstallDefaults.make(
            vmName: vmName,
            images: images,
            selectedIndex: 0,
            preferredLanguage: preferredLanguage,
            timeZoneIdentifier: timeZoneIdentifier,
            userName: userName
        )
        confirmPassword = ""
    }

    /// Picks an edition by its /IMAGE/INDEX. A language the edition lacks falls back to its default.
    public mutating func chooseEdition(imageIndex: Int) {
        options.imageIndex = imageIndex
        guard let image = selectedImage, !image.languages.isEmpty,
              !image.languages.contains(options.uiLanguage) else { return }
        setLanguage(image.defaultLanguage ?? image.languages[0])
    }

    public mutating func chooseLanguage(_ language: String) {
        setLanguage(language)
    }

    public mutating func chooseKeyboard(_ keyboard: WindowsKeyboardLayout) {
        options.keyboard = keyboard
        refreshInputLocale()
    }

    private mutating func setLanguage(_ language: String) {
        options.uiLanguage = language
        refreshInputLocale()
    }

    private mutating func refreshInputLocale() {
        options.inputLocale = WindowsLocaleDefaults.inputLocale(
            forLanguage: options.uiLanguage,
            keyboardJapanese: options.keyboard == .japanese
        )
    }
}
