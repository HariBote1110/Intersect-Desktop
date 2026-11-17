# V3 部品間インターフェース（固定）

すべて `VMMCore` モジュール（`public`）。V1/V2 の部品はそのまま使う。

```swift
// CFIFlash.swift — Intel/P30 コマンド体系の NOR フラッシュ（16 ビット × 2 枚、32 ビット幅）。仕様は v3-design.md の表
public final class CFIFlash: @unchecked Sendable {
    public static let blockSize = 0x40000                 // 256 KiB
    /// contents: 初期の中身。windowSize: 窓の大きさ（contents.count 以上。超えた部分は 0xFF と読める・書き込みは無視）
    public init(contents: [UInt8], windowSize: UInt64)
    /// 窓内オフセットからの読み出し（size = 1, 2, 4, 8、リトルエンディアン）
    public func read(offset: UInt64, size: Int) -> UInt64
    /// 窓内オフセットへの書き込み。中身が変わった範囲を返す（変わらなければ nil）
    @discardableResult public func write(offset: UInt64, size: Int, value: UInt64) -> Range<Int>?
    /// 今の中身（contents.count バイト）
    public var contents: [UInt8] { get }
    /// 想定外のコマンド等の警告を受け取る（既定 nil）
    public var onWarning: ((String) -> Void)?
}

// PL031.swift — PrimeCell RTC
public final class PL031: @unchecked Sendable {
    /// now: UNIX 時刻（秒）を返す関数
    public init(now: @escaping () -> UInt32)
    public func read(offset: UInt64, size: Int) -> UInt64
    public func write(offset: UInt64, size: Int, value: UInt64)
}
```

## DeviceTree.swift の変更

```swift
public enum BootMode: Sendable, Equatable {
    case kernel          // V1/V2。/chosen に bootargs と initrd
    case firmware        // V3。/chosen は stdout-path だけ。cfi-flash と pl031 のノードを足す
}
// MachineLayout に足すフィールド（既定値つきの init 引数として、末尾に追加）
public var bootMode: BootMode = .kernel
public var flashBase: UInt64 = 0                  // bank 0。bank 1 は flashBase + flashBankSize
public var flashBankSize: UInt64 = 0x0400_0000
public var rtcBase: UInt64 = 0x0901_0000
public var rtcSize: UInt64 = 0x1000
public var rtcSPI: UInt32 = 2
```

- `.kernel` のときの出力は V2 と 1 バイトも変えない（既存のテストがそのまま通ること）
- `.firmware` では `/memory` の reg を 1 組（16 バイト）に、`/chosen` を `stdout-path` だけにし、`/flash@0` と `/pl031@9010000` を足す（中身は v3-design.md）

## 統合（`Sources/vmm/main.swift`）

- `--firmware <file>`、`--vars <file>`（`--firmware` のとき必須）。`--kernel` / `--initrd` / `--append` と同時に指定したらエラー
- bank 0: ファイルを 16 KiB に切り上げたページ境界の領域に読み込み、`hv_vm_map(READ|EXEC)` で 0 番地に写す
- bank 1: `CFIFlash`（窓 64 MiB）。データアボートの振り分け順は PL011 → PL031 → CFIFlash（bank 1）→ PCI → bank 0 への書き込み（警告を出して無視し、PC += 4）→ 未知
- `CFIFlash.write` が範囲を返したら、その範囲を `--vars` のファイルに `pwrite` する（消去のときは `fsync` も）
- PSCI と CPU の初期状態は v3-design.md のとおり
