# VM 定義ファイル（JSON）スキーマ v1 / v2

v2（2026-11-17）は v1 に `backend`（どの仮想化の仕組みで動かすか）を足しただけ。v1 のファイルはそのまま読める。末尾の「v2: backend」を参照。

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

## v2: backend（2026-11-17）

### Decision

- PLAN.md §3 と §10。Windows のメインを自作 VMM にし、QEMU も VM ごとに選べるようにする。そのために VM 定義にバックエンドを持たせる。
- 型 `VMBackend`（`String` の raw value、`Codable`, `Equatable`, `Sendable`, `CaseIterable`）は `vz` = `"vz"`、`qemu` = `"qemu"`、`intersect` = `"intersect"`（自作 VMM）の 3 つ。
- `GuestOS.defaultBackend` は `linux-arm` → `vz`、`windows-arm` → `qemu`。自作 VMM が PLAN §3 の切り替え基準を満たしたら、`windows-arm` の既定値を `intersect` に変える（スキーマは変えない）。
- `GuestOS.supportedBackends` は `linux-arm` → `[vz, intersect]`、`windows-arm` → `[qemu, intersect]`。
- `VMDefinition.backend: VMBackend` は省略不可のプロパティ。`init` の引数は `backend: VMBackend? = nil` で、nil なら `guest.defaultBackend`。引数の位置は `guest` の直後。
- `schemaVersion` は 1 と 2 を受け付ける。`init` の既定値は 2 に変える（新しく作る VM は v2）。

### 読み込み（`init(from:)`）

- v1: `backend` キーがあれば `VMDefinitionError.backendRequiresSchemaVersion2` を投げる（デコード時点で投げる。値は見ない）。無ければ `guest.defaultBackend`。
- v2: `backend` は任意。無ければ `guest.defaultBackend`。未知の文字列は `DecodingError`。
- それ以外の版はデコードは通し、`validate()` の 1 番目で `.unsupportedSchemaVersion` を投げる（今まで通り）。

### 書き出し（`encode(to:)` を自前で書く）

- v1: 今まで通りのキーだけを書く（`backend` は書かない）。v1 で読んだファイルを読んで書き戻しても v1 のまま変わらない。
- v2: `backend` を必ず書く（既定値でも）。
- それ以外の版: v2 と同じく書く（validate を通らない値をエンコードすること自体は止めない）。

### 検証（`validate()`）

順序は v1 の 1〜8 のあと、次の 2 つをこの順で足す。v1 の 1 番目は「1 でも 2 でもない」に変わる。

9. `schemaVersion == 1` なのに `backend != guest.defaultBackend` → `.backendRequiresSchemaVersion2`
10. `backend` が `guest.supportedBackends` に無い → `.unsupportedBackend(guest: GuestOS, backend: VMBackend)`

### 使う側（あとで、別の作業で）

- CLI `intersect start` は `guest` ではなく `backend` で振り分ける: `qemu` は今の手順、`vz` は今の Linux と同じ 69、`intersect` は「自作 VMM のバックエンドはまだ使えない」で 69。
- `intersect create` に `--backend` を足す。

### Alternatives considered

- **`backend` を Optional のまま持つ**: 使う側が毎回既定値を解決することになるので見送り。v1 で書き戻すときに困らないよう、v1 の間は既定値以外を許さないことで「省略」と「既定値」を区別しなくて済むようにした。
- **v1 に `backend` を黙って足す**: 古い版のアプリが知らないキーを読み飛ばすかどうかに依存する。版を上げて明示する。
- **`intersect` を Linux に許さない**: 研究用 VMM は既に Linux を起動できる。許しておいて、使う側で「まだ使えない」と言えばよい。

## 表示解像度 display（2026-11-28）

- 任意の `display: { "width": Int, "height": Int }` を足した（`DisplayDefinition`）。スキーマ版は 2 のまま。`nil` のときは JSON に書かないので、既存の `vm.json` は再書き出しても同じバイト列になる（テストあり）。
- 範囲は ramfb の枠に合わせる: 幅 320...7680 かつ 8 の倍数、高さ 240...4320。Secant の virtio-gpu の範囲（各辺 1...16384）はこれより広いので、ramfb の範囲を使えば両方で通る。違反は `VMDefinitionError.invalidDisplaySize`。
- Secant だけが読む。QEMU などは無視する。Secant の planner は `display` があれば枠サイズとして `--display-size` の既定値より優先する。
- 既定値（`DisplayDefinition.defaultFrame`）は 1920x1080。
