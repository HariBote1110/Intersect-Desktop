import AppKit
import Foundation
import SecantCore

/// Shares the clipboard (text and PNG images) and handles host-to-guest file
/// transfers over the virtio console clipboard port (`--clipboard`).
///
/// The host pasteboard is polled for a new change count every 500 ms. A change
/// is sent to the guest as one line (`T` for text, `I` for PNG image). A message
/// from the guest is written to the pasteboard, and the change count it produces
/// is remembered so the bridge does not echo the guest's own data straight back.
///
/// `VMM_CLIPBOARD_PASTEBOARD` names a private pasteboard to use instead of the
/// general one, which is what the test runs use. Clipboard contents are never
/// written to the log, only their sizes.
///
/// All pasteboard access happens on one serial queue, and the device callbacks
/// only hand data over to it. File transfers run on a separate background serial
/// queue so large files do not block clipboard polling.
///
/// Ownership: the caller keeps the bridge alive, and `stop()` ends it. The timer and
/// the console callback hold the bridge weakly, so dropping the last reference
/// releases it even without `stop()`.
public final class ClipboardBridge: @unchecked Sendable {
    /// Environment variable naming a private pasteboard.
    public static let pasteboardVariable = "VMM_CLIPBOARD_PASTEBOARD"
    static let pollInterval: DispatchTimeInterval = .milliseconds(500)
    /// Maximum single file size accepted for drag-and-drop transfer (256 MiB).
    public static let maximumTransferFileBytes: UInt64 = 256 << 20

    private let console: VirtioConsole
    private let pasteboard: NSPasteboard
    private let guestFileReceiveDirectory: URL
    private let queue = DispatchQueue(label: "org.secant.vmm.clipboard")
    private let fileTransferQueue = DispatchQueue(label: "org.secant.vmm.file-transfer", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var isStopped = false
    private var decoder = ClipboardFrame.Decoder()
    private var lastChangeCount: Int
    private var sentToGuest = 0
    private var receivedFromGuest = 0
    private var nextTransferSequence: UInt64 = 0
    private var inboundTransfers: [String: InboundFileTransfer] = [:]

    /// Optional callback invoked when a file sent from the guest finishes writing to disk.
    public var onGuestFileReceived: (@Sendable (URL) -> Void)?

    private struct InboundFileTransfer {
        let relativePath: String
        let tempURL: URL
        let finalURL: URL
        let handle: FileHandle
        var writtenBytes: UInt64
    }

    /// Starts the bridge. Changes made before this call are not sent.
    public init(
        console: VirtioConsole,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        guestFileReceiveDirectory: URL? = nil
    ) {
        self.console = console
        if let name = environment[Self.pasteboardVariable], !name.isEmpty {
            pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
            print("[clip] using the private pasteboard \(name)")
        } else {
            pasteboard = NSPasteboard.general
        }
        if let guestFileReceiveDirectory {
            self.guestFileReceiveDirectory = guestFileReceiveDirectory
        } else {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.guestFileReceiveDirectory = downloads.appendingPathComponent("Intersect Transfers", isDirectory: true)
        }
        lastChangeCount = pasteboard.changeCount

        console.onReceive = { [weak self] data in
            self?.queue.async { [weak self] in self?.receive(data) }
        }

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval)
        source.setEventHandler { [weak self] in self?.poll() }
        source.resume()
        timer = source
    }

    deinit {
        timer?.cancel()
    }

    /// Ends the bridge: no further pasteboard reads, console writes or prints.
    /// Idempotent. Must not be called on the bridge's own queue.
    public func stop() {
        queue.sync {
            guard !isStopped else { return }
            isStopped = true
            timer?.cancel()
            timer = nil
            abortAllInboundTransfersLocked()
        }
    }

