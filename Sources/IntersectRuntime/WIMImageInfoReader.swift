// Reads the image list of a Windows Imaging file (install.wim / install.esd) from its XML resource.
//
// Layout used (WIM header, little-endian, as documented for wimlib and Microsoft's WIM format):
// - 0x00: magic "MSWIM\0\0\0"
// - 0x48: xml_data resource header, 24 bytes: 7 bytes size, 1 byte flags, 8 bytes offset,
//   8 bytes original size. The XML is stored uncompressed when the flags lack 0x04.

import Foundation

/// One edition (image) inside a Windows install image.
public struct WindowsImageInfo: Sendable, Equatable {
    public var index: Int
    public var name: String
    public var displayName: String?
    /// The `<ARCH>` value: 0 x86, 9 x64, 12 arm64.
    public var architecture: Int?
    public var languages: [String]
    public var defaultLanguage: String?

    public init(
        index: Int,
        name: String,
        displayName: String? = nil,
        architecture: Int? = nil,
        languages: [String] = [],
        defaultLanguage: String? = nil
    ) {
        self.index = index
        self.name = name
        self.displayName = displayName
        self.architecture = architecture
        self.languages = languages
        self.defaultLanguage = defaultLanguage
    }
}

public enum WIMImageInfoError: Error, Equatable {
    /// The file does not start with the MSWIM magic.
    case notAWIM
    /// The file ends before the data the header points to.
    case truncated
    /// The XML resource is compressed or otherwise not readable without decompression.
    case unsupportedFormat
    /// The XML is not UTF-16 text or does not have the expected `<WIM>` / `<IMAGE>` structure.
    case malformedXML
}

public enum WIMImageInfoReader {
    private static let magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    private static let xmlResourceHeaderOffset: UInt64 = 0x48
    private static let resourceHeaderLength = 24
    private static let compressedFlag: UInt8 = 0x04
    /// The XML of a real image is a few hundred kilobytes; anything larger is not a WIM header we recognise.
    private static let maximumXMLLength: UInt64 = 64 * 1024 * 1024

    /// Returns the images listed in the WIM XML, sorted by index.
    public static func images(fromWIMHeaderAndXML handle: FileHandle) throws -> [WindowsImageInfo] {
        try handle.seek(toOffset: 0)
        let header = [UInt8](try readExactly(handle, count: Int(xmlResourceHeaderOffset) + resourceHeaderLength))
        guard Array(header[0..<magic.count]) == magic else { throw WIMImageInfoError.notAWIM }

        let resource = Array(header[Int(xmlResourceHeaderOffset)..<(Int(xmlResourceHeaderOffset) + resourceHeaderLength)])
        let size = littleEndianValue(resource[0..<7])
        let flags = resource[7]
        let offset = littleEndianValue(resource[8..<16])
        let originalSize = littleEndianValue(resource[16..<24])
        guard flags & compressedFlag == 0, originalSize == size else {
            throw WIMImageInfoError.unsupportedFormat
        }
        guard size <= maximumXMLLength else { throw WIMImageInfoError.malformedXML }

        try handle.seek(toOffset: offset)
        let payload = try readExactly(handle, count: Int(size))
        let xml = try decodeUTF16(payload)
        return try parseImages(fromXML: xml)
    }

    // MARK: - Binary

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw WIMImageInfoError.truncated
            }
            data.append(chunk)
        }
        return data
    }

    private static func littleEndianValue(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    // MARK: - XML

    /// Decodes UTF-16LE, dropping the BOM when present. An XML declaration is removed so the
    /// text can be parsed as an in-memory string.
    private static func decodeUTF16(_ payload: Data) throws -> String {
        var bytes = payload
        if bytes.count >= 2, bytes[bytes.startIndex] == 0xFF, bytes[bytes.startIndex + 1] == 0xFE {
            bytes = bytes.dropFirst(2)
        }
        guard bytes.count % 2 == 0, var text = String(data: bytes, encoding: .utf16LittleEndian) else {
            throw WIMImageInfoError.malformedXML
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        if text.hasPrefix("<?xml"), let end = text.range(of: "?>") {
            text = String(text[end.upperBound...])
        }
        return text
    }

    private static func parseImages(fromXML xml: String) throws -> [WindowsImageInfo] {
        let document: XMLDocument
        do {
            document = try XMLDocument(xmlString: xml, options: [])
        } catch {
            throw WIMImageInfoError.malformedXML
        }
        guard let root = document.rootElement(), root.name == "WIM" else {
            throw WIMImageInfoError.malformedXML
        }
        let images = try root.elements(forName: "IMAGE").map(parseImage)
        return images.sorted { $0.index < $1.index }
    }

    private static func parseImage(_ element: XMLElement) throws -> WindowsImageInfo {
        guard let indexText = element.attribute(forName: "INDEX")?.stringValue,
              let index = Int(indexText.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            throw WIMImageInfoError.malformedXML
        }
        let name = childText(element, "NAME") ?? childText(element, "DISPLAYNAME") ?? ""
        let displayName = childText(element, "DISPLAYNAME")

        var architecture: Int?
        var languages: [String] = []
        var defaultLanguage: String?
        if let windows = element.elements(forName: "WINDOWS").first {
            architecture = childText(windows, "ARCH").flatMap { Int($0) }
            if let languageElement = windows.elements(forName: "LANGUAGES").first {
                languages = languageElement.elements(forName: "LANGUAGE").compactMap { trimmedText($0) }
                defaultLanguage = childText(languageElement, "DEFAULT")
            }
        }
        return WindowsImageInfo(
            index: index,
            name: name,
            displayName: displayName,
            architecture: architecture,
            languages: languages,
            defaultLanguage: defaultLanguage
        )
    }

    private static func childText(_ element: XMLElement, _ name: String) -> String? {
        element.elements(forName: name).first.flatMap(trimmedText)
    }

    /// The trimmed text of an element, or nil when it is empty.
    private static func trimmedText(_ element: XMLElement) -> String? {
        let text = (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
