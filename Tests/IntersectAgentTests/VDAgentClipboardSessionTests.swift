import Foundation
import Testing
import IntersectAgent

// MARK: - Fakes

private final class FakeClipboard: HostClipboard {
    var text: String?
    private(set) var changeCount = 0
    private(set) var writeCount = 0

    init(text: String? = nil, changeCount: Int = 0) {
        self.text = text
        self.changeCount = changeCount
    }

    func readText() -> String? {
        text
    }

    func writeText(_ text: String) -> Int {
        self.text = text
        writeCount += 1
        changeCount += 1
        return changeCount
    }
}

/// Records the byte slices handed to `send` and decodes them back into messages.
private final class Recorder {
    private(set) var bytes: [UInt8] = []
    private var framer = VDAgentFramer()

    func send(_ chunk: [UInt8]) {
        bytes += chunk
    }

    /// Every message sent so far, in order.
    func messages() -> [VDAgentMessage] {
        (try? framer.feed(bytes)) ?? []
    }

    func reset() {
        bytes = []
        framer = VDAgentFramer()
    }
}

// MARK: - Wire helpers

private func u32(_ value: UInt32) -> [UInt8] {
    [
        UInt8(value & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 24) & 0xFF)
    ]
}

private func i32(_ value: Int32) -> [UInt8] {
    u32(UInt32(bitPattern: value))
}

private func header(type: UInt32, payloadCount: Int) -> [UInt8] {
    u32(1) + u32(type) + [0, 0, 0, 0, 0, 0, 0, 0] + u32(UInt32(payloadCount))
}

/// A complete, chunked guest->host message with the given payload.
private func wire(type: UInt32, payload: [UInt8] = []) -> [UInt8] {
    let body = header(type: type, payloadCount: payload.count) + payload
    var bytes: [UInt8] = []
    var index = 0
    while index < body.count {
        let end = min(index + 1024, body.count)
        bytes += u32(1) + u32(UInt32(end - index)) + Array(body[index..<end])
        index = end
    }
    return bytes
}

/// Capability words as the guest would announce them.
private func caps(_ bits: [Int], request: UInt32 = 0) -> [UInt8] {
    var words: [UInt32] = []
    for bit in bits {
        let word = bit / 32
        while words.count <= word { words.append(0) }
        words[word] |= 1 << UInt32(bit % 32)
    }
    return u32(request) + words.flatMap { u32($0) }
}

private func announce(_ bits: [Int], request: UInt32 = 0) -> [UInt8] {
    wire(type: VDAgentMessageType.announceCapabilities, payload: caps(bits, request: request))
}

private func data(_ string: String) -> [UInt8] {
    Array(string.utf8)
}

// MARK: - Convenience

private struct Harness {
    let clipboard: FakeClipboard
    let recorder: Recorder
    let session: VDAgentClipboardSession

    init(text: String? = nil, changeCount: Int = 0, maximumMessageSize: Int = 1 << 20) {
        let clipboard = FakeClipboard(text: text, changeCount: changeCount)
        let recorder = Recorder()
        self.clipboard = clipboard
        self.recorder = recorder
        self.session = VDAgentClipboardSession(
            clipboard: clipboard,
            send: { recorder.send($0) },
            maximumMessageSize: maximumMessageSize
        )
    }
}

// MARK: - Rules 1 and 2

@Suite("VDAgentClipboardSession 能力")
struct VDAgentClipboardSessionCapabilityTests {
    @Test("connected は request = 1、caps = bit 5 | bit 10 を送る")
    func connectedAnnounces() {
        let harness = Harness()
        harness.session.connected()
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(
                    type: VDAgentMessageType.announceCapabilities,
                    payload: u32(1) + u32((1 << 5) | (1 << 10))
                )
            ]
        )
    }

    @Test("connected はそれまで覚えたゲストの能力を忘れる")
    func connectedForgetsGuestCapabilities() throws {
        let harness = Harness()
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        #expect(harness.session.isActive)
        harness.session.connected()
        #expect(!harness.session.isActive)
    }

    @Test("ゲストが request = 1 で名乗ったら request = 0 で返す")
    func answersGuestAnnouncement() throws {
        let harness = Harness()
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand], request: 1))
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(
                    type: VDAgentMessageType.announceCapabilities,
                    payload: u32(0) + u32((1 << 5) | (1 << 10))
                )
            ]
        )
    }

    @Test("ゲストが request = 0 で名乗ったら返事はしない")
    func doesNotAnswerWhenNotRequested() throws {
        let harness = Harness()
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("isActive は bit 5 で決まる")
    func isActiveFollowsBitFive() throws {
        let harness = Harness()
        #expect(!harness.session.isActive)
        try harness.session.receive(announce([VDAgentCapability.guestLineEndLF]))
        #expect(!harness.session.isActive)
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        #expect(harness.session.isActive)
    }

    @Test("caps が空なら isActive は false のまま")
    func emptyCaps() throws {
        let harness = Harness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.announceCapabilities, payload: u32(0))
        )
        #expect(!harness.session.isActive)
    }

    @Test("ビット 32 以上は 2 語目で扱う")
    func highCapabilityBits() throws {
        let harness = Harness()
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.announceCapabilities,
                payload: u32(0) + u32(1 << 5) + u32(1 << 0)
            )
        )
        #expect(harness.session.isActive)
    }
}

