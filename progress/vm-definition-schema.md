# VM 定義ファイル（JSON）スキーマ v1

## Decision

- VM の構成は 1 VM = 1 JSON ファイルで持つ（PLAN.md §2-3「宣言的な VM 定義」）。
- 読み書きと検証は VZ に依存しない純 Swift ライブラリ `IntersectCore` に置く。GUI・CLI・VZ バックエンドはすべてこれを経由する。テストも VZ なしで回せる。
- 型は `VMDefinition`（`Codable`, `Equatable`, `Sendable`）。JSON のキー名は Swift のプロパティ名と同じ（camelCase）。
- `VMDefinition.decode(from: Data)` は「デコード → `validate()`」を一度に行う。デコードできない JSON は `DecodingError` をそのまま投げ、値の不正は `VMDefinitionError` を投げる。
- `encoded()` は `.prettyPrinted` + `.sortedKeys` で出力する（差分が読みやすく、決定的）。

### 例

```json
{
  "schemaVersion": 1,
  "name": "win11",
  "guest": "windows-arm",
  "cpuCount": 4,
  "memoryMiB": 8192,
  "disks": [{ "path": "disk.img", "sizeGiB": 64 }],
  "network": { "mode": "nat" },
  "sharedFolders": [{ "tag": "home", "hostPath": "/Users/me/Shared" }],
  "serialConsole": false
}
```

### フィールド

| キー | 型 | 必須 | 既定値 | 備考 |
| :--- | :--- | :--- | :--- | :--- |
| `schemaVersion` | Int | 必須 | — | 現在 `1` のみ受け付ける |
| `name` | String | 必須 | — | 前後空白を除いて空ならエラー |
| `guest` | `GuestOS` | 必須 | — | `"linux-arm"` / `"windows-arm"` |
| `cpuCount` | Int | 必須 | — | 1 以上 |
| `memoryMiB` | Int | 必須 | — | 1024 以上 |
| `disks` | `[DiskDefinition]` | 必須 | — | 1 個以上 |
| `disks[].path` | String | 必須 | — | VM ディレクトリからの相対パスまたは絶対パス |
| `disks[].sizeGiB` | Int | 必須 | — | 1 以上 65536 以下（64 TiB） |
| `disks[].readOnly` | Bool | 任意 | `false` | |
| `network` | `NetworkDefinition` | 任意 | `{ "mode": "nat" }` | Phase A は `NetworkMode.nat` のみ |
| `sharedFolders` | `[SharedFolderDefinition]` | 任意 | `[]` | |
| `sharedFolders[].tag` | String | 必須 | — | virtio-fs のタグ。空でなく UTF-8 で 36 バイト以下、VM 内で重複不可 |
| `sharedFolders[].hostPath` | String | 必須 | — | |
| `sharedFolders[].readOnly` | Bool | 任意 | `false` | |
| `serialConsole` | Bool | 任意 | `false` | |

### 検証（`validate()`）の順序とエラー

最初に見つかった 1 件だけを投げる。順序は以下で固定。

1. `schemaVersion != 1` → `.unsupportedSchemaVersion(Int)`
2. `name` が空白のみ → `.emptyName`
3. `cpuCount < 1` → `.invalidCPUCount(Int)`
4. `memoryMiB < 1024` → `.insufficientMemory(Int)`
5. `disks` が空 → `.noDisks`
6. `sizeGiB < 1` または `sizeGiB > 65536` のディスク（先頭から） → `.invalidDiskSize(Int)`
7. 空または 36 バイト超のタグ（先頭から） → `.invalidSharedFolderTag(String)`
8. 重複タグ（2 回目に現れた時点） → `.duplicateSharedFolderTag(String)`

`VMDefinitionError` は `Error`, `Equatable`, `Sendable`。

## Alternatives considered

- **キーを snake_case にする**: 他ツールとの親和性はあるが、Swift 側に `CodingKeys` の対応表が増えるだけなので見送り。
- **全エラーを集めて返す**: GUI でまとめて表示したくなったら追加する。v1 では最初の 1 件で十分。
- **最小メモリを 512 MiB にする**: Windows 11 ARM を想定すると下限としても低すぎるので 1024 MiB にした。

## Constraints / Gotchas

- `sizeGiB` の上限は、バイト換算（`sizeGiB × 1024³`）が 64 ビット整数をあふれてクラッシュするのを防ぐためのもの（GLM 5.3 のレビューで発見、2026-11-16）。
- virtio-fs のタグ長は仕様上 36 バイトが上限。文字数ではなく UTF-8 のバイト数で数える。
- 任意キーの既定値は独自の `init(from:)` で `decodeIfPresent` を使って入れる。`encoded()` は既定値も含めて全キーを出力する。
