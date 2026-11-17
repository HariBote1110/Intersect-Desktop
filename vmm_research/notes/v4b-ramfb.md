# V4b 設計: ramfb（画面）

## 目的

edk2 の QemuRamfbDxe が fw_cfg の `etc/ramfb`（書き込み可、28 バイト）に画面の設定を書くと、GOP のフレームバッファがゲスト RAM 上にできる。VMM はその RAM を読み、画像にする。V4 では PNG に書き出して確かめる（ウィンドウ表示は本線のアプリで作る）。

## `etc/ramfb` の形式（28 バイト、すべてビッグエンディアン）

u64 Address、u32 FourCC、u32 Flags、u32 Width、u32 Height、u32 Stride。

- FourCC は 'XR24'（0x3432_5258 = XRGB8888。メモリ上は B, G, R, X の順）だけを受け付ける。他は無視して警告を出す
- 解像度は edk2 が 640×480 / 800×600 / 1024×768 から選ぶ

## インターフェース（固定、`RamFB.swift`）

```swift
public struct RamFBConfig: Equatable, Sendable {
    public var address: UInt64; public var fourCC: UInt32; public var flags: UInt32
    public var width: UInt32; public var height: UInt32; public var stride: UInt32
    /// 28 バイトの BE を解釈する。長さ違いや FourCC 違いは nil
    public init?(bytes: [UInt8])
}
public final class RamFB: @unchecked Sendable {
    public init(memory: GuestMemory)
    /// fw_cfg の onWrite から呼ぶ
    public func configure(_ bytes: [UInt8])
    public var config: RamFBConfig? { get }
    /// 今のフレームを RGBA8（width × height × 4、上から下）で返す。未設定か RAM の外なら nil
    public func snapshotRGBA() -> (width: Int, height: Int, pixels: [UInt8])?
    /// snapshotRGBA を PNG にして書く（ImageIO）。書けなければ throw
    public func writePNG(to url: URL) throws
}
```

## 統合（後で）

- `--firmware` のとき、`etc/ramfb` を fw_cfg に書き込み可で登録する
- `--screenshot <path>` を付けると、終了時（と SIGUSR1 を受けたとき）に PNG を書く
- 検証: edk2 の Boot Manager の画面（文字）が PNG に写っていること。画像の確認は、画像を読めるモデルに頼む
