# VD_AGENT クリップボード（ホスト側）: `IntersectAgent` モジュール

## Decision

- `research-windows-clipboard.md` の「その先」。SPICE エージェント（spice-vdagent。Windows・Linux とも既存のもの）と、virtio-serial のポート `com.redhat.spice.0` 越しに話すホスト側を、アプリに 1 度だけ実装する。QEMU（socket の chardev）でも自作 VMM（virtio-console）でも同じものを使う
- 新しい SwiftPM ターゲット `IntersectAgent`（依存なし。Foundation だけ）と `IntersectAgentTests`。バイト列の入出力とホストのペーストボードは差し替え可能にし、テストは純粋に回す
- 扱うのは UTF-8 テキストだけ。画像やファイルは対象外
- 取り込み方: ゲストがコピーしたら（GRAB）、すぐに中身を求めて（REQUEST）ホストのペーストボードに書く（遅延レンダリングはしない）。ホストでコピーされたら GRAB だけ送り、ゲストが REQUEST してきたら中身を送る

## 線上の形式（すべてリトルエンディアン）

- チャンク: `VDIChunkHeader { u32 port; u32 size }`（8 バイト）+ `size` バイト。ホストが送るときは port = 1（`VDP_CLIENT_PORT`）。受け取るときは port 1 だけを扱い、それ以外のチャンクは中身ごと読み捨てる
- 1 つのメッセージは複数のチャンクにまたがりうる。メッセージのヘッダ `VDAgentMessage { u32 protocol; u32 type; u64 opaque; u32 size }`（20 バイト）はメッセージの先頭に 1 度だけあり、その後に `size` バイトのデータが続く。送るときはチャンクのデータを 1024 バイト以下に区切る（ヘッダもデータも区別せず、メッセージ全体のバイト列を 1024 バイトずつ）
- `protocol` は 1。それ以外はエラー。`opaque` は送るとき 0、受けたら無視
- 受け取れるメッセージの大きさ（ヘッダを除く `size`）の上限は既定 1 MiB。超えたらエラー

## インターフェース（固定）

```swift
public enum VDAgentMessageType {
    public static let clipboard: UInt32 = 4
    public static let announceCapabilities: UInt32 = 6
    public static let clipboardGrab: UInt32 = 7
    public static let clipboardRequest: UInt32 = 8
    public static let clipboardRelease: UInt32 = 9
    public static let maxClipboard: UInt32 = 11
}

public enum VDAgentCapability {                 // caps 配列のビット番号
    public static let clipboard = 3              // 古い押し付け型。名乗らない
    public static let clipboardByDemand = 5
    public static let clipboardSelection = 6     // 名乗らない
    public static let guestLineEndLF = 8
    public static let guestLineEndCRLF = 9
    public static let maxClipboard = 10
}

public enum VDAgentClipboardType {
    public static let none: UInt32 = 0
    public static let utf8Text: UInt32 = 1
}

public struct VDAgentMessage: Equatable, Sendable {
    public var type: UInt32
    public var payload: [UInt8]
    public init(type: UInt32, payload: [UInt8])
}

public enum VDAgentFramingError: Error, Equatable, Sendable {
    case unsupportedProtocol(UInt32)
    case messageTooLarge(UInt32)
}

/// チャンクの組み立てと分解。
public struct VDAgentFramer: Sendable {
    public init(maximumMessageSize: Int = 1 << 20)
    /// 1 つのメッセージを、port 1 のチャンク（データ 1024 バイト以下）の並びに変える
    public static func encode(_ message: VDAgentMessage) -> [UInt8]
    /// 受け取ったバイト列（任意の位置で切れていてよい）を足し、組み上がったメッセージを返す。
    /// エラーを投げた後の状態は不定（呼び出し側は接続を切ってやり直す）
    public mutating func feed(_ bytes: [UInt8]) throws -> [VDAgentMessage]
}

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
                maximumMessageSize: Int = 1 << 20)
    /// ポートが開いた（ゲスト側のエージェントが繋がったかは分からない）。能力を request = 1 で告げる
    public func connected()
    /// ゲストから届いたバイト列。枠のエラーは投げ直す（呼び出し側は切断して connected からやり直す）
    public func receive(_ bytes: [UInt8]) throws
    /// ホストのペーストボードが変わった。changeCount は NSPasteboard.changeCount
    public func hostClipboardChanged(changeCount: Int)
    /// ゲストのエージェントが CLIPBOARD_BY_DEMAND を名乗ったか
    public var isActive: Bool { get }
}
```

## 状態機械の規則

1. `connected()`: `ANNOUNCE_CAPABILITIES { request = 1, caps = [bit 5 | bit 10] }` を送る（caps は u32 1 語）。それまでに覚えたゲストの能力は忘れる
2. ゲストの `ANNOUNCE_CAPABILITIES` を受けたら、ゲストの能力を覚える（caps は 1 語以上。ビット番号 n は `caps[n / 32]` の `1 << (n % 32)`）。`request != 0` なら自分の能力を `request = 0` で返す。`isActive` は bit 5 を名乗っていれば true
3. `isActive` が false の間は、クリップボードのメッセージを送らず、受けても無視する
4. ゲストの `CLIPBOARD_GRAB { u32 types[] }`: types に `utf8Text` があれば `CLIPBOARD_REQUEST { utf8Text }` を送る。無ければ何もしない
5. ゲストの `CLIPBOARD { u32 type; data }`: type が `utf8Text` で、こちらが求めた後なら、data を UTF-8 として読み（不正な列は置き換え文字にする）、末尾の NUL を除き、ゲストが `guestLineEndCRLF` を名乗っていれば CRLF を LF に直してから `writeText`。返った変更番号を「自分で書いた番号」として覚える。求めていない CLIPBOARD は無視
6. `hostClipboardChanged(changeCount:)`: 覚えた「自分で書いた番号」と同じなら何もしない（自分の書き込みの跳ね返り）。違えば `readText()` が nil でなければ `CLIPBOARD_GRAB { utf8Text }` を送り、ホストが所有者になる。nil なら、ホストが所有者だったときに限り `CLIPBOARD_RELEASE` を送る
7. ゲストの `CLIPBOARD_REQUEST { type }`: ホストが所有者で type が `utf8Text` なら、`readText()` を UTF-8 にし（ゲストが CRLF を名乗っていれば LF を CRLF に）、ゲストが `MAX_CLIPBOARD { i32 max }` で上限を告げていて（max > 0）超えるなら切らずに `CLIPBOARD { none }` を返す。それ以外は `CLIPBOARD { utf8Text, data }`（NUL は付けない）。所有者でない・型が違う・テキストが無いときは `CLIPBOARD { none }`
8. ゲストの `CLIPBOARD_RELEASE`: ゲストの所有が終わったと覚える（ホストのペーストボードは消さない）。ゲストの `MAX_CLIPBOARD` は max を覚える
9. 知らない type のメッセージは無視

## Constraints / Gotchas

- `CLIPBOARD_SELECTION` を名乗らないので、クリップボードのメッセージに選択の番号（u8 + 3 バイト）は付かない。名乗ると形式が変わる
- port の向きは実装時に QEMU の `ui/vdagent.c` の挙動と合わせて確かめる（`research-windows-clipboard.md`）
- QEMU で使うときは `-chardev socket` を `virtserialport,name=com.redhat.spice.0` に繋ぐ。このときは `qemu-vdagent` と Cocoa の画面のクリップボードは使わない（二重になる）
