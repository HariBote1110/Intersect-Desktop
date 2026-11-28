import Testing
import IntersectUnattend

@Test func inputLocaleForJapaneseWithJISKeyboard() {
    #expect(WindowsLocaleDefaults.inputLocale(forLanguage: "ja", keyboardJapanese: true) == "0411:00000411")
}

@Test func inputLocaleForEnglishWithUSKeyboard() {
    #expect(WindowsLocaleDefaults.inputLocale(forLanguage: "en", keyboardJapanese: false) == "0409:00000409")
}

@Test func inputLocaleAcceptsRegionalLanguageTags() {
    #expect(WindowsLocaleDefaults.inputLocale(forLanguage: "ja-JP", keyboardJapanese: false) == "0411:00000409")
    #expect(WindowsLocaleDefaults.inputLocale(forLanguage: "en_US", keyboardJapanese: true) == "0409:00000411")
}

@Test func timeZoneMapsCommonIANANames() {
    #expect(WindowsLocaleDefaults.windowsTimeZone(forIANA: "Asia/Tokyo") == "Tokyo Standard Time")
    #expect(WindowsLocaleDefaults.windowsTimeZone(forIANA: "America/New_York") == "Eastern Standard Time")
    #expect(WindowsLocaleDefaults.windowsTimeZone(forIANA: "Europe/London") == "GMT Standard Time")
}

@Test func unknownTimeZoneFallsBackToUTC() {
    #expect(WindowsLocaleDefaults.windowsTimeZone(forIANA: "Mars/Olympus_Mons") == "UTC")
}
