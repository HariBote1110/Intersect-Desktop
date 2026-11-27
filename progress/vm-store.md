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
- `VMStoreError`: `alreadyExists(String)`, `notFound(String)`, `invalidBundleName(String)`, `invalidDiskPath(String)`, `inconsistentBundle(String)`（関連値はすべて VM 名、`invalidDiskPath` だけはパス）。
- `VMDeletionMode`: `.moveToTrash`（`FileManager.trashItem`）/ `.permanent`（`removeItem`）。GUI は既定でゴミ箱へ送る。

### create の手順

1. `definition.validate()`（`VMDefinitionError` はそのまま投げる）
2. 名前の検査 → 不正なら `VMStoreError.invalidBundleName(name)`
3. 相対ディスクパスの検査 → 不正なら `VMStoreError.invalidDiskPath(path)`
4. バンドルのパスに何かが既にあれば `VMStoreError.alreadyExists(name)`。シンボリックリンクは辿らずに判定する（リンク切れのシンボリックリンクも「ある」とみなす。`FileManager.attributesOfItem(atPath:)` が成功するかで判定）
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
- 制御文字（Unicode の一般カテゴリ Cc。例: U+0000, U+000A, U+007F）を含む

（空の名前は `validate()` で `VMDefinitionError.emptyName` になるので、ここには来ない。）

### 相対ディスクパスの規則（`invalidDiskPath`）

`/` で始まらないパスを相対パスとする。相対パスは以下のどれかに当たれば不正。

- 空文字列
- 制御文字（一般カテゴリ Cc）を含む（NUL がファイル名で `%00` に化けるのを防ぐ）
- 正規化すると空になる（`.` や `./.` など。バンドルのディレクトリ自体を指してしまう）
- `/` で終わる（末尾が空要素。`disks/` がファイル `disks` として作られるのを防ぐ）
- `/` で区切った要素に `..` が 1 つでもある（バンドル外を指せないようにする）
- 正規化したパスが予約名 `vm.json` / `machine-id` / `efi-vars.fd` のどれか、または最初の要素が `snapshots` か `qemu`（定義ファイル・VZ が使うファイル・スナップショット置き場・QEMU 用ディレクトリを上書きしないため）
- 正規化したパスが、先に現れた別の相対ディスクと同じ（2 つめのパスで報告）

正規化: `/` で区切り、空要素と `.` 要素を取り除いて `/` で結合する（`./a//b.img` → `a/b.img`）。`.` 要素そのものは許可。

複数のディスクがある場合は、先頭のディスクから順に上の規則を当て、最初に見つかった不正なパスを報告する。

### バンドルの整合性（`inconsistentBundle`）

読み込んだ `vm.json` が以下のどれかに当たるバンドルは「整合しない」とする。

- `definition.name` が上の名前規則に違反する
- ディレクトリ名が `"\(definition.name).intersectvm"` と一致しない（Finder での改名など）
- 相対ディスクパスが上の規則に違反する

`vm.json` を手で書き換えてバンドル外を指させたり、別の場所のバンドルを名前で操作させたりするのを防ぐため。

### load / delete

- どちらも最初に引数 `name` を名前規則で検査し、違反なら `VMStoreError.invalidBundleName(name)`（ファイルシステムに触れる前）。
- `load(named:)`: バンドルが無ければ `VMStoreError.notFound(name)`。`vm.json` は `VMDefinition.decode(from:)` で読む（そのエラーはそのまま投げる）。整合しなければ `VMStoreError.inconsistentBundle(name)`。
- `delete(named:mode:)`: バンドルのパスに何も無ければ `VMStoreError.notFound(name)`。存在判定は create 手順 4 と同じくシンボリックリンクを辿らない（リンク切れのリンクも消せる。リンクの場合はリンク自体を消し、リンク先は消さない）。バンドルのディレクトリごと削除する（中身は読まないので、壊れた・整合しないバンドルも消せる）。絶対パスのディスク（バンドル外）は消さない。

### list

- `rootDirectory` が存在しなければ空の `VMListing` を返す（エラーにしない）。
- 直下の `.intersectvm` で終わるディレクトリだけを対象にし、それ以外のファイル・ディレクトリは無視する。ディレクトリを指すシンボリックリンクはディレクトリとして扱う（辿って判定）。
- `vm.json` が無い・デコードできない・検証に失敗した・整合しないバンドルは `brokenBundleURLs` に入れる。
- リンク切れのシンボリックリンク（名前が `.intersectvm` で終わるもの）も `brokenBundleURLs` に入れる。リンク先がディレクトリでない（ファイルを指す）場合は無視する。

## Alternatives considered

- **壊れたバンドルを黙って飛ばす**: ユーザーが VM が消えたと誤解するので不採用。`brokenBundleURLs` で GUI に出せるようにする。
- **削除は常に完全削除**: ディスクイメージは大きく取り返しがつかないので、ゴミ箱を選べるようにした。
- **ディスクを `vm.json` と別の場所にまとめる**: バンドルを丸ごとコピー・移動できる方が見通しがよいので同居させる。

## Constraints / Gotchas

- APFS は既定で大文字小文字を区別しない。`Win11` と `win11` は同じバンドルとして `alreadyExists` になりうる。テストはこの挙動に依存させない。
- 疎ファイルなので `sizeGiB` が大きくても作成直後の実使用量はほぼ 0。ファイルサイズ（論理サイズ）は `sizeGiB × 1024³` になる。
- テストでは `.moveToTrash` を使わない（ユーザーのゴミ箱を汚すため）。
- `URL.appendingPathComponent` は `..` をそのまま残す。パスの安全性は文字列の規則で先に弾く。
- 手順 8 のロールバック自体が失敗した場合は、元のエラーを優先して投げる（ロールバックの失敗は握りつぶす）。残骸は次回 `alreadyExists` として見える。
- `.intersectvm` だけの名前（先頭が `.`）は作成できないので、`list` では扱いを定めない。
- 相対ディスクパスの検査関数（`VMStore.firstInvalidRelativeDiskPath(in:)`）はモジュール内（internal）で共有し、スナップショットも同じ規則を使う。
- `VMBundle` は `VMStore` の `create` / `load` / `list` から得たものだけを使うこと。手で組み立てた `VMBundle` の `diskURL(for:)` は安全性を保証しない。
- 2026-11-16 の GLM 5.3 レビューで、整数あふれ・名前経由のパス脱出・`vm.json` の上書き・シンボリックリンクの扱いを指摘され、上の規則を追加した。2026-11-17 の GLM 5.3 / Kimi K2.7 の再レビューで、ディスクパスの制御文字・空になる正規化・リンク切れの扱いを追加した。

### 設定の変更 `update(named:_:)`（2026-11-28）

- 呼び出し側が停止中であることを保証する（ストアは実行中かどうかを知らない）。
- 名前は変えられない（`nameChangeNotAllowed`）。ディスクの数・順序・パスも変えられない（`diskLayoutChangeNotAllowed`）。
- ディスクは大きくするだけ（`diskShrinkNotAllowed`）。大きくしたとき、実体が通常ファイルで論理サイズより小さければ `truncate` でスパースに伸ばす（データは書かない）。存在しないファイルは触らない。
- 変更後の定義は `validate()` を通らなければ何も書かない。`vm.json` はアトミックに書く。