// MARK: - Rule 3

@Suite("VDAgentClipboardSession 非アクティブ")
struct VDAgentClipboardSessionInactiveTests {
    @Test("非アクティブなら GRAB を送らない")
    func doesNotSendGrab() {
        let harness = Harness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 1)
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("非アクティブなら GRAB を受けても REQUEST を送らない")
    func ignoresGuestGrab() throws {
        let harness = Harness()
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardGrab, payload: u32(1)))
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("非アクティブなら CLIPBOARD を受けても書き込まない")
    func ignoresGuestClipboard() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        // The announcement itself may produce a reply only when request != 0.
        harness.recorder.reset()
        try harness.session.receive(announce([]))
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(1) + data("guest"))
        )
        #expect(harness.clipboard.writeCount == 0)
        #expect(harness.clipboard.readText() == "host")
    }

    @Test("非アクティブなら REQUEST に答えない")
    func ignoresGuestRequest() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardRequest, payload: u32(1)))
        #expect(harness.recorder.messages().isEmpty)
    }
}

// MARK: - Rules 4 and 5

@Suite("VDAgentClipboardSession ゲストのコピー")
struct VDAgentClipboardSessionGuestCopyTests {
    private func activeHarness(text: String? = "host", changeCount: Int = 0) throws -> Harness {
        let harness = Harness(text: text, changeCount: changeCount)
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        harness.recorder.reset()
        return harness
    }

    @Test("GRAB に utf8Text があれば REQUEST を送る")
    func grabRequestsText() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.clipboardGrab,
                payload: u32(VDAgentClipboardType.none) + u32(VDAgentClipboardType.utf8Text)
            )
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(
                    type: VDAgentMessageType.clipboardRequest,
                    payload: u32(VDAgentClipboardType.utf8Text)
                )
            ]
        )
    }

    @Test("GRAB に utf8Text が無ければ何もしない")
    func grabWithoutTextIsIgnored() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.none))
        )
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("求めた後の CLIPBOARD を writeText する")
    func clipboardWritesText() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        harness.recorder.reset()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("guest"))
        )
        #expect(harness.clipboard.readText() == "guest")
        #expect(harness.clipboard.writeCount == 1)
    }

    @Test("末尾の NUL を除く")
    func stripsTrailingNul() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.clipboard,
                payload: u32(VDAgentClipboardType.utf8Text) + data("guest") + [0, 0]
            )
        )
        #expect(harness.clipboard.readText() == "guest")
    }

    @Test("CRLF を名乗っていれば CRLF を LF に直す")
    func convertsCRLFToLF() throws {
        let harness = Harness()
        try harness.session.receive(
            announce([VDAgentCapability.clipboardByDemand, VDAgentCapability.guestLineEndCRLF])
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.clipboard,
                payload: u32(VDAgentClipboardType.utf8Text) + data("a\r\nb\r\n")
            )
        )
        #expect(harness.clipboard.readText() == "a\nb\n")
    }

    @Test("CRLF を名乗っていなければそのまま")
    func keepsLFWhenNotCRLF() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.clipboard,
                payload: u32(VDAgentClipboardType.utf8Text) + data("a\r\nb")
            )
        )
        #expect(harness.clipboard.readText() == "a\r\nb")
    }

    @Test("不正な UTF-8 は置き換え文字になる")
    func replacesInvalidUTF8() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(
                type: VDAgentMessageType.clipboard,
                payload: u32(VDAgentClipboardType.utf8Text) + [0x41, 0xFF, 0x42]
            )
        )
        #expect(harness.clipboard.readText() == "A\u{FFFD}B")
    }

    @Test("求めていない CLIPBOARD は無視")
    func unsolicitedClipboardIgnored() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("guest"))
        )
        #expect(harness.clipboard.writeCount == 0)
        #expect(harness.clipboard.readText() == "host")
    }

    @Test("type が utf8Text でない CLIPBOARD は無視")
    func nonTextClipboardIgnored() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(9) + data("guest"))
        )
        #expect(harness.clipboard.writeCount == 0)
    }

    @Test("REQUEST の後、次の GRAB までは 1 度しか書き込まない")
    func onlyOneReplyPerRequest() throws {
        let harness = try activeHarness()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("one"))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("two"))
        )
        #expect(harness.clipboard.writeCount == 1)
        #expect(harness.clipboard.readText() == "one")
    }
}