    /// Sends local files or directories to the guest over the clipboard port.
    /// Runs asynchronously on a background queue.
    public func sendFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let items = Self.collectTransferItems(from: urls)
        guard !items.isEmpty else { return }
        fileTransferQueue.async { [weak self] in
            self?.transferItems(items)
        }
    }

    /// A change of the pasteboard that is not the bridge's own write goes to the guest.
    private func poll() {
        guard !isStopped else { return }
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        if let text = pasteboard.string(forType: .string) {
            guard let frame = ClipboardFrame.encode(text) else { return }
            console.send(frame, port: VirtioConsole.clipboardPort)
            sentToGuest += 1
            print("[clip] host to guest text: \(text.utf8.count) bytes (\(sentToGuest) so far)")
            return
        }

        if let pngData = Self.pngData(from: pasteboard),
           let frame = ClipboardFrame.encodeImage(pngData) {
            console.send(frame, port: VirtioConsole.clipboardPort)
            sentToGuest += 1
            print("[clip] host to guest image: \(pngData.count) bytes (\(sentToGuest) so far)")
        }
    }

    /// Writes decoded messages from the guest to the pasteboard. The resulting change
    /// count is remembered so that `poll` does not send them back.
    private func receive(_ data: Data) {
        guard !isStopped else { return }
        for message in decoder.appendMessages(data) {
            switch message {
            case .text(let text):
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                lastChangeCount = pasteboard.changeCount
                receivedFromGuest += 1
                print("[clip] guest to host text: \(text.utf8.count) bytes (\(receivedFromGuest) so far)")

            case .image(let pngData):
                pasteboard.clearContents()
                pasteboard.setData(pngData, forType: .png)
                if let image = NSImage(data: pngData), let tiff = image.tiffRepresentation {
                    pasteboard.setData(tiff, forType: .tiff)
                }
                lastChangeCount = pasteboard.changeCount
                receivedFromGuest += 1
                print("[clip] guest to host image: \(pngData.count) bytes (\(receivedFromGuest) so far)")

            case .fileBegin(let id, let name, _):
                handleGuestFileBeginLocked(id: id, relativePath: name)

            case .fileChunk(let id, let chunk):
                handleGuestFileChunkLocked(id: id, data: chunk)

            case .fileEnd(let id):
                handleGuestFileEndLocked(id: id)
            }
        }
    }

    private func handleGuestFileBeginLocked(id: String, relativePath: String) {
        abortInboundTransferLocked(id: id)
        guard let safePath = ClipboardFrame.sanitizedRelativePath(relativePath) else { return }
        let fileManager = FileManager.default
        let targetURL = guestFileReceiveDirectory.appendingPathComponent(safePath)
        let parentURL = targetURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
            let finalURL = Self.uniqueDestinationURL(for: targetURL)
            let tempURL = finalURL.appendingPathExtension("secant-part")
            fileManager.createFile(atPath: tempURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempURL)
            inboundTransfers[id] = InboundFileTransfer(
                relativePath: safePath,
                tempURL: tempURL,
                finalURL: finalURL,
                handle: handle,
                writtenBytes: 0
            )
            print("[dnd] guest to host begin [\(id)]: \(safePath)")
        } catch {
            print("[dnd] guest to host begin failed [\(id)]: \(error)")
        }
    }

    private func handleGuestFileChunkLocked(id: String, data: Data) {
        guard var transfer = inboundTransfers[id] else { return }
        do {
            try transfer.handle.write(contentsOf: data)
            transfer.writtenBytes += UInt64(data.count)
            inboundTransfers[id] = transfer
        } catch {
            print("[dnd] guest to host write failed [\(id)]: \(error)")
            abortInboundTransferLocked(id: id)
        }
    }

    private func handleGuestFileEndLocked(id: String) {
        guard let transfer = inboundTransfers.removeValue(forKey: id) else { return }
        let fileManager = FileManager.default
        do {
            try transfer.handle.synchronize()
            try transfer.handle.close()
            let destination = fileManager.fileExists(atPath: transfer.finalURL.path)
                ? Self.uniqueDestinationURL(for: transfer.finalURL)
                : transfer.finalURL
            try fileManager.moveItem(at: transfer.tempURL, to: destination)

            // Expose the received file URL on the host pasteboard so Cmd+V in Finder works immediately.
            pasteboard.clearContents()
            pasteboard.writeObjects([destination as NSURL])
            lastChangeCount = pasteboard.changeCount
            print("[dnd] guest to host complete [\(id)]: \(destination.path) (\(transfer.writtenBytes) bytes)")
            let callback = onGuestFileReceived
            callback?(destination)
        } catch {
            print("[dnd] guest to host finish failed [\(id)]: \(error)")
            try? fileManager.removeItem(at: transfer.tempURL)
        }
    }

    private func abortInboundTransferLocked(id: String) {
        guard let transfer = inboundTransfers.removeValue(forKey: id) else { return }
        try? transfer.handle.close()
        try? FileManager.default.removeItem(at: transfer.tempURL)
    }

    private func abortAllInboundTransfersLocked() {
        for id in Array(inboundTransfers.keys) {
            abortInboundTransferLocked(id: id)
        }
    }

    static func uniqueDestinationURL(for url: URL) -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        for i in 1..<10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let suffix = UUID().uuidString.prefix(8)
        let fallbackName = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
        return dir.appendingPathComponent(fallbackName)
    }

    /// Extracts PNG image bytes from `pasteboard`, converting from TIFF if needed.
    static func pngData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           !png.isEmpty {
            return png
        }
        return nil
    }

    struct TransferItem: Equatable {
        let url: URL
        let relativePath: String
        let size: UInt64
    }

    /// Expands dropped file/directory URLs into regular files with sanitized relative paths.
    static func collectTransferItems(from urls: [URL]) -> [TransferItem] {
        let fileManager = FileManager.default
        var result: [TransferItem] = []

        for rawURL in urls where rawURL.isFileURL {
            guard let rawValues = try? rawURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]),
                  rawValues.isSymbolicLink != true else {
                continue
            }
            let url = rawURL.resolvingSymlinksInPath().standardizedFileURL

            if rawValues.isRegularFile == true {
                let size = UInt64(max(0, rawValues.fileSize ?? 0))
                guard size <= maximumTransferFileBytes,
                      let safeName = ClipboardFrame.sanitizedRelativePath(url.lastPathComponent) else {
                    continue
                }
                result.append(TransferItem(url: url, relativePath: safeName, size: size))
            } else if rawValues.isDirectory == true {
                let rootName = url.lastPathComponent
                guard let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                let basePath = url.path.hasSuffix("/") ? url.path : url.path + "/"
                for case let childURL as URL in enumerator {
                    guard let childValues = try? childURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                          childValues.isSymbolicLink != true,
                          childValues.isRegularFile == true else {
                        continue
                    }
                    let size = UInt64(max(0, childValues.fileSize ?? 0))
                    guard size <= maximumTransferFileBytes else { continue }
                    let resolvedChildPath = childURL.resolvingSymlinksInPath().standardizedFileURL.path
                    guard resolvedChildPath.hasPrefix(basePath) else { continue }
                    let subPath = String(resolvedChildPath.dropFirst(basePath.count))
                    let combined = "\(rootName)/\(subPath)"
                    guard let safePath = ClipboardFrame.sanitizedRelativePath(combined) else { continue }
                    result.append(TransferItem(url: childURL, relativePath: safePath, size: size))
                }
            }
        }
        return result
    }

    private func transferItems(_ items: [TransferItem]) {
        for item in items {
            let stopped = queue.sync { isStopped }
            if stopped { return }

            nextTransferSequence += 1
            let transferID = "f\(nextTransferSequence)"
            guard let beginFrame = ClipboardFrame.encode(.fileBegin(id: transferID, name: item.relativePath, size: item.size)) else {
                print("[dnd] skipped invalid file path: \(item.relativePath)")
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: item.url) else {
                print("[dnd] cannot open \(item.url.path)")
                continue
            }
            defer { try? handle.close() }

            console.send(beginFrame, port: VirtioConsole.clipboardPort)
            var sentBytes: UInt64 = 0
            var bytesSincePause: Int = 0

            while true {
                let stoppedNow = queue.sync { isStopped }
                if stoppedNow { return }

                let chunk: Data
                do {
                    guard let data = try handle.read(upToCount: ClipboardFrame.fileChunkSize), !data.isEmpty else {
                        break
                    }
                    chunk = data
                } catch {
                    print("[dnd] read error for \(item.relativePath): \(error)")
                    break
                }

                if let chunkFrame = ClipboardFrame.encode(.fileChunk(id: transferID, data: chunk)) {
                    console.send(chunkFrame, port: VirtioConsole.clipboardPort)
                    sentBytes += UInt64(chunk.count)
                    bytesSincePause += chunk.count
                    // Light pacing so large files do not overflow the 16 MiB virtio-console buffer.
                    if bytesSincePause >= 512 * 1024 {
                        bytesSincePause = 0
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                }
            }

            if let endFrame = ClipboardFrame.encode(.fileEnd(id: transferID)) {
                console.send(endFrame, port: VirtioConsole.clipboardPort)
            }
            print("[dnd] host to guest file: \(item.relativePath) (\(sentBytes) bytes)")
        }
    }
}
