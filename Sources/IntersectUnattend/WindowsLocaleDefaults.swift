/// Defaults for the Windows install, derived from the macOS locale and time zone.
public enum WindowsLocaleDefaults {
    /// Language IDs for the input locale. Unlisted languages fall back to en-US.
    private static let languageIDs: [String: String] = [
        "ja": "0411",
        "en": "0409",
        "ko": "0412",
        "zh": "0804",
        "fr": "040c",
        "de": "0407",
    ]

    /// Returns an input locale such as "0411:00000411".
    /// `forLanguage` may be a tag like "ja" or "ja-JP". `keyboardJapanese` selects the JIS layout (00000411) or US (00000409).
    public static func inputLocale(forLanguage: String, keyboardJapanese: Bool) -> String {
        let primary = forLanguage
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { $0.lowercased() } ?? "en"
        let language = languageIDs[primary] ?? "0409"
        let layout = keyboardJapanese ? "00000411" : "00000409"
        return "\(language):\(layout)"
    }

    /// Maps an IANA zone name to a Windows time-zone ID. Unknown zones fall back to "UTC".
    public static func windowsTimeZone(forIANA: String) -> String {
        timeZoneTable[forIANA] ?? "UTC"
    }

    private static let timeZoneTable: [String: String] = [
        "Asia/Tokyo": "Tokyo Standard Time",
        "Asia/Seoul": "Korea Standard Time",
        "Asia/Shanghai": "China Standard Time",
        "Asia/Hong_Kong": "China Standard Time",
        "Asia/Taipei": "Taipei Standard Time",
        "Asia/Singapore": "Singapore Standard Time",
        "Asia/Manila": "Singapore Standard Time",
        "Asia/Bangkok": "SE Asia Standard Time",
        "Asia/Jakarta": "SE Asia Standard Time",
        "Asia/Kolkata": "India Standard Time",
        "Asia/Kathmandu": "Nepal Standard Time",
        "Asia/Dubai": "Arabian Standard Time",
        "Asia/Riyadh": "Arab Standard Time",
        "Asia/Tehran": "Iran Standard Time",
        "Asia/Jerusalem": "Israel Standard Time",
        "Australia/Sydney": "AUS Eastern Standard Time",
        "Australia/Melbourne": "AUS Eastern Standard Time",
        "Australia/Brisbane": "E. Australia Standard Time",
        "Australia/Adelaide": "Cen. Australia Standard Time",
        "Australia/Perth": "W. Australia Standard Time",
        "Pacific/Auckland": "New Zealand Standard Time",
        "Pacific/Honolulu": "Hawaiian Standard Time",
        "America/Anchorage": "Alaskan Standard Time",
        "America/Los_Angeles": "Pacific Standard Time",
        "America/Vancouver": "Pacific Standard Time",
        "America/Denver": "Mountain Standard Time",
        "America/Phoenix": "US Mountain Standard Time",
        "America/Chicago": "Central Standard Time",
        "America/Mexico_City": "Central Standard Time (Mexico)",
        "America/New_York": "Eastern Standard Time",
        "America/Toronto": "Eastern Standard Time",
        "America/Halifax": "Atlantic Standard Time",
        "America/Sao_Paulo": "E. South America Standard Time",
        "America/Argentina/Buenos_Aires": "Argentina Standard Time",
        "America/Bogota": "SA Pacific Standard Time",
        "America/Lima": "SA Pacific Standard Time",
        "America/Santiago": "Pacific SA Standard Time",
        "America/Caracas": "Venezuela Standard Time",
        "Europe/London": "GMT Standard Time",
        "Europe/Dublin": "GMT Standard Time",
        "Europe/Lisbon": "GMT Standard Time",
        "Atlantic/Reykjavik": "Greenwich Standard Time",
        "Europe/Paris": "Romance Standard Time",
        "Europe/Madrid": "Romance Standard Time",
        "Europe/Brussels": "Romance Standard Time",
        "Europe/Berlin": "W. Europe Standard Time",
        "Europe/Amsterdam": "W. Europe Standard Time",
        "Europe/Rome": "W. Europe Standard Time",
        "Europe/Vienna": "W. Europe Standard Time",
        "Europe/Zurich": "W. Europe Standard Time",
        "Europe/Stockholm": "W. Europe Standard Time",
        "Europe/Oslo": "W. Europe Standard Time",
        "Europe/Warsaw": "Central European Standard Time",
        "Europe/Prague": "Central Europe Standard Time",
        "Europe/Budapest": "Central Europe Standard Time",
        "Europe/Athens": "GTB Standard Time",
        "Europe/Helsinki": "FLE Standard Time",
        "Europe/Kyiv": "FLE Standard Time",
        "Europe/Istanbul": "Turkey Standard Time",
        "Europe/Moscow": "Russian Standard Time",
        "Africa/Cairo": "Egypt Standard Time",
        "Africa/Johannesburg": "South Africa Standard Time",
        "Africa/Lagos": "W. Central Africa Standard Time",
        "Africa/Nairobi": "E. Africa Standard Time",
        "UTC": "UTC",
        "Etc/UTC": "UTC",
    ]
}