// MARK: - Rule 6

@Suite("VDAgentClipboardSession ホストのコピー")
struct VDAgentClipboardSessionHostCopyTests {
    private func activeHarness(text: String?, changeCount: Int = 0) throws -> Harness {
        let harness = Harness(text: text, changeCount: changeCount)
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        harness.recorder.reset()
        return harness
    }

    @Test("ホストが変わったら GRAB を送る")
    func sendsGrab() throws {
        let harness = try activeHarness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 7)
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
            ]
        )
    }

    @Test("自分の書き込みの跳ね返りでは GRAB を送らない")
    func suppressesOwnWrite() throws {
        let harness = try activeHarness(text: "host")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("guest"))
        )
        harness.recorder.reset()
        harness.session.hostClipboardChanged(changeCount: harness.clipboard.changeCount)
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("跳ね返りでなければ、自分の書き込みの後でも GRAB を送る")
    func grabsAfterForeignChange() throws {
        let harness = try activeHarness(text: "host")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text) + data("guest"))
        )
        harness.recorder.reset()
        harness.clipboard.text = "host again"
        harness.session.hostClipboardChanged(changeCount: harness.clipboard.changeCount + 1)
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
            ]
        )
    }

    @Test("テキストが nil でホストが所有者なら RELEASE を送る")
    func releasesOwnershipWhenCleared() throws {
        let harness = try activeHarness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 1)
        harness.recorder.reset()
        harness.clipboard.text = nil
        harness.session.hostClipboardChanged(changeCount: 2)
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboardRelease, payload: [])
            ]
        )
    }

    @Test("テキストが nil でもホストが所有者でなければ何もしない")
    func staysQuietWhenNotOwner() throws {
        let harness = try activeHarness(text: nil)
        harness.session.hostClipboardChanged(changeCount: 1)
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("RELEASE は 1 度だけ送る")
    func releasesOnlyOnce() throws {
        let harness = try activeHarness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 1)
        harness.clipboard.text = nil
        harness.session.hostClipboardChanged(changeCount: 2)
        harness.recorder.reset()
        harness.session.hostClipboardChanged(changeCount: 3)
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("ゲストの RELEASE の後はホストは所有者ではない")
    func guestReleaseClearsOwnership() throws {
        let harness = try activeHarness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 1)
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardRelease))
        harness.recorder.reset()
        harness.clipboard.text = nil
        harness.session.hostClipboardChanged(changeCount: 2)
        #expect(harness.recorder.messages().isEmpty)
    }

    @Test("ゲストが GRAB したらホストは所有者でなくなる")
    func guestGrabTakesOwnership() throws {
        let harness = try activeHarness(text: "host")
        harness.session.hostClipboardChanged(changeCount: 1)
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardGrab, payload: u32(VDAgentClipboardType.utf8Text))
        )
        harness.recorder.reset()
        harness.clipboard.text = nil
        harness.session.hostClipboardChanged(changeCount: 2)
        #expect(harness.recorder.messages().isEmpty)
    }
}

// MARK: - Rule 7

@Suite("VDAgentClipboardSession ゲストへの送信")
struct VDAgentClipboardSessionGuestRequestTests {
    private func ownerHarness(text: String?) throws -> Harness {
        let harness = Harness(text: text)
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        harness.session.hostClipboardChanged(changeCount: 1) // host takes ownership
        harness.recorder.reset()
        return harness
    }

