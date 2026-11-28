// Tests for WIMImageInfoReader: the image list read from the XML resource of a WIM header.
// The WIM is synthetic: a 208-byte header whose XML resource follows it, UTF-16LE with a BOM.

import Foundation
import Testing
@testable import IntersectRuntime

/// One `<IMAGE>` entry of the synthetic XML. Optional fields are left out when nil.
private struct SyntheticImage {
    var index: Int
    var name: String?
    var displayName: String?
    var architecture: Int?
    var languages: [String] = []
    var defaultLanguage: String?
}

/// Builds the XML document the way a WIM stores it: a UTF-16LE BOM followed by the text.
private func utf16LEWithBOM(_ text: String) -> Data {
    var data = Data([0xFF, 0xFE])
    for unit in text.utf16 {
        data.append(UInt8(unit & 0xFF))
        data.append(UInt8(unit >> 8))
    }
    return data
}

private func imageXML(_ image: SyntheticImage) -> String {
    var lines = ["<IMAGE INDEX=\"\(image.index)\">"]
    if let name = image.name { lines.append("<NAME>\(name)</NAME>") }
    if let displayName = image.displayName { lines.append("<DISPLAYNAME>\(displayName)</DISPLAYNAME>") }
    lines.append("<WINDOWS>")
    if let architecture = image.architecture { lines.append("<ARCH>\(architecture)</ARCH>") }
    if !image.languages.isEmpty || image.defaultLanguage != nil {
        lines.append("<LANGUAGES>")
        for language in image.languages { lines.append("<LANGUAGE>\(language)</LANGUAGE>") }
        if let defaultLanguage = image.defaultLanguage { lines.append("<DEFAULT>\(defaultLanguage)</DEFAULT>") }
        lines.append("</LANGUAGES>")
    }
    lines.append("</WINDOWS>")
    lines.append("</IMAGE>")
    return lines.joined(separator: "\n")
}

private func xmlDocument(_ images: [SyntheticImage]) -> String {
    let body = images.map(imageXML).joined(separator: "\n")
    return "<WIM>\n<TOTALBYTES>1</TOTALBYTES>\n\(body)\n</WIM>"
}

/// A little-endian integer of `byteCount` bytes.
private func littleEndian(_ value: UInt64, byteCount: Int) -> [UInt8] {
    (0..<byteCount).map { UInt8((value >> (8 * UInt64($0))) & 0xFF) }
}

/// A 208-byte WIM header whose XML resource header points just past the header.
/// `resourceFlags` is the top byte of the resource header (0x04 means compressed).
private func wimBytes(xmlPayload: Data, resourceFlags: UInt8 = 0) -> Data {
    var header = [UInt8](repeating: 0, count: 208)
    let magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    header.replaceSubrange(0..<8, with: magic)
    header.replaceSubrange(8..<12, with: littleEndian(208, byteCount: 4))
    // The XML resource header sits at 0x48: 7 bytes of size, 1 byte of flags, 8 bytes of offset,
    // 8 bytes of original size.
    let size = UInt64(xmlPayload.count) | (UInt64(resourceFlags) << 56)
    var resource: [UInt8] = []
    resource += littleEndian(size, byteCount: 8)
    resource += littleEndian(208, byteCount: 8)
    resource += littleEndian(UInt64(xmlPayload.count), byteCount: 8)
    header.replaceSubrange(0x48..<0x60, with: resource)
    return Data(header) + xmlPayload
}

/// Writes `wim` to a fresh temporary file and returns its URL.
private func writeWIM(_ wim: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("WIMImageInfoReaderTests-\(UUID().uuidString).wim")
    try wim.write(to: url)
    return url
}

private func readImages(from url: URL) throws -> [WindowsImageInfo] {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    return try WIMImageInfoReader.images(fromWIMHeaderAndXML: handle)
}

@Suite("WIMImageInfoReader")
struct WIMImageInfoReaderTests {
    @Test("reads every image with its name, architecture and languages")
    func readsMultipleImages() throws {
        let xml = xmlDocument([
            SyntheticImage(
                index: 1,
                name: "Windows 11 Home",
                displayName: "Windows 11 Home",
                architecture: 12,
                languages: ["en-US", "ja-JP"],
                defaultLanguage: "en-US"
            ),
            SyntheticImage(
                index: 2,
                name: "Windows 11 Pro",
                displayName: "Windows 11 Pro",
                architecture: 12,
                languages: ["en-US"],
                defaultLanguage: "en-US"
            )
        ])
        let url = try writeWIM(wimBytes(xmlPayload: utf16LEWithBOM(xml)))
        defer { try? FileManager.default.removeItem(at: url) }

        let images = try readImages(from: url)

        #expect(images == [
            WindowsImageInfo(
                index: 1,
                name: "Windows 11 Home",
                displayName: "Windows 11 Home",
                architecture: 12,
                languages: ["en-US", "ja-JP"],
                defaultLanguage: "en-US"
            ),
            WindowsImageInfo(
                index: 2,
                name: "Windows 11 Pro",
                displayName: "Windows 11 Pro",
                architecture: 12,
                languages: ["en-US"],
                defaultLanguage: "en-US"
            )
        ])
    }

    @Test("missing optional fields come back as nil or empty")
    func missingOptionalFields() throws {
        let xml = xmlDocument([
            SyntheticImage(index: 3, name: "Windows 11 Education")
        ])
        let url = try writeWIM(wimBytes(xmlPayload: utf16LEWithBOM(xml)))
        defer { try? FileManager.default.removeItem(at: url) }

        let images = try readImages(from: url)

        #expect(images == [
            WindowsImageInfo(
                index: 3,
                name: "Windows 11 Education",
                displayName: nil,
                architecture: nil,
                languages: [],
                defaultLanguage: nil
            )
        ])
    }

    @Test("a WIM without images yields an empty list")
    func noImages() throws {
        let url = try writeWIM(wimBytes(xmlPayload: utf16LEWithBOM(xmlDocument([]))))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(try readImages(from: url).isEmpty)
    }

    @Test("a file without the MSWIM magic is rejected")
    func rejectsBadMagic() throws {
        var wim = wimBytes(xmlPayload: utf16LEWithBOM(xmlDocument([])))
        wim.replaceSubrange(0..<8, with: Data("NOTAWIM!".utf8))
        let url = try writeWIM(wim)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: WIMImageInfoError.notAWIM) {
            try readImages(from: url)
        }
    }

    @Test("a compressed XML resource is unsupported")
    func rejectsCompressedResource() throws {
        let url = try writeWIM(wimBytes(
            xmlPayload: utf16LEWithBOM(xmlDocument([SyntheticImage(index: 1, name: "X")])),
            resourceFlags: 0x04
        ))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: WIMImageInfoError.unsupportedFormat) {
            try readImages(from: url)
        }
    }
}
