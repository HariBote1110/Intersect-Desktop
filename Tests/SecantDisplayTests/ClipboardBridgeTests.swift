import AppKit
import Foundation
import Testing

@testable import SecantCore
@testable import SecantDisplay

/// The bridge runs on a private pasteboard, so the tests never touch the user's clipboard.
@Suite("Clipboard bridge: ownership and stop")
struct ClipboardBridgeTests {
    private static func makeConsole() -> (VirtioConsole, UnsafeMutableRawPointer) {
        let size = 0x1000
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let memory = GuestMemory(base: 0x4000_0000, pointer: pointer, size: size)
        return (VirtioConsole(memory: memory), pointer)
    }

    private static func privateEnvironment() -> [String: String] {
        [ClipboardBridge.pasteboardVariable: "org.secant.tests.\(UUID().uuidString)"]
    }

    private static func make1x1PNG() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 4,
            bitsPerPixel: 32
        ))
        rep.setColor(.red, atX: 0, y: 0)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test("The bridge is released when the caller drops it, without stop()")
    func releasedWhenDropped() {
        let (console, pointer) = Self.makeConsole()
        defer { pointer.deallocate() }
        weak var weakBridge: ClipboardBridge?
        do {
            let bridge = ClipboardBridge(console: console, environment: Self.privateEnvironment())
            weakBridge = bridge
            #expect(weakBridge != nil)
        }
        #expect(weakBridge == nil)
    }

    @Test("stop() may be called twice, and the bridge is still released afterwards")
    func stopIsIdempotent() {
        let (console, pointer) = Self.makeConsole()
        defer { pointer.deallocate() }
        weak var weakBridge: ClipboardBridge?
        do {
            let bridge = ClipboardBridge(console: console, environment: Self.privateEnvironment())
            weakBridge = bridge
            bridge.stop()
            bridge.stop()
        }
        #expect(weakBridge == nil)
    }

    @Test("pngData(from:) reads PNG directly and converts TIFF to PNG")
    func pasteboardImageExtraction() throws {
        let pb = NSPasteboard(name: NSPasteboard.Name("org.secant.tests.img.\(UUID().uuidString)"))
        let png = try Self.make1x1PNG()

        pb.clearContents()
        pb.setData(png, forType: .png)
        #expect(ClipboardBridge.pngData(from: pb) == png)

        let image = try #require(NSImage(data: png))
        let tiff = try #require(image.tiffRepresentation)
        pb.clearContents()
        pb.setData(tiff, forType: .tiff)
        let converted = try #require(ClipboardBridge.pngData(from: pb))
        #expect(converted.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
    }

    @Test("collectTransferItems expands files and nested directories into safe relative paths")
    func collectTransferItemsExpandsDirectories() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-dnd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let single = tempRoot.appendingPathComponent("readme.txt")
        try Data("hello".utf8).write(to: single)

        let nestedDir = tempRoot.appendingPathComponent("Docs/Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedFile = nestedDir.appendingPathComponent("report.md")
        try Data("# Report".utf8).write(to: nestedFile)

        let items = ClipboardBridge.collectTransferItems(from: [
            single,
            tempRoot.appendingPathComponent("Docs", isDirectory: true),
        ])
        let paths = Set(items.map(\.relativePath))
        #expect(paths == ["readme.txt", "Docs/Sub/report.md"])
        #expect(items.first(where: { $0.relativePath == "readme.txt" })?.size == 5)
    }

    @Test("Guest image frame received on console writes PNG and TIFF to the host pasteboard")
    func guestImageWritesToHostPasteboard() async throws {
        let (console, pointer) = Self.makeConsole()
        defer { pointer.deallocate() }
        let pbName = "org.secant.tests.recv.\(UUID().uuidString)"
        let bridge = ClipboardBridge(console: console, environment: [ClipboardBridge.pasteboardVariable: pbName])
        defer { bridge.stop() }

        let png = try Self.make1x1PNG()
        let frame = try #require(ClipboardFrame.encodeImage(png))
        console.onReceive?(frame)

        let pb = NSPasteboard(name: NSPasteboard.Name(pbName))
        var received: Data?
        for _ in 0..<100 {
            if let data = pb.data(forType: .png) {
                received = data
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(received == png)
        #expect(pb.data(forType: .tiff) != nil)
    }

    @Test("Guest file transfer (FB/FD/FE) writes file to receive directory and sets fileURL on pasteboard")
    func guestFileTransferSavesAndPublishesPasteboardURL() async throws {
        let (console, pointer) = Self.makeConsole()
        defer { pointer.deallocate() }
        let pbName = "org.secant.tests.g2hfile.\(UUID().uuidString)"
        let receiveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-g2h-recv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: receiveDir) }

        let bridge = ClipboardBridge(
            console: console,
            environment: [ClipboardBridge.pasteboardVariable: pbName],
            guestFileReceiveDirectory: receiveDir
        )
        defer { bridge.stop() }

        let receivedURLs = LockBox<[URL]>([])
        bridge.onGuestFileReceived = { url in
            receivedURLs.withLock { $0.append(url) }
        }

        let payload = Data("Hello from Windows Guest!".utf8)
        let begin = try #require(ClipboardFrame.encode(.fileBegin(id: "g1", name: "Folder/note.txt", size: UInt64(payload.count))))
        let chunk = try #require(ClipboardFrame.encode(.fileChunk(id: "g1", data: payload)))
        let end = try #require(ClipboardFrame.encode(.fileEnd(id: "g1")))

        console.onReceive?(begin + chunk + end)

        var savedURL: URL?
        for _ in 0..<100 {
            if let first = receivedURLs.withLock({ $0.first }) {
                savedURL = first
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let finalURL = try #require(savedURL)
        #expect(finalURL.lastPathComponent == "note.txt")
        #expect(try Data(contentsOf: finalURL) == payload)

        let pb = NSPasteboard(name: NSPasteboard.Name(pbName))
        let pbURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(pbURLs?.first?.standardizedFileURL.path == finalURL.standardizedFileURL.path)
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
