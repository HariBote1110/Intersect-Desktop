import Foundation
import Testing

// Localisation checks for the Intersect app. They read the .strings files and the app's
// source files directly, so they need no app bundle.
//
// The packaged app looks up SwiftUI literals and String(localized:) in its own
// Localizable.strings. English is the development language: its values equal the keys.

private enum LocalizationPaths {
    /// The repository root, found from this file's location in Tests/IntersectAppModelTests.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    static let english = root.appendingPathComponent("Packaging/en.lproj", isDirectory: true)
    static let japanese = root.appendingPathComponent("Packaging/ja.lproj", isDirectory: true)
    static let sourceDirectories = ["Sources/IntersectApp", "Sources/IntersectAppModel"].map {
        root.appendingPathComponent($0, isDirectory: true)
    }
    /// PreviewRenderer draws mock-ups for the hidden --render-previews mode. It is a developer
    /// tool, not app UI, so its literals are not required to be localised.
    static let excludedFiles: Set<String> = ["PreviewRenderer.swift"]
}

/// Keys whose Japanese text is deliberately the same as the English one.
private let identicalInJapanese: Set<String> = ["CPU", "Linux", "Windows", "OK"]

private func loadStrings(_ lproj: URL) -> [String: String]? {
    let file = lproj.appendingPathComponent("Localizable.strings")
    guard let data = try? Data(contentsOf: file),
          let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let strings = plist as? [String: String]
    else { return nil }
    return strings
}

/// The format specifiers in a string, in order. The app uses only %@ and %lld.
private func formatSpecifiers(_ text: String) -> [String] {
    text.matches(of: /%(lld|@)/).map { String($0.output.1) }
}

/// Looks a key up the way the app does, in the Japanese .lproj bundle. The key is built from
/// the interpolated literal, so this also checks that the key Swift generates exists.
private func japanese(_ value: String.LocalizationValue) -> String {
    guard let bundle = Bundle(url: LocalizationPaths.japanese) else { return "(no ja bundle)" }
    return String(localized: value, bundle: bundle, locale: Locale(identifier: "ja"))
}

private func unescape(_ literal: String) -> String {
    literal.replacing("\\\"", with: "\"").replacing("\\\\", with: "\\")
}

/// The plain string literals (no interpolation) that UI calls and String(localized:) take.
private func literals(in source: String) -> [String] {
    let patterns = [
        #"\b(?:Text|Button|Label|Section|Toggle|Picker|Stepper|TextField|ProgressView|LabeledContent|navigationTitle|help|alert)\(\s*"((?:[^"\\\n]|\\.)*)""#,
        #"String\(\s*localized:\s*"((?:[^"\\\n]|\\.)*)""#,
        #"addButton\(\s*withTitle:\s*"((?:[^"\\\n]|\\.)*)""#,
        #"(?:messageText|informativeText)\s*=\s*"((?:[^"\\\n]|\\.)*)""#
    ]
    var found: [String] = []
    for pattern in patterns {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
        let range = NSRange(source.startIndex..., in: source)
        for match in regex.matches(in: source, range: range) {
            guard let captured = Range(match.range(at: 1), in: source) else { continue }
            let literal = String(source[captured])
            if literal.contains("\\(") { continue }
            found.append(unescape(literal))
        }
    }
    return found
}

private func sourceLiterals() -> [(file: String, literal: String)] {
    var result: [(file: String, literal: String)] = []
    for directory in LocalizationPaths.sourceDirectories {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "swift"
            && !LocalizationPaths.excludedFiles.contains(file.lastPathComponent) {
            let source = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            for literal in literals(in: source) {
                result.append((file: file.lastPathComponent, literal: literal))
            }
        }
    }
    return result
}

// MARK: - Files

@Test func englishAndJapaneseStringsFilesParse() {
    #expect(loadStrings(LocalizationPaths.english) != nil)
    #expect(loadStrings(LocalizationPaths.japanese) != nil)
}

@Test func bothLanguagesHaveTheSameKeys() {
    let english = loadStrings(LocalizationPaths.english) ?? [:]
    let japanese = loadStrings(LocalizationPaths.japanese) ?? [:]
    #expect(!english.isEmpty)
    #expect(Set(english.keys) == Set(japanese.keys))
}

@Test func valuesAreNonEmptyAndEnglishValuesEqualTheirKeys() {
    let english = loadStrings(LocalizationPaths.english) ?? [:]
    let japanese = loadStrings(LocalizationPaths.japanese) ?? [:]
    for (key, value) in english {
        #expect(value == key, "English value differs from its key: \(key)")
    }
    for (key, value) in japanese {
        #expect(!value.isEmpty, "Empty Japanese value: \(key)")
    }
}

@Test func formatSpecifiersMatchAcrossLanguages() {
    let english = loadStrings(LocalizationPaths.english) ?? [:]
    let japanese = loadStrings(LocalizationPaths.japanese) ?? [:]
    for (key, value) in japanese {
        #expect(formatSpecifiers(value) == formatSpecifiers(key), "Format mismatch: \(key)")
        #expect(english[key] != nil)
    }
}

