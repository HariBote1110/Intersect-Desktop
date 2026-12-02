import Foundation
import Testing
@testable import IntersectAppModel

// MARK: - Fixtures

/// A temporary Licenses folder with the given manifest text and licence files.
/// `files` maps a path relative to the folder (for example "angle/LICENSE.txt") to its text.
/// As in the shipped manifest, a component's `files` are relative to its own `<id>/` folder.
private func makeLicenceFolder(manifest: String, files: [String: String] = [:]) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LicenceCatalogueTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(manifest.utf8).write(to: root.appendingPathComponent("manifest.json"))
    for (path, text) in files {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    return root
}

private let threeComponentManifest = """
{
  "schemaVersion": 1,
  "components": [
    {
      "id": "intersect",
      "name": "Intersect",
      "version": "0.1.0",
      "licence": "GPL-3.0-only",
      "usage": { "en": "The app itself", "ja": "アプリ本体" },
      "sourceOffer": { "en": "This is the source.", "ja": "これがソースです。" },
      "files": ["LICENSE.txt"]
    },
    {
      "id": "angle",
      "name": "ANGLE",
      "version": "WebKit ed78ab6e",
      "licence": "BSD-3-Clause",
      "homepage": "https://chromium.googlesource.com/angle/angle",
      "usage": { "en": "3D renderer", "ja": "3D 描画" },
      "notice": { "en": "Required notice.", "ja": "必須の表示。" },
      "files": ["LICENSE.txt", "xxhash-LICENSE.txt"]
    },
    {
      "id": "zlib",
      "name": "zlib",
      "version": "1.3",
      "licence": "Zlib",
      "usage": { "en": "Compression" },
      "files": ["LICENSE.txt"]
    }
  ]
}
"""

private let threeComponentFiles: [String: String] = [
    "intersect/LICENSE.txt": "GPL text",
    "angle/LICENSE.txt": "ANGLE licence",
    "angle/xxhash-LICENSE.txt": "xxHash licence",
    "zlib/LICENSE.txt": "zlib licence"
]

// MARK: - Decoding

@Test func decodesEveryField() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)
    let angle = try #require(catalogue.components.first { $0.id == "angle" })

    #expect(angle.name == "ANGLE")
    #expect(angle.version == "WebKit ed78ab6e")
    #expect(angle.licence == "BSD-3-Clause")
    #expect(angle.homepage == URL(string: "https://chromium.googlesource.com/angle/angle"))
    #expect(angle.files == ["LICENSE.txt", "xxhash-LICENSE.txt"])
    #expect(angle.usage(in: .english) == "3D renderer")
    #expect(angle.notice(in: .english) == "Required notice.")
    #expect(angle.sourceOffer(in: .english) == nil)
}

@Test func optionalFieldsMayBeAbsent() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)
    let zlib = try #require(catalogue.components.first { $0.id == "zlib" })

    #expect(zlib.homepage == nil)
    #expect(zlib.notice(in: .english) == nil)
    #expect(zlib.sourceOffer(in: .english) == nil)
}

@Test func componentsKeepTheirFileOrder() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)

    #expect(catalogue.components.map(\.id) == ["intersect", "angle", "zlib"])
}

@Test func unknownFutureFieldsAreIgnored() throws {
    let manifest = """
    {
      "schemaVersion": 1,
      "generatedBy": "a future tool",
      "components": [
        {
          "id": "zlib",
          "name": "zlib",
          "version": "1.3",
          "licence": "Zlib",
          "usage": { "en": "Compression" },
          "files": ["LICENSE.txt"],
          "checksum": "abc123",
          "tags": [1, 2, 3]
        }
      ]
    }
    """
    let root = try makeLicenceFolder(manifest: manifest, files: ["zlib/LICENSE.txt": "zlib licence"])
    let catalogue = try LicenceCatalogue.load(from: root)

    #expect(catalogue.components.map(\.id) == ["zlib"])
}

// MARK: - Errors

