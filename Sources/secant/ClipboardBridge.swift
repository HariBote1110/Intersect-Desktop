import AppKit
import Foundation
import SecantCore

/// Shares the text clipboard between the host and the guest agent on the
/// clipboard port of the virtio console (`--clipboard`).
///
/// The host pasteboard is polled for a new change count every 500 ms. A change
/// is sent to the guest as one clipboard line. A line from the guest is written
/// to the pasteboard, and the change count it produces is remembered, so the
/// bridge does not send the guest's own text straight back.
///
/// `VMM_CLIPBOARD_PASTEBOARD` names a private pasteboard to use instead of the
/// general one, which is what the test runs use. Clipboard contents are never
/// written to the log, only their sizes.
///
/// All pasteboard access happens on one serial queue, and the device callbacks
/// only hand data over to it.
final class ClipboardBridge: @unchecked Sendable {
    /// Environment variable naming a private pasteboard.
    static let pasteboardVariable = "VMM_CLIPBOARD_PASTEBOARD"
    static let pollInterval: DispatchTimeInterval = .milliseconds(500)

    private let console: VirtioConsole
    private let pasteboard: NSPasteboard
    private let queue = DispatchQueue(label: "org.secant.vmm.clipboard")
    private var timer: DispatchSourceTimer?
    private var decoder = ClipboardFrame.Decoder()
    private var lastChangeCount: Int
    private var sentToGuest = 0
    private var receivedFromGuest = 0

    /// Starts the bridge. Changes made before this call are not sent.
    init(console: VirtioConsole, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.console = console
        if let name = environment[Self.pasteboardVariable], !name.isEmpty {
            pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
            print("[clip] using the private pasteboard \(name)")
        } else {
            pasteboard = NSPasteboard.general
        }
        lastChangeCount = pasteboard.changeCount

        console.onReceive = { [self] data in
            queue.async { self.receive(data) }
        }

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval)
        source.setEventHandler { [self] in poll() }
        source.resume()
        timer = source
    }

    /// A change of the pasteboard that is not the bridge's own write goes to the guest.
    private func poll() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        guard let text = pasteboard.string(forType: .string),
              let frame = ClipboardFrame.encode(text) else {
            return
        }
        console.send(frame, port: VirtioConsole.clipboardPort)
        sentToGuest += 1
        print("[clip] host to guest: \(text.utf8.count) bytes (\(sentToGuest) so far)")
    }

    /// Writes the texts of a guest message to the pasteboard. The resulting change
    /// count is remembered so that `poll` does not send them back.
    private func receive(_ data: Data) {
        for text in decoder.append(data) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            lastChangeCount = pasteboard.changeCount
            receivedFromGuest += 1
            print("[clip] guest to host: \(text.utf8.count) bytes (\(receivedFromGuest) so far)")
        }
    }
}
