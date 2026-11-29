import Foundation
import Testing

// Checks for the colour I-beam cursor in Packaging/GuestTools: the committed .cur, the generator
// that makes it, and the install steps that apply it. Windows' default I-beam is a monochrome
// cursor, which viogpudo's hardware cursor refuses, so the shipped one is a 32-bit cursor.

private enum IBeamPaths {
    /// The repository root, found from this file's location in Tests/IntersectAppModelTests.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    static let guestTools = root.appendingPathComponent("Packaging/GuestTools", isDirectory: true)
    static let cursor = guestTools.appendingPathComponent("cursors/intersect-ibeam.cur")
    static let applyScript = guestTools.appendingPathComponent("display/set-ibeam-cursor.ps1")
    static let installScript = guestTools.appendingPathComponent("install.cmd")
    static let generator = root.appendingPathComponent("scripts/make-ibeam-cursor.py")
}

/// One image of a .cur file, with its pixels as BGRA, top row first.
private struct CursorEntry {
    let width: Int
    let height: Int
    let hotspotX: Int
    let hotspotY: Int
    let bitsPerPixel: Int
    let pixels: [UInt8]

    /// The pixel at (x, y) as (red, green, blue, alpha).
    func rgba(x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let i = (y * width + x) * 4
        return (pixels[i + 2], pixels[i + 1], pixels[i], pixels[i + 3])
    }
}

private func little16(_ bytes: [UInt8], _ offset: Int) -> Int {
    Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
}

private func little32(_ bytes: [UInt8], _ offset: Int) -> Int {
    little16(bytes, offset) | little16(bytes, offset + 2) << 16
}

/// Parses a .cur file whose images are BMPs. Returns the cursor type and the entries, or nil when
/// the layout is not the one written by scripts/make-ibeam-cursor.py.
private func parseCursor(_ bytes: [UInt8]) -> (type: Int, entries: [CursorEntry])? {
    guard bytes.count >= 6 else { return nil }
    let type = little16(bytes, 2)
    let count = little16(bytes, 4)
    var entries: [CursorEntry] = []
    for index in 0..<count {
        let base = 6 + 16 * index
        guard base + 16 <= bytes.count else { return nil }
        let width = bytes[base] == 0 ? 256 : Int(bytes[base])
        let height = bytes[base + 1] == 0 ? 256 : Int(bytes[base + 1])
        let hotspotX = little16(bytes, base + 4)
        let hotspotY = little16(bytes, base + 6)
        let offset = little32(bytes, base + 12)
        guard offset + 40 <= bytes.count, little32(bytes, offset) == 40 else { return nil }
        let bitsPerPixel = little16(bytes, offset + 14)
        let rowBytes = width * 4
        guard offset + 40 + rowBytes * height <= bytes.count else { return nil }
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        for fileRow in 0..<height {
            // BMP rows are stored bottom-up.
            let source = offset + 40 + fileRow * rowBytes
            let target = (height - 1 - fileRow) * rowBytes
            for column in 0..<rowBytes {
                pixels[target + column] = bytes[source + column]
            }
        }
        entries.append(CursorEntry(
            width: width,
            height: height,
            hotspotX: hotspotX,
            hotspotY: hotspotY,
            bitsPerPixel: bitsPerPixel,
            pixels: pixels
        ))
    }
    return (type, entries)
}

@Test func committedCursorHasThe32And48And64PixelImages() throws {
    let bytes = [UInt8](try Data(contentsOf: IBeamPaths.cursor))
    let parsed = try #require(parseCursor(bytes))
    #expect(little16(bytes, 0) == 0)
    #expect(parsed.type == 2)
    #expect(parsed.entries.map(\.width) == [32, 48, 64])
    #expect(parsed.entries.map(\.height) == [32, 48, 64])
}

@Test func committedCursorImagesAreColourImagesWithAHotspotOnAnOpaquePixel() throws {
    let bytes = [UInt8](try Data(contentsOf: IBeamPaths.cursor))
    let parsed = try #require(parseCursor(bytes))
    for entry in parsed.entries {
        #expect(entry.bitsPerPixel == 32)
        #expect(entry.hotspotX >= 0 && entry.hotspotX < entry.width)
        #expect(entry.hotspotY >= 0 && entry.hotspotY < entry.height)
        #expect(entry.rgba(x: entry.hotspotX, y: entry.hotspotY).3 == 255)
    }
}

@Test func committedCursorImagesHaveOpaqueWhiteAndBlackAndTransparentCorners() throws {
    let bytes = [UInt8](try Data(contentsOf: IBeamPaths.cursor))
    let parsed = try #require(parseCursor(bytes))
    for entry in parsed.entries {
        var hasWhite = false
        var hasBlack = false
        for y in 0..<entry.height {
            for x in 0..<entry.width {
                let (r, g, b, a) = entry.rgba(x: x, y: y)
                guard a == 255 else { continue }
                if r == 255 && g == 255 && b == 255 { hasWhite = true }
                if r == 0 && g == 0 && b == 0 { hasBlack = true }
            }
        }
        #expect(hasWhite)
        #expect(hasBlack)
        let corners = [
            (0, 0),
            (entry.width - 1, 0),
            (0, entry.height - 1),
            (entry.width - 1, entry.height - 1),
        ]
        for (x, y) in corners {
            #expect(entry.rgba(x: x, y: y).3 == 0)
        }
    }
}

@Test func generatorReproducesTheCommittedCursorBytes() throws {
    let out = FileManager.default.temporaryDirectory
        .appendingPathComponent("intersect-ibeam-\(UUID().uuidString).cur")
    defer { try? FileManager.default.removeItem(at: out) }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", IBeamPaths.generator.path, "--out", out.path]
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        print("skipped: could not start python3 (\(error))")
        return
    }
    let errorText = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    if process.terminationStatus == 127 {
        print("skipped: python3 is not installed")
        return
    }
    #expect(process.terminationStatus == 0, "generator failed: \(errorText)")
    let generated = try Data(contentsOf: out)
    let committed = try Data(contentsOf: IBeamPaths.cursor)
    #expect(generated == committed)
}

@Test func installScriptAppliesTheIBeamAfterTheHWCursorStep() throws {
    let text = try String(contentsOf: IBeamPaths.installScript, encoding: .utf8)
    let lines = text.components(separatedBy: "\r\n")
    let hwcursor = try #require(lines.firstIndex(of: "call :hwcursor"))
    let step = try #require(lines.firstIndex(of: "call :ibeam"))
    #expect(step > hwcursor)
    #expect(lines.contains(":ibeam"))
    #expect(lines.contains(#"call :report "set colour I-beam cursor" %errorlevel%"#))
    #expect(lines.contains { $0.contains("set-ibeam-cursor.ps1") && $0.contains("-File") })
}

@Test func ibeamScriptIsASCIIAndSetsTheCurrentAndDefaultUser() throws {
    let bytes = [UInt8](try Data(contentsOf: IBeamPaths.applyScript))
    #expect(bytes.allSatisfy { $0 < 0x80 })
    let text = String(decoding: bytes, as: UTF8.self)
    for token in [
        "IBeam",
        #"Control Panel\Cursors"#,
        #"Users\Default\NTUSER.DAT"#,
    ] {
        #expect(text.contains(token))
    }
    #expect(text.contains("0x0057") || text.contains("SPI_SETCURSORS"))
}