@Test func rejectsAnotherSchemaVersion() throws {
    let manifest = #"{ "schemaVersion": 2, "components": [] }"#
    let root = try makeLicenceFolder(manifest: manifest)

    #expect(throws: LicenceCatalogueError.unsupportedSchemaVersion(2)) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func rejectsManifestWithoutSchemaVersion() throws {
    let root = try makeLicenceFolder(manifest: #"{ "components": [] }"#)

    #expect(throws: LicenceCatalogueError.unsupportedSchemaVersion(nil)) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func rejectsDuplicateComponentIDs() throws {
    let manifest = """
    {
      "schemaVersion": 1,
      "components": [
        { "id": "zlib", "name": "zlib", "version": "1", "licence": "Zlib", "usage": { "en": "a" }, "files": ["zlib/a.txt"] },
        { "id": "zlib", "name": "zlib", "version": "2", "licence": "Zlib", "usage": { "en": "b" }, "files": ["zlib/b.txt"] }
      ]
    }
    """
    let root = try makeLicenceFolder(manifest: manifest)

    #expect(throws: LicenceCatalogueError.duplicateComponentID("zlib")) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func rejectsIDsOutsideTheAllowedCharacters() throws {
    let manifest = """
    {
      "schemaVersion": 1,
      "components": [
        { "id": "Not/Allowed", "name": "x", "version": "1", "licence": "MIT", "usage": { "en": "a" }, "files": ["a.txt"] }
      ]
    }
    """
    let root = try makeLicenceFolder(manifest: manifest)

    #expect(throws: LicenceCatalogueError.invalidComponentID("Not/Allowed")) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func rejectsFilesOutsideTheComponentFolder() throws {
    let manifest = """
    {
      "schemaVersion": 1,
      "components": [
        { "id": "zlib", "name": "zlib", "version": "1", "licence": "Zlib", "usage": { "en": "a" }, "files": ["../secret.txt"] }
      ]
    }
    """
    let root = try makeLicenceFolder(manifest: manifest)

    #expect(throws: LicenceCatalogueError.invalidFileName("../secret.txt")) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func missingFolderIsATypedError() {
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent("no-such-licences-\(UUID().uuidString)", isDirectory: true)

    #expect(throws: LicenceCatalogueError.manifestMissing(missing)) {
        try LicenceCatalogue.load(from: missing)
    }
}

@Test func malformedManifestIsATypedError() throws {
    let root = try makeLicenceFolder(manifest: "{ not json")

    #expect(throws: LicenceCatalogueError.self) {
        try LicenceCatalogue.load(from: root)
    }
}

@Test func missingLicenceFileIsATypedError() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: ["intersect/LICENSE.txt": "GPL text"])
    let catalogue = try LicenceCatalogue.load(from: root)
    let angle = try #require(catalogue.components.first { $0.id == "angle" })

    #expect(throws: LicenceCatalogueError.textMissing(componentID: "angle", file: "LICENSE.txt")) {
        try catalogue.text(for: angle)
    }
}

// MARK: - Language choice

@Test func japanesePreferredLanguageSelectsJapanese() {
    #expect(LicenceLanguage(preferred: ["ja-JP", "en-US"]) == .japanese)
    #expect(LicenceLanguage(preferred: ["ja"]) == .japanese)
}

@Test func otherOrEmptyPreferredLanguagesSelectEnglish() {
    #expect(LicenceLanguage(preferred: ["en-US", "ja-JP"]) == .english)
    #expect(LicenceLanguage(preferred: ["fr-FR"]) == .english)
    #expect(LicenceLanguage(preferred: []) == .english)
}

@Test func usageFallsBackToEnglishWhenTheLanguageIsMissing() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)
    let zlib = try #require(catalogue.components.first { $0.id == "zlib" })
    let angle = try #require(catalogue.components.first { $0.id == "angle" })

    // zlib has only an English usage, so the Japanese choice falls back to it.
    #expect(zlib.usage(in: .japanese) == "Compression")
    #expect(angle.usage(in: .japanese) == "3D 描画")
    #expect(angle.notice(in: .japanese) == "必須の表示。")
}

// MARK: - Texts

@Test func textJoinsTheFilesInOrderWithASeparatorLine() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)
    let angle = try #require(catalogue.components.first { $0.id == "angle" })

    let text = try catalogue.text(for: angle)

    #expect(text.hasPrefix("ANGLE licence"))
    #expect(text.hasSuffix("xxHash licence"))
    let parts = text.components(separatedBy: LicenceCatalogue.separator)
    #expect(parts == ["ANGLE licence", "xxHash licence"])
}

@Test func singleFileTextIsReturnedUnchanged() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)
    let zlib = try #require(catalogue.components.first { $0.id == "zlib" })

    #expect(try catalogue.text(for: zlib) == "zlib licence")
}

// MARK: - Search

@Test func searchMatchesNamesWithoutCaseSensitivity() throws {
    let root = try makeLicenceFolder(manifest: threeComponentManifest, files: threeComponentFiles)
    let catalogue = try LicenceCatalogue.load(from: root)

    #expect(catalogue.components(matching: "ANG").map(\.id) == ["angle"])
    #expect(catalogue.components(matching: "  ").map(\.id) == ["intersect", "angle", "zlib"])
    #expect(catalogue.components(matching: "no such name").isEmpty)
}
