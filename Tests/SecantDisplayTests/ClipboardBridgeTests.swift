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
}
