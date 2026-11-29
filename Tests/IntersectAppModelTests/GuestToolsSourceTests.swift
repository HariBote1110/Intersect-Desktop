import Foundation
import Testing

// Checks for the hand-written guest-tools sources in scripts/guest-tools, which
// scripts/build-guest-tools.sh copies into Packaging/GuestTools. The sources must match the committed
// output byte for byte, and the build script must not write install.cmd itself.

private enum GuestToolsSourcePaths {
    /// The repository root, found from this file's location in Tests/IntersectAppModelTests.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    static let sources = root.appendingPathComponent("scripts/guest-tools", isDirectory: true)
    static let packaged = root.appendingPathComponent("Packaging/GuestTools", isDirectory: true)
    static let buildScript = root.appendingPathComponent("scripts/build-guest-tools.sh")
}

/// Every regular file under scripts/guest-tools, as paths relative to it, sorted.
private func sourceFiles() -> [String] {
    let base = GuestToolsSourcePaths.sources.path
    guard let enumerator = FileManager.default.enumerator(atPath: base) else { return [] }
    var files: [String] = []
    for case let relative as String in enumerator {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base + "/" + relative, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { continue }
        files.append(relative)
    }
    return files.sorted()
}

@Test func everyGuestToolsSourceIsByteIdenticalToItsPackagedFile() throws {
    let files = sourceFiles()
    #expect(files.contains("install.cmd"))
    #expect(files.contains("display/enable-hwcursor.ps1"))
    #expect(files.contains("display/set-ibeam-cursor.ps1"))
    for relative in files {
        let source = try Data(contentsOf: GuestToolsSourcePaths.sources.appendingPathComponent(relative))
        let packaged = try Data(contentsOf: GuestToolsSourcePaths.packaged.appendingPathComponent(relative))
        #expect(source == packaged, "\(relative) differs between scripts/guest-tools and Packaging/GuestTools")
    }
}

@Test func buildScriptDoesNotWriteInstallCmdAndUsesTheSourceFolder() throws {
    let text = try String(contentsOf: GuestToolsSourcePaths.buildScript, encoding: .utf8)
    #expect(!text.contains("<<'EOF'"))
    #expect(!text.contains("install.cmd.lf"))
    #expect(text.contains("scripts/guest-tools"))
    #expect(text.contains("make-ibeam-cursor.py"))
}

@Test func setIBeamScriptTreatsAFalseSPIResultAsAWarning() throws {
    let text = try String(
        contentsOf: GuestToolsSourcePaths.packaged.appendingPathComponent("display/set-ibeam-cursor.ps1"),
        encoding: .utf8
    )
    #expect(text.contains("SPI_SETCURSORS returned FALSE"))
    #expect(!text.contains("SPI_SETCURSORS failed"))
}
