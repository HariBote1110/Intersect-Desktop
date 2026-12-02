import Foundation

// The third-party licence list shown in the app's Settings. The manifest and the licence texts are
// packaged in the app bundle under Licenses/ (see Packaging/Licenses/manifest.json).

/// The language of the text the licence screen shows. Japanese is used only when it is the first
/// preferred language; everything else falls back to English.
public enum LicenceLanguage: Sendable, Equatable {
    case english
    case japanese

    /// Japanese when the first preferred language is Japanese (`ja`, `ja-JP`, `ja_JP`), otherwise English.
    public init(preferred: [String]) {
        guard let first = preferred.first else {
            self = .english
            return
        }
        let primary = first.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        self = primary == "ja" ? .japanese : .english
    }

    /// The language the user's system prefers.
    public static var system: LicenceLanguage {
        LicenceLanguage(preferred: Locale.preferredLanguages)
    }

    /// The key used in the manifest's text maps.
    var code: String {
        switch self {
        case .english: "en"
        case .japanese: "ja"
        }
    }
}

/// One third-party component, as listed in manifest.json.
public struct LicenceComponent: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    /// An SPDX licence expression, for example "BSD-3-Clause".
    public let licence: String
    public let homepage: URL?
    /// Licence text files, relative to the component's folder. They are shown in this order.
    public let files: [String]

    private let usageTexts: [String: String]
    private let noticeTexts: [String: String]?
    private let sourceOfferTexts: [String: String]?

    private enum CodingKeys: String, CodingKey {
        case id, name, version, licence, homepage, usage, notice, sourceOffer, files
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decode(String.self, forKey: .version)
        licence = try container.decode(String.self, forKey: .licence)
        homepage = try container.decodeIfPresent(String.self, forKey: .homepage).flatMap { URL(string: $0) }
        files = try container.decode([String].self, forKey: .files)
        usageTexts = try container.decode([String: String].self, forKey: .usage)
        noticeTexts = try container.decodeIfPresent([String: String].self, forKey: .notice)
        sourceOfferTexts = try container.decodeIfPresent([String: String].self, forKey: .sourceOffer)
    }

    /// What the component is used for, in the given language.
    public func usage(in language: LicenceLanguage) -> String? {
        LicenceLanguage.localised(usageTexts, in: language)
    }

    /// A notice the licence requires to be shown with the texts, or nil.
    public func notice(in language: LicenceLanguage) -> String? {
        LicenceLanguage.localised(noticeTexts, in: language)
    }

    /// Where the corresponding source and any modifications can be found, or nil.
    public func sourceOffer(in language: LicenceLanguage) -> String? {
        LicenceLanguage.localised(sourceOfferTexts, in: language)
    }
}

extension LicenceLanguage {
    /// The text for `language`, falling back to English. Empty values count as missing.
    static func localised(_ values: [String: String]?, in language: LicenceLanguage) -> String? {
        guard let values else { return nil }
        if language == .japanese, let japanese = values[LicenceLanguage.japanese.code], !japanese.isEmpty {
            return japanese
        }
        guard let english = values[LicenceLanguage.english.code], !english.isEmpty else { return nil }
        return english
    }
}

public enum LicenceCatalogueError: Error, Equatable {
    /// The Licenses folder, or its manifest.json, is not in the bundle.
    case manifestMissing(URL)
    /// manifest.json is not valid JSON or does not have the expected shape.
    case manifestUnreadable(String)
    /// schemaVersion is not 1 (nil when it is absent).
    case unsupportedSchemaVersion(Int?)
    case invalidComponentID(String)
    case duplicateComponentID(String)
    case noLicenceFiles(String)
    /// A licence file path that is absolute or leaves the component's folder.
    case invalidFileName(String)
    case textMissing(componentID: String, file: String)
    case textUnreadable(componentID: String, file: String)
}

/// The components in manifest order, and the folder their licence texts are read from.
public struct LicenceCatalogue: Sendable, Equatable {
    /// Put between the texts of a component's files.
    public static let separator = "\n\n" + String(repeating: "-", count: 72) + "\n\n"

    /// The Licenses folder. Each component's texts are in `baseURL/<id>/`.
    public let baseURL: URL
    public let components: [LicenceComponent]

    init(baseURL: URL, components: [LicenceComponent]) {
        self.baseURL = baseURL
        self.components = components
    }

    /// Reads and checks `directory/manifest.json`. Throws a `LicenceCatalogueError` for any problem.
    public static func load(from directory: URL) throws -> LicenceCatalogue {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.fileExists(atPath: manifestURL.path)
        else {
            throw LicenceCatalogueError.manifestMissing(directory)
        }
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw LicenceCatalogueError.manifestUnreadable(error.localizedDescription)
        }
        return try decode(data, baseURL: directory)
    }

    /// Decodes manifest data. The schema version is checked before anything else, so a newer
    /// manifest produces `unsupportedSchemaVersion` rather than a decoding error.
    public static func decode(_ data: Data, baseURL: URL) throws -> LicenceCatalogue {
        let decoder = JSONDecoder()
        let probe: SchemaProbe
        do {
            probe = try decoder.decode(SchemaProbe.self, from: data)
        } catch {
            throw LicenceCatalogueError.manifestUnreadable(String(describing: error))
        }
        guard probe.schemaVersion == 1 else {
            throw LicenceCatalogueError.unsupportedSchemaVersion(probe.schemaVersion)
        }
        let manifest: Manifest
        do {
            manifest = try decoder.decode(Manifest.self, from: data)
        } catch {
            throw LicenceCatalogueError.manifestUnreadable(String(describing: error))
        }
        try validate(manifest.components)
        return LicenceCatalogue(baseURL: baseURL, components: manifest.components)
    }

    /// The components whose name contains `query`, ignoring case and accents, in manifest order.
    /// An empty or blank query returns every component.
    public func components(matching query: String) -> [LicenceComponent] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return components }
        return components.filter { $0.name.localizedStandardContains(trimmed) }
    }

    /// The component's licence texts joined in file order, separated by `separator`.
    public func text(for component: LicenceComponent) throws -> String {
        var parts: [String] = []
        for file in component.files {
            let url = baseURL
                .appendingPathComponent(component.id, isDirectory: true)
                .appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LicenceCatalogueError.textMissing(componentID: component.id, file: file)
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw LicenceCatalogueError.textUnreadable(componentID: component.id, file: file)
            }
            parts.append(String(decoding: data, as: UTF8.self))
        }
        return parts.joined(separator: Self.separator)
    }

    // MARK: - Validation

    private static func validate(_ components: [LicenceComponent]) throws {
        var seen = Set<String>()
        for component in components {
            guard isValidID(component.id) else {
                throw LicenceCatalogueError.invalidComponentID(component.id)
            }
            guard seen.insert(component.id).inserted else {
                throw LicenceCatalogueError.duplicateComponentID(component.id)
            }
            guard !component.files.isEmpty else {
                throw LicenceCatalogueError.noLicenceFiles(component.id)
            }
            for file in component.files where !isSafeRelativePath(file) {
                throw LicenceCatalogueError.invalidFileName(file)
            }
        }
    }

    /// Lowercase letters, digits and hyphens. The id is also the folder name.
    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "-"
        }
    }

    /// A relative path inside the component's folder: no leading slash, no backslash, no empty or `..` part.
    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
        }
    }
}

// MARK: - Manifest decoding

private struct SchemaProbe: Decodable {
    let schemaVersion: Int?
}

private struct Manifest: Decodable {
    let components: [LicenceComponent]
}
