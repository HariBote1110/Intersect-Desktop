# vars フラッシュを読み出し時は RAM として直接マップする

## 目的 / 仮説

V3〜V4a の起動では、データアボート（約 30 万回）の大半が vars フラッシュ（bank 1、0x0400_0000〜）の読み出しから来ている（`v3-uefi-boot.md`、V4a の `--trace-mmio-stats`）。CFI フラッシュは read-array モードの間、読み出しが普通のメモリと同じなので、その間だけ中身を読み取り専用でゲストにマップすれば読み出しの exit が消える。書き込み（コマンド）は読み取り専用のマップに当たってデータアボートになり、今まで通り CFIFlash が処理する。

- 期待: firmware 起動でのデータアボートが 1 桁以上減り、BDS までの時間が縮む（V3 の 5.3〜6.1 s が基準）
- 反証: 減らない、または変数の書き込み（コミット）が壊れる・失われる

## 仕組み

1. CFIFlash が中身を、ページ境界に揃えたホストメモリ（16 KiB 単位に切り上げ、端数は 0xFF）に持つ。`contents` は今まで通り `contents.count` バイトを返す
2. read-array モードに入ったとき・出たときに通知する（ロックの外で、新しい状態を渡す）
3. 統合側（main.swift、V4a の統合が終わってから）:
   - 起動時と「read-array に入った」通知で `hv_vm_map(mappablePointer, bank1Base, mappableSize, HV_MEMORY_READ)`
   - 「read-array を出た」通知で `hv_vm_unmap`。以後の読み出しは状態（ステータス・ID 等）を返す必要があるのでデータアボートで処理する
   - 書き込みは常にデータアボートで届く（読み取り専用マップへの書き込み、または未マップ）
4. 他の vCPU が同時に読んでいても、中身は同じホストメモリなので書き換えはすぐ見える

## インターフェース（CFIFlash に追加）

```swift
/// ページ境界（16 KiB）に揃えたホストメモリ。中身の先頭を指し、model の寿命の間有効
public var mappablePointer: UnsafeMutableRawPointer { get }
/// contents.count を 16 KiB の倍数に切り上げたもの。端数は 0xFF
public var mappableSize: Int { get }
/// いま read-array モードか
public var isInReadArrayMode: Bool { get }
/// read-array モードに入る・出るたびに、ロックの外から新しい状態で呼ぶ。同じ状態への遷移では呼ばない
public var onReadArrayModeChange: ((Bool) -> Void)?
```

## 未検証事項

- HVF で読み取り専用マップへの書き込みが ISV 付きのデータアボートとして届くこと（届かなければ unmap/map を書き込みごとに切り替える案に戻す）
- map / unmap の頻度（edk2 の変数書き込み 1 回で数回の遷移）による遅さ

## 実装メモ（CFIFlash 側、2026-11-17）

- 通知はロックの外で呼ぶため、2 つの vCPU が同時に遷移させると「出た」「入った」の届く順が入れ替わりうる。統合側は通知を受けたら自分のロックの中で `isInReadArrayMode` を読み直し、マップの状態をそれに合わせる（通知の引数をそのまま信じない）
- 初期状態（read-array）は通知されない。統合側は起動時に一度マップする
- `contents` は毎回 `contents.count` バイトを複製する。書き戻しで頻繁に呼ぶなら範囲を指定して読む口を足す
