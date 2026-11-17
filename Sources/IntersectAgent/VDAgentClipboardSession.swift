import Foundation

/// ホストのペーストボード。テストでは偽物を使う
public protocol HostClipboard: AnyObject {
    /// いまのテキスト。テキストが無ければ nil
    func readText() -> String?
    /// テキストを書き、書いた後の変更番号を返す
    func writeText(_ text: String) -> Int
}

/// ホスト側の状態機械。スレッド安全ではない（呼び出し側が 1 本の列で呼ぶ）
public final class VDAgentClipboardSession {
    /// send: ゲストへ送るバイト列（チャンク済み）
    public init(clipboard: HostClipboard, send: @escaping ([UInt8]) -> Void,
                maximumMessageSize: Int = 1 << 20) {
        self.clipboard = clipboard
        dispatcher = send
        framer = VDAgentFramer(maximumMessageSize: maximumMessageSize)
    }

    /// ポートが開いた（ゲスト側のエージェントが繋がったかは分からない）。能力を request = 1 で告げる
    public func connected() {
        guestCapabilities = []
        pendingRequest = false
        owner = .none
        dispatcher(announcement(request: 1))
    }

    /// ゲストから届いたバイト列。枠のエラーは投げ直す（呼び出し側は切断して connected からやり直す）
    public func receive(_ bytes: [UInt8]) throws {
        for message in try framer.feed(bytes) {
            handle(message)
        }
    }

    /// ホストのペーストボードが変わった。changeCount は NSPasteboard.changeCount
    public func hostClipboardChanged(changeCount: Int) {
        guard isActive else { return }
        if changeCount == ownWriteChangeCount { return }

        if clipboard.readText() != nil {
            dispatcher(message(type: VDAgentMessageType.clipboardGrab,
                         payload: VDAgentWire.u32(VDAgentClipboardType.utf8Text)))
            owner = .host
            pendingRequest = false
        } else if owner == .host {
            dispatcher(message(type: VDAgentMessageType.clipboardRelease, payload: []))
            owner = .none
        }
    }

    /// ゲストのエージェントが CLIPBOARD_BY_DEMAND を名乗ったか
    public var isActive: Bool {
        VDAgentWire.has(capability: VDAgentCapability.clipboardByDemand, in: guestCapabilities)
    }

    // MARK: - Incoming messages

    private func handle(_ message: VDAgentMessage) {
        switch message.type {
        case VDAgentMessageType.announceCapabilities:
            handleAnnouncement(message.payload)
        case VDAgentMessageType.maxClipboard:
            guard isActive else { return }
            handleMaximumClipboard(message.payload)
        case VDAgentMessageType.clipboardGrab:
            guard isActive else { return }
            handleGrab(message.payload)
        case VDAgentMessageType.clipboard:
            guard isActive else { return }
            handleClipboardData(message.payload)
        case VDAgentMessageType.clipboardRequest:
            guard isActive else { return }
            handleRequest(message.payload)
        case VDAgentMessageType.clipboardRelease:
            guard isActive else { return }
            owner = .none
            pendingRequest = false
        default:
            break
        }
    }

    /// Rule 2: remember the guest's capabilities and answer a request for ours.
    private func handleAnnouncement(_ payload: [UInt8]) {
        guard payload.count >= 4 else { return }
        let request = VDAgentWire.readUInt32(payload, at: 0)
        var words: [UInt32] = []
        var index = 4
        while index + 4 <= payload.count {
            words.append(VDAgentWire.readUInt32(payload, at: index))
            index += 4
        }
        guestCapabilities = words

        if request != 0 {
            dispatcher(announcement(request: 0))
        }
    }

    /// Rule 8: remember the guest's maximum clipboard size.
    private func handleMaximumClipboard(_ payload: [UInt8]) {
        guard payload.count >= 4 else { return }
        maximumClipboard = VDAgentWire.readInt32(payload, at: 0)
    }

    /// Rule 4: ask for the text the guest has just copied.
    private func handleGrab(_ payload: [UInt8]) {
        var types: [UInt32] = []
        var index = 0
        while index + 4 <= payload.count {
            types.append(VDAgentWire.readUInt32(payload, at: index))
            index += 4
        }
        guard types.contains(VDAgentClipboardType.utf8Text) else { return }

        dispatcher(message(type: VDAgentMessageType.clipboardRequest,
                     payload: VDAgentWire.u32(VDAgentClipboardType.utf8Text)))
        owner = .guest
        pendingRequest = true
    }

    /// Rule 5: take the text we asked for and put it on the host pasteboard.
    private func handleClipboardData(_ payload: [UInt8]) {
        guard payload.count >= 4 else { return }
        let type = VDAgentWire.readUInt32(payload, at: 0)
        guard type == VDAgentClipboardType.utf8Text, pendingRequest else { return }

        var bytes = Array(payload[4...])
        while bytes.last == 0 {
            bytes.removeLast()
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if guestUsesCRLF {
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
        }

        pendingRequest = false
        ownWriteChangeCount = clipboard.writeText(text)
        owner = .guest
    }

    /// Rule 7: answer a request from the guest with the host clipboard.
    private func handleRequest(_ payload: [UInt8]) {
        guard payload.count >= 4 else {
            dispatcher(noneMessage())
            return
        }
        let type = VDAgentWire.readUInt32(payload, at: 0)
        guard owner == .host, type == VDAgentClipboardType.utf8Text,
              let text = clipboard.readText()
        else {
            dispatcher(noneMessage())
            return
        }

        var outgoing = text
        if guestUsesCRLF {
            outgoing = outgoing.replacingOccurrences(of: "\n", with: "\r\n")
        }
        let data = Array(outgoing.utf8)
        if maximumClipboard > 0, data.count > maximumClipboard {
            dispatcher(noneMessage())
            return
        }

        dispatcher(message(type: VDAgentMessageType.clipboard,
                           payload: VDAgentWire.u32(VDAgentClipboardType.utf8Text) + data))
    }

    // MARK: - Outgoing messages

    private func announcement(request: UInt32) -> [UInt8] {
        let caps =
            UInt32(1) << UInt32(VDAgentCapability.clipboardByDemand)
            | UInt32(1) << UInt32(VDAgentCapability.maxClipboard)
        return message(
            type: VDAgentMessageType.announceCapabilities,
            payload: VDAgentWire.u32(request) + VDAgentWire.u32(caps)
        )
    }

    private func noneMessage() -> [UInt8] {
        message(type: VDAgentMessageType.clipboard, payload: VDAgentWire.u32(VDAgentClipboardType.none))
    }

    private func message(type: UInt32, payload: [UInt8]) -> [UInt8] {
        VDAgentFramer.encode(VDAgentMessage(type: type, payload: payload))
    }

    private var guestUsesCRLF: Bool {
        VDAgentWire.has(capability: VDAgentCapability.guestLineEndCRLF, in: guestCapabilities)
    }

    private enum Owner {
        case none
        case host
        case guest
    }

    private let clipboard: HostClipboard
    private let dispatcher: ([UInt8]) -> Void
    private var framer: VDAgentFramer

    private var guestCapabilities: [UInt32] = []
    private var owner: Owner = .none
    private var pendingRequest = false
    private var maximumClipboard: Int32 = 0
    private var ownWriteChangeCount: Int?
}