@Test func japaneseTextIsTranslatedExceptForAllowedKeys() {
    let japanese = loadStrings(LocalizationPaths.japanese) ?? [:]
    for (key, value) in japanese where !identicalInJapanese.contains(key) {
        #expect(value != key, "Not translated: \(key)")
    }
}

// MARK: - Source scan

@Test func everyPlainUILiteralHasAnEnglishKey() {
    let english = loadStrings(LocalizationPaths.english) ?? [:]
    let found = sourceLiterals()
    #expect(found.count > 40, "The scan found only \(found.count) literals")
    let missing = found.filter { english[$0.literal] == nil }
    #expect(missing.isEmpty, "Missing keys: \(missing.map { "\($0.file): \($0.literal)" })")
}

// MARK: - Keys with values (built the same way as the app's literals)

@Test func modelMessagesWithValuesAreTranslated() {
    let id = "W11"
    let backend = "Apple Virtualization"
    #expect(japanese("'\(id)' is already running.") == "「W11」は既に実行中です。")
    #expect(japanese("Stop '\(id)' before changing its configuration.") == "構成を変更する前に「W11」を停止してください。")
    #expect(japanese("'\(id)' is not inside the VM store and was not deleted.") == "「W11」は仮想マシンの保管場所の中にないため、削除されませんでした。")
    #expect(japanese("\(backend) is not available yet.") == "Apple Virtualization はまだ利用できません。")
}

@Test func configurationLimitMessagesAreTranslated() {
    let cpuLow = 1, cpuHigh = 8
    let memoryLow = 1, memoryHigh = 16
    let diskLow = 16, diskHigh = 2048
    #expect(japanese("CPU must be between \(cpuLow) and \(cpuHigh).") == "CPU は 1 から 8 の間で指定してください。")
    #expect(japanese("Memory must be between \(memoryLow) and \(memoryHigh) GiB.") == "メモリは 1 から 16 GiB の間で指定してください。")
    #expect(japanese("Disk size must be between \(diskLow) and \(diskHigh) GiB.") == "ディスクサイズは 16 から 2,048 GiB の間で指定してください。")
}

@Test func createSheetMessagesWithValuesAreTranslated() {
    let reason = "bad"
    let backend = "Secant Engine"
    let guest = "windows-arm"
    #expect(japanese("Invalid name: \(reason)") == "名前が無効です: bad")
    #expect(japanese("\(backend) is not available for \(guest).") == "Secant Engine は windows-arm では利用できません。")
}

@Test func confirmationAlertsWithNamesAreTranslated() {
    let name = "W11"
    #expect(japanese("Delete \"\(name)\"?") == "「W11」を削除しますか？")
    #expect(japanese("Are you sure you want to restore \"\(name)\"?") == "「W11」を復元してもよろしいですか？")
    #expect(japanese("Are you sure you want to delete \"\(name)\"?") == "「W11」を削除してもよろしいですか？")
}

@Test func deleteAlertButtonsAndMessageAreTranslated() {
    #expect(japanese("Move to Bin") == "ゴミ箱に入れる")
    #expect(japanese("Delete Permanently") == "完全に削除")
    #expect(japanese("Move it to the Bin, or delete it permanently. Permanent deletion cannot be undone.") == "ゴミ箱に入れるか、完全に削除します。完全に削除すると元に戻せません。")
}

@Test func blankDiskAlertIsTranslated() {
    let name = "W11"
    #expect(japanese("\"\(name)\" has no operating system yet") == "「W11」にはまだ OS が入っていません")
    #expect(japanese("Its disk is empty, so there is nothing to start. Choose the installation ISO to install an operating system.") == "ディスクが空なので、起動できるものがありません。インストール用の ISO を選んで OS を入れてください。")
    #expect(japanese("Choose ISO…") == "ISO を選ぶ…")
    #expect(japanese("Start Anyway") == "このまま起動")
}

@Test func countsWithUnitsAreTranslated() {
    let cores = 4
    #expect(japanese("\(cores) cores") == "4 コア")
}

// MARK: - Windows install

@Test func windowsInstallStringsHaveTheirJapanese() {
    let japanese = loadStrings(LocalizationPaths.japanese) ?? [:]
    let expected: [String: String] = [
        "Install Windows automatically": "Windows を自動でインストール",
        "Choose ISO…": "ISO を選ぶ…",
        "Edition": "エディション",
        "Language": "言語",
        "Keyboard": "キーボード",
        "Japanese (JIS)": "日本語（JIS）",
        "US": "英語（US）",
        "User name": "ユーザー名",
        "Password": "パスワード",
        "Confirm password": "パスワード（確認）",
        "Computer name": "コンピューター名",
        "Passwords do not match": "パスワードが一致しません",
        "This ISO has no Windows installation image": "この ISO には Windows のインストールイメージがありません",
        "Reading ISO…": "ISO を読み込み中…",
        "The password is used only during installation and is not saved.": "パスワードはインストール中だけ使い、保存しません。",
    ]
    for (key, value) in expected {
        #expect(japanese[key] == value, "Japanese text differs for: \(key)")
    }
}
