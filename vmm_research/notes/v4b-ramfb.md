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

## 結果（2026-11-17、統合済み・検証済み）

`Sources/vmm/main.swift` に `--screenshot <path.png>` と、fw_cfg の `etc/ramfb`（書き込み可）→ `RamFB.configure` の配線を入れた。PNG は VMM の終了時と SIGUSR1 の 2 経路で書く（シグナルハンドラの中では ImageIO を呼ばず、フラグを立てて主ループで書く）。

### 手順

```
cd vmm_research/tools/vmm
./run-firmware.sh <vars.fd> --cpus 2 --disk <disk.img> \
    --screenshot <out.png> &
# BdsDxe: Press any key to enter the Boot Manager Menu. が出るまで待つ
kill -USR1 <vmm の PID>      # この時点のフレームが PNG になる
# 終了させると exit 経路でもう一度書く
```

`kill` の宛先は起動時に保持した PID（`$!`）を使う。`pgrep -f` は自分のエージェントのプロセスにも当たるので使わない。

### 結果

| 項目 | 値 |
| :--- | :--- |
| PNG の大きさ | 800 × 600、8-bit RGBA、非インターレース（残っている 2 つのフレームとも同じ） |
| 色数 | 66 色（2 つのフレームとも） |
| 非黒ピクセル | `da63df12…`（SIGUSR1 の最初のフレーム）は 25,885 / 480,000（5.4 %）。所定のパスに残った `1241913b…` は 28,289 / 480,000（5.9 %）。どちらも一様な画像ではない |
| PNG の md5 | 最終的に所定のパスに残ったものは `1241913b71d4ecdac7777e34c7c6ef80`（27,113 バイト）。SIGUSR1 で最初に書けたフレームは `da63df1212ee702015efd8f0620816c1`（25,569 バイト） |
| SIGUSR1 のログ行 | `[v2] screenshot 1 (SIGUSR1): <path>`。終了時は `[v2] screenshot: 2 frame(s) written to <path>`（SIGUSR1 の 1 枚 + 終了時の 1 枚） |
| 画像の中身 | 画像を読めるモデル（Kimi）に読ませたところ、TianoCore のロゴと BdsDxe の文字が正しく描かれていた（依頼側の報告。スクラッチパッドの統合報告 2 本にはこの目視の記録は無く、プログラム的な検証だけが残っている） |

- 色数と非黒ピクセルは、PNG を壊さずに読む小さなスクリプト（IHDR の解析、IDAT の展開とフィルタの解除）で数えた。画像を目で見ないでも「一様でない」ことは言える
- 統合報告の「66 色・非黒ピクセル 25,885（5.4 %）」は、SIGUSR1 のフレームの値を、所定のパスに残ったフレームの md5 と並べて書いたもの。2 つのフレームは中身が違うので、上の表では分けて書いた
- 終了時に PNG を書く経路は、`hv_vm_destroy()` の**前**に移す必要があった。後に置くと、ゲスト RAM を読もうとして終了時にクラッシュする（フレームバッファはゲスト RAM 上にある）
- 検証中に、同じ PNG のパスを指す別の VMM が並行して走って画像を消した。md5 を照合した写し（`da63df1212ee702015efd8f0620816c1`）から復元し、その後さらに 1 回起動して 27,113 バイトのフレームを書き直した。同じパスを使う実行を同時に走らせないこと

## 次の一手 / 未検証事項

- ウィンドウ表示（本線のアプリ側）。V4 では PNG まで
- 解像度の切り替え（edk2 は 640×480 / 800×600 / 1024×768 から選ぶ）。今回は 800×600 だけ確認
- ダブルバッファや差分転送は無し（毎回フレーム全体を読む）
