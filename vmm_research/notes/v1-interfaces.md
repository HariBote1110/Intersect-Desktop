# V1 部品間インターフェース（固定）

すべて `V1Core` モジュール（`public`）。`v1` 実行ファイルから `import V1Core` で使う。

```swift
// FDT.swift — Devicetree Specification v0.4 の flattened 形式（version 17, last_comp_version 16）
public struct FDTBuilder {
    public init()
    public mutating func beginNode(_ name: String)          // ルートは ""
    public mutating func endNode()
    public mutating func property(_ name: String, u32: UInt32)
    public mutating func property(_ name: String, u32s: [UInt32])
    public mutating func property(_ name: String, u64s: [UInt64])   // 各値を big-endian 64 ビット（2 セル）で
    public mutating func property(_ name: String, string: String)   // NUL 終端
    public mutating func property(_ name: String, strings: [String]) // 各要素を NUL 終端で連結
    public mutating func property(_ name: String, bytes: [UInt8])
    public mutating func flag(_ name: String)                        // 値の無いプロパティ
    public func finish() -> [UInt8]     // ヘッダ + メモリ予約ブロック（空） + 構造ブロック + 文字列ブロック
}

// DeviceTree.swift
public struct MachineLayout: Sendable {
    public var ramBase: UInt64
    public var ramSize: UInt64
    public var gicDistributorBase: UInt64
    public var gicDistributorSize: UInt64
    public var gicRedistributorBase: UInt64
    public var gicRedistributorSize: UInt64
    public var uartBase: UInt64          // 0x0900_0000
    public var uartSize: UInt64          // 0x1000
    public var uartSPI: UInt32           // SPI 番号（INTID - 32）。1
    public var initrdStart: UInt64?
    public var initrdEnd: UInt64?
    public var bootArgs: String
    public init(ramBase: UInt64, ramSize: UInt64, gicDistributorBase: UInt64, gicDistributorSize: UInt64,
                gicRedistributorBase: UInt64, gicRedistributorSize: UInt64, uartBase: UInt64, uartSize: UInt64,
                uartSPI: UInt32, initrdStart: UInt64?, initrdEnd: UInt64?, bootArgs: String)
}
public func buildDeviceTree(_ layout: MachineLayout) -> [UInt8]

// PL011.swift — スレッド安全（内部でロック）。vCPU スレッドが read/write、標準入力スレッドが receive を呼ぶ
public final class PL011: @unchecked Sendable {
    /// raiseInterrupt: 割り込み線の状態（(RIS & IMSC) != 0）が変わったときだけ呼ぶ。レベルトリガ。
    /// transmit: DR への書き込み 1 バイトごとに呼ぶ。
    public init(raiseInterrupt: @escaping @Sendable (Bool) -> Void, transmit: @escaping @Sendable (UInt8) -> Void)
    public func read(offset: UInt64, size: Int) -> UInt64
    public func write(offset: UInt64, size: Int, value: UInt64)
    public func receive(_ byte: UInt8)   // 受信 FIFO に積む
}
```
