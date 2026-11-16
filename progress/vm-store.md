# VM ディレクトリ管理（VMStore）

## Decision

- 1 VM = 1 ディレクトリ（バンドル）。名前は `<VM 名>.intersectvm`。中身は以下。
  ```
  <root>/
    win11.intersectvm/
      vm.json        # VMDefinition.encoded() の出力
      disk.img       # 相対パスのディスク。作成時に疎（sparse）ファイルとして確保
  ```
  スナップショット等は後でこのバンドル内に追加する。
- 管理は `IntersectCore` の `VMStore`（VZ 非依存）。保存先の親ディレクトリ `rootDirectory` は呼び出し側が渡す（既定パスはアプリ側で決める）。
- API（すべて同期・`throws`）:
  - `init(rootDirectory: URL)`
  - `create(_ definition: VMDefinition) throws -> VMBundle`
  - `load(named name: String) throws -> VMBundle`
  - `list() throws -> VMListing`
  - `delete(named name: String, mode: VMDeletionMode) throws`
- `VMBundle`（`Equatable`, `Sendable`）: `url`（バンドルのディレクトリ）, `definition`, `definitionURL`（= `url/vm.json`）, `diskURL(for: DiskDefinition) -> URL`。
- `VMListing`（`Equatable`, `Sendable`）: `bundles: [VMBundle]`（`definition.name` の昇順）, `brokenBundleURLs: [URL]`（`vm.json` が無い・読めない・検証に失敗したバンドル。URL の `lastPathComponent` 昇順）。
- `VMDeletionMode`: `.moveToTrash`（`FileManager.trashItem`）/ `.permanent`（`removeItem`）。GUI は既定でゴミ箱へ送る。

### create の手順

1. `definition.validate()`（`VMDefinitionError` はそのまま投げる）
2. 名前の検査 → 不正なら `VMStoreError.invalidBundleName(name)`
3. 相対ディスクパスの検査 → 不正なら `VMStoreError.invalidDiskPath(path)`
4. バンドルが既にあれば `VMStoreError.alreadyExists(name)`
5. `rootDirectory` が無ければ作成（中間ディレクトリ含む）、バンドルを作成
6. `vm.json` を書き込む
7. 相対パスのディスクを疎ファイルとして作成（サイズは `sizeGiB × 1024³` バイトちょうど、`FileHandle.truncate(atOffset:)`）。ディスクのサブディレクトリが必要なら作る。絶対パスのディスクは作成しない（既存イメージの参照として扱う）
8. 6〜7 で失敗したらバンドルごと削除してから元のエラーを投げる

1〜4 の検査はファイルシステムに何も書かない。

### 名前の規則（`invalidBundleName`）

- 前後空白を除いた値が元と異なる（前後に空白がある）
- `/` または `:` を含む
- `.` で始まる
- UTF-8 で 200 バイトを超える

（空の名前は `validate()` で `VMDefinitionError.emptyName` になるので、ここには来ない。）

### 相対ディスクパスの規則（`invalidDiskPath`）

`/` で始まらないパスを相対パスとし、`/` で区切った要素に `..` が 1 つでもあれば不正（バンドル外を指せないようにする）。空文字列も不正。`.` 要素は許可。

### load / delete

- `load(named:)`: バンドルが無ければ `VMStoreError.notFound(name)`。`vm.json` は `VMDefinition.decode(from:)` で読む（そのエラーはそのまま投げる）。
- `delete(named:mode:)`: バンドルが無ければ `VMStoreError.notFound(name)`。バンドルのディレクトリごと削除する。絶対パスのディスク（バンドル外）は消さない。

### list

- `rootDirectory` が存在しなければ空の `VMListing` を返す（エラーにしない）。
- 直下の `.intersectvm` で終わるディレクトリだけを対象にし、それ以外のファイル・ディレクトリは無視する。

## Alternatives considered

- **壊れたバンドルを黙って飛ばす**: ユーザーが VM が消えたと誤解するので不採用。`brokenBundleURLs` で GUI に出せるようにする。
- **削除は常に完全削除**: ディスクイメージは大きく取り返しがつかないので、ゴミ箱を選べるようにした。
- **ディスクを `vm.json` と別の場所にまとめる**: バンドルを丸ごとコピー・移動できる方が見通しがよいので同居させる。

## Constraints / Gotchas

- APFS は既定で大文字小文字を区別しない。`Win11` と `win11` は同じバンドルとして `alreadyExists` になりうる。テストはこの挙動に依存させない。
- 疎ファイルなので `sizeGiB` が大きくても作成直後の実使用量はほぼ 0。ファイルサイズ（論理サイズ）は `sizeGiB × 1024³` になる。
- テストでは `.moveToTrash` を使わない（ユーザーのゴミ箱を汚すため）。
