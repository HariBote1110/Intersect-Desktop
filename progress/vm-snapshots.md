# スナップショット（VMSnapshotManager）

## Decision

- ディスクのスナップショットは APFS クローン（`clonefile(2)`）で取る。コピーオンライトなので作成は一瞬で、容量も差分しか使わない（PLAN.md §3）。
- VZ のマシン状態保存（休止）とは別概念。ここで扱うのはディスクと `vm.json` だけ（`machine-id` と `efi-vars.fd` は対象外。マシンの同一性はスナップショットをまたいで保つ）。**VM の停止中に行うのは呼び出し側の責任**（実行中かどうかは見ない）。
- 置き場所と型は `IntersectCore`（VZ 非依存）。ファイルは `Sources/IntersectCore/VMSnapshotManager.swift`。

### バンドル内の配置

```
win11.intersectvm/
  vm.json
  disk.img
  snapshots/
    <id>/
      snapshot.json     # VMSnapshot を JSON にしたもの
      disk.img          # 取得時点のディスクのクローン（バンドル内と同じ相対パス）
```

`<id>` は UUID の小文字文字列。

### API

```swift
public struct VMSnapshot: Codable, Equatable, Sendable {
    public var id: String          // UUID 小文字
    public var name: String
    public var createdAt: Date     // JSON では ISO 8601（秒精度、UTC）
    public var definition: VMDefinition   // 取得時点の vm.json の内容
}

public enum VMSnapshotError: Error, Equatable, Sendable {
    case invalidSnapshotName(String)
    case snapshotNotFound(String)          // 関連値は id
    case externalDiskNotSupported(String)  // 関連値は絶対パス
    case cloneFailed(path: String, errno: Int32)  // path は相対ディスクパス
    case invalidDiskPath(String)           // 関連値は相対ディスクパス
    case snapshotAlreadyExists(String)     // 関連値は id
}

public struct VMSnapshotManager: Sendable {
    public let bundle: VMBundle
    public init(bundle: VMBundle)
    public func create(name: String, date: Date = Date(), id: UUID = UUID()) throws -> VMSnapshot
    public func list() throws -> [VMSnapshot]
    public func restore(id: String) throws
    public func delete(id: String) throws
}
```

`date` と `id` を引数にしているのはテストのため。`snapshot.json` は `JSONEncoder`（`.prettyPrinted`, `.sortedKeys`、日付は `.iso8601`）で書く。`createdAt` は保存時に秒未満を切り捨てるので、`create` の返り値も切り捨て後の値にする（読み戻した値と一致させる）。

### create

1. 名前の検査 → 不正なら `.invalidSnapshotName(name)`。規則: 前後空白を除いて空でない、UTF-8 で 100 バイト以下、制御文字（一般カテゴリ Cc）を含まない。同じ名前の重複は許す。
2. 絶対パスのディスクがあれば `.externalDiskNotSupported(path)`（先頭のもの）。
3. 相対ディスクパスが `VMStore` と同じ規則（`progress/vm-store.md`）に違反すれば `.invalidDiskPath(path)`。
4. `snapshots/<id>/` に何か（リンク切れのシンボリックリンクを含む）が既にあれば `.snapshotAlreadyExists(id)`。
5. `snapshots/<id>/` を作り（`snapshots/` が無ければ作る）、相対ディスクを同じ相対パスへ `clonefile` する（サブディレクトリは作る。フラグは `CLONE_NOFOLLOW`）。`clonefile` が失敗したら `.cloneFailed(path:errno:)`。
6. `snapshot.json` を atomic に書く。`definition` は `bundle.definition`。
7. 5〜6 で失敗したら `snapshots/<id>/` を削除してから元のエラーを投げる。

1〜4 はファイルシステムに書き込まない。

### id の検査（restore / delete 共通）

引数 `id` が `UUID(uuidString:)` で解釈でき、かつその `uuidString.lowercased()` と完全に一致しなければ `.snapshotNotFound(id)`（ファイルシステムに触れる前。`../x` などでスナップショット置き場の外を指せないようにする）。

### list

- `snapshots/` が無ければ空配列。
- `snapshots/` 直下の各ディレクトリの `snapshot.json` を読む。読めない・デコードできないものは飛ばす。
- 並び順は `createdAt` の昇順、同時刻なら `id` の昇順。

### restore

1. `snapshots/<id>/snapshot.json` が無ければ `.snapshotNotFound(id)`。ファイルはあるが読めない・デコードできない場合は、そのエラーをそのまま投げる（`snapshotNotFound` にしない）。
2. スナップショットの定義の相対ディスクパスが規則に違反すれば `.invalidDiskPath(path)`（`snapshot.json` の書き換え対策）。
3. スナップショット内の各相対ディスクについて、バンドル内の同じ相対パスの隣に一時名（`.<ファイル名>.restoring`）でクローンを作り、`rename(2)` で元のディスクを置き換える（サブディレクトリは作る）。
4. 全ディスクの置き換え後、`snapshot.definition.encoded()` で `vm.json` を上書きする（atomic）。
5. スナップショット自体は残す（何度でも戻れる）。

スナップショットに無く、今の定義にだけあるディスクのファイルは消さない（そのまま残る）。

### delete

`snapshots/<id>/` が無ければ `.snapshotNotFound(id)`。あればディレクトリごと削除する。

## Alternatives considered

- **`FileManager.copyItem` を使う**: APFS では内部でクローンになるが、APFS 以外では黙って全コピーになり、数十 GB を複製しかねない。`clonefile` で明示的に失敗させる。
- **スナップショット名を一意にする**: GUI で同名を作りたい場面がある（「作業前」を何度も取る等）。識別は id で行う。
- **外部ディスクもクローンする**: バンドル外のボリュームは APFS とは限らず、クローン先の置き場も決まらない。Phase A では対象外。

## Constraints / Gotchas

- 2026-11-17 の GLM 5.3 実装レビューで、id 経由のパス脱出・既存 id の上書き・I/O エラーの握りつぶし・シンボリックリンク追従を指摘され、上の規則を追加した。

- `clonefile` は同一ボリューム内でしか使えない。バンドル内で完結させているのはこのため。
- `clonefile` は複製先が既にあると `EEXIST` で失敗する。restore で一時名を使い、`rename` で置き換えるのはこのため。
- restore の途中で失敗すると、一部のディスクだけが戻った状態になりうる（Phase A では許容。一時ファイルは失敗時に削除する）。