    @Test("所有者なら CLIPBOARD で UTF-8 を返す")
    func sendsText() throws {
        let harness = try ownerHarness(text: "hello")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(
                    type: VDAgentMessageType.clipboard,
                    payload: u32(VDAgentClipboardType.utf8Text) + data("hello")
                )
            ]
        )
    }

    @Test("NUL は付けない")
    func noTrailingNul() throws {
        let harness = try ownerHarness(text: "hi")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        let payload = harness.recorder.messages().first?.payload ?? []
        #expect(payload == u32(VDAgentClipboardType.utf8Text) + data("hi"))
        // 末尾に NUL を付けてはいけない（型の u32 自体は 0 バイトを含む）。
        #expect(payload.last != 0)
        #expect(payload.count == 4 + 2)
    }

    @Test("空文字も CLIPBOARD { utf8Text } で返す")
    func emptyText() throws {
        let harness = try ownerHarness(text: "")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.utf8Text))
            ]
        )
    }

    @Test("ゲストが CRLF を名乗っていれば LF を CRLF にする")
    func convertsLFToCRLF() throws {
        let harness = Harness(text: "a\nb\n")
        try harness.session.receive(
            announce([VDAgentCapability.clipboardByDemand, VDAgentCapability.guestLineEndCRLF])
        )
        harness.session.hostClipboardChanged(changeCount: 1)
        harness.recorder.reset()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages().first?.payload == u32(VDAgentClipboardType.utf8Text) + data("a\r\nb\r\n")
        )
    }

    @Test("MAX_CLIPBOARD を超えたら切らずに none")
    func tooLargeReturnsNone() throws {
        let harness = try ownerHarness(text: "0123456789")
        try harness.session.receive(
            wire(type: VDAgentMessageType.maxClipboard, payload: i32(5))
        )
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.none))
            ]
        )
    }

    @Test("MAX_CLIPBOARD ちょうどは送る")
    func exactlyAtLimitStillSends() throws {
        let harness = try ownerHarness(text: "01234")
        try harness.session.receive(wire(type: VDAgentMessageType.maxClipboard, payload: i32(5)))
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages().first?.payload == u32(VDAgentClipboardType.utf8Text) + data("01234")
        )
    }

    @Test("MAX_CLIPBOARD が 0 なら上限なし")
    func zeroLimitMeansNoLimit() throws {
        let harness = try ownerHarness(text: "0123456789")
        try harness.session.receive(wire(type: VDAgentMessageType.maxClipboard, payload: i32(0)))
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages().first?.payload == u32(VDAgentClipboardType.utf8Text) + data("0123456789")
        )
    }

    @Test("所有者でなければ none")
    func notOwnerReturnsNone() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        harness.recorder.reset()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.none))
            ]
        )
    }

    @Test("型が utf8Text でなければ none")
    func otherTypeReturnsNone() throws {
        let harness = try ownerHarness(text: "host")
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(9))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.none))
            ]
        )
    }

    @Test("テキストが無ければ none")
    func noTextReturnsNone() throws {
        let harness = try ownerHarness(text: "host")
        harness.clipboard.text = nil
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.none))
            ]
        )
    }
}

// MARK: - Rules 8 and 9

@Suite("VDAgentClipboardSession その他")
struct VDAgentClipboardSessionMiscTests {
    @Test("ゲストの RELEASE はホストのペーストボードを消さない")
    func guestReleaseKeepsClipboard() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardRelease))
        #expect(harness.clipboard.readText() == "host")
        #expect(harness.clipboard.writeCount == 0)
    }

    @Test("前に覚えた MAX_CLIPBOARD は次の REQUEST にも効く")
    func maxClipboardIsRemembered() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        try harness.session.receive(wire(type: VDAgentMessageType.maxClipboard, payload: i32(3)))
        harness.session.hostClipboardChanged(changeCount: 1)
        harness.recorder.reset()
        try harness.session.receive(
            wire(type: VDAgentMessageType.clipboardRequest, payload: u32(VDAgentClipboardType.utf8Text))
        )
        #expect(
            harness.recorder.messages() == [
                VDAgentMessage(type: VDAgentMessageType.clipboard, payload: u32(VDAgentClipboardType.none))
            ]
        )
    }

    @Test("知らない type は無視")
    func ignoresUnknownTypes() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        harness.session.hostClipboardChanged(changeCount: 1)
        harness.recorder.reset()
        try harness.session.receive(wire(type: 999, payload: [1, 2, 3]))
        #expect(harness.recorder.messages().isEmpty)
        #expect(harness.clipboard.readText() == "host")
    }

    @Test("短い payload でも落ちない")
    func toleratesShortPayloads() throws {
        let harness = Harness(text: "host")
        try harness.session.receive(announce([VDAgentCapability.clipboardByDemand]))
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardGrab, payload: [1]))
        try harness.session.receive(wire(type: VDAgentMessageType.clipboard, payload: [1]))
        try harness.session.receive(wire(type: VDAgentMessageType.clipboardRequest))
        try harness.session.receive(wire(type: VDAgentMessageType.maxClipboard, payload: [1]))
        #expect(harness.clipboard.writeCount == 0)
    }

    @Test("枠のエラーは receive から投げ直される")
    func framingErrorsPropagate() {
        let harness = Harness()
        var body = header(type: VDAgentMessageType.clipboard, payloadCount: 0)
        body[0] = 2 // protocol 2
        let bad = u32(1) + u32(UInt32(body.count)) + body
        #expect(throws: VDAgentFramingError.unsupportedProtocol(2)) {
            try harness.session.receive(bad)
        }
    }

    @Test("1 バイトずつ渡しても動く")
    func byteAtATime() throws {
        let harness = Harness(text: "host")
        let bytes = announce([VDAgentCapability.clipboardByDemand])
        for byte in bytes {
            try harness.session.receive([byte])
        }
        #expect(harness.session.isActive)
    }
}
