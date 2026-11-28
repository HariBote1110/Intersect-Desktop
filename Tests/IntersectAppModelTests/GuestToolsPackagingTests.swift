import Foundation
import Testing

// Checks for Packaging/GuestTools, the Windows guest tools that the app bundles and the guest
// installs at first logon. They read the files directly, so they need no app bundle.

private enum GuestToolsPaths {
    /// The repository root, found from this file's location in Tests/IntersectAppModelTests.
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    static let guestTools = root.appendingPathComponent("Packaging/GuestTools", isDirectory: true)
    static let manifest = guestTools.appendingPathComponent("MANIFEST.txt")
    static let installScript = guestTools.appendingPathComponent("install.cmd")
}

/// Every regular file under Packaging/GuestTools, as paths relative to it, sorted.
/// MANIFEST.txt is left out, because it cannot list itself.
private func bundledFiles() -> [String] {
    let base = GuestToolsPaths.guestTools.path
    guard let enumerator = FileManager.default.enumerator(atPath: base) else { return [] }
    var files: [String] = []
    for case let relative as String in enumerator {
        var isDirectory: ObjCBool = false
        let full = base + "/" + relative
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { continue }
        if relative != "MANIFEST.txt" {
            files.append(relative)
        }
    }
    return files.sorted()
}

/// The paths in MANIFEST.txt: the first tab-separated field of each line that is not a comment.
private func manifestPaths() -> Set<String> {
    guard let text = try? String(contentsOf: GuestToolsPaths.manifest, encoding: .utf8) else { return [] }
    var paths: Set<String> = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) where !line.hasPrefix("#") {
        if let path = line.split(separator: "\t", omittingEmptySubsequences: false).first {
            paths.insert(String(path))
        }
    }
    return paths
}

@Test func manifestListsEveryBundledFile() {
    let files = bundledFiles()
    #expect(!files.isEmpty)
    #expect(manifestPaths() == Set(files))
}

@Test func installScriptUsesCRLFAndStaysASCII() throws {
    let bytes = [UInt8](try Data(contentsOf: GuestToolsPaths.installScript))
    var lineFeeds = 0
    var crlfPairs = 0
    for (index, byte) in bytes.enumerated() where byte == 0x0A {
        lineFeeds += 1
        if index > 0, bytes[index - 1] == 0x0D {
            crlfPairs += 1
        }
    }
    #expect(lineFeeds > 0)
    #expect(crlfPairs == lineFeeds)
    #expect(bytes.allSatisfy { $0 < 0x80 })
}
