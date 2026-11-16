# CLI（intersect コマンド）

## Decision

- 実行ファイル `intersect`（target `intersect`、`Sources/intersect/main.swift`）は引数と標準入出力を `IntersectCLI` に渡すだけの薄い層にする。
- 中身は library target `IntersectCLI`（`Sources/IntersectCLI/CommandRunner.swift`）に置き、テストは `IntersectCLITests` から直接呼ぶ。
- 外部依存なし（swift-argument-parser は使わない）。コマンドが少なく、手書きで十分なため。
- Phase A 初版のコマンドは VMStore を包む 4 つ。スナップショットと起動は後で追加する。

### API

```swift
public struct CommandRunner {
    /// - arguments: プログラム名を除いた引数
    /// - Returns: 終了コード
    public static func run(
        arguments: [String],
        environment: [String: String],
        standardOutput: (String) -> Void,
        standardError: (String) -> Void
    ) -> Int32
}
```

`standardOutput` / `standardError` には改行を含めた文字列を渡す（1 回の呼び出しで 1 行以上）。

### 保存先（root）の決め方

優先順に:
1. 引数のどこかにある `--root <dir>`（最初のもの。値が無ければ使い方の誤り）
2. 環境変数 `INTERSECT_ROOT`
3. `~/Library/Application Support/Intersect/VMs`（`~` は環境変数 `HOME`。`HOME` も無ければ `NSHomeDirectory()`）

`--root <dir>` は引数列から取り除いてからコマンドを解釈する。`--root` の値が空文字列なら使い方の誤り。

引数 `--` 以降は、`-` で始まっていてもオプションとして扱わず、すべて位置引数とする（`--` 自体は取り除く。`--` より後の `--root` も位置引数）。`-` で始まる VM 名や定義ファイル名を扱うため。

### コマンド

| コマンド | 動作 | 標準出力 |
| :--- | :--- | :--- |
| `list` | `VMStore.list()` | 正常なバンドル 1 つにつき `<name>\t<guest>\t<cpuCount>\t<memoryMiB>\n`（list の順）。続いて壊れたバンドル 1 つにつき `broken\t<ディレクトリ名>\n` |
| `create <定義 JSON のパス>` | ファイルを読み `VMDefinition.decode` → `VMStore.create` | バンドルのパス（`url.path`）+ `\n` |
| `show <name>` | `VMStore.load` | `definition.encoded()` の文字列 + `\n` |
| `delete <name> [--permanent]` | 既定は `.moveToTrash`、`--permanent` で `.permanent` | 何も出さない |
| `help` / `--help` / `-h` | 使い方を表示 | 使い方 |

### 終了コードとエラー

- 成功: `0`
- 使い方の誤り（コマンド無し、不明なコマンド、引数の数の誤り、不明なオプション、`--root` の値なし・空文字列）: `64`。標準エラーに `error: <説明>\n` と使い方を出す
- 実行時の失敗（VMStore / VMDefinition のエラー、ファイルが読めない等）: `1`。標準エラーに `error: <説明>\n`

エラーの説明文（英語）:

| エラー | 説明 |
| :--- | :--- |
| `VMStoreError.alreadyExists(n)` | `a VM named '<n>' already exists` |
| `VMStoreError.notFound(n)` | `no VM named '<n>'` |
| `VMStoreError.invalidBundleName(n)` | `'<n>' is not a valid VM name` |
| `VMStoreError.invalidDiskPath(p)` | `'<p>' is not a valid disk path` |
| `VMStoreError.inconsistentBundle(n)` | `the bundle for '<n>' is inconsistent with its vm.json` |
| `VMDefinitionError` 全般 | `invalid VM definition: <case の説明>`（説明文は実装に任せる） |
| その他 | `error.localizedDescription` |

## Alternatives considered

- **swift-argument-parser**: 便利だが依存が増え、ビルドが遅くなる。コマンド数が少ないうちは手書き。増えたら再検討。
- **JSON 出力（`--json`）**: スクリプトから使いたくなったら追加する。

## Constraints / Gotchas

- 「その他」のエラーの `localizedDescription` は OS の言語設定で日本語などになりうる（英語固定の方針と食い違う）。Phase A では許容し、必要になったら主要な Cocoa エラーを英語の固定文に割り当てる。

- `delete` の既定はゴミ箱。テストでは必ず `--permanent` を使う（ユーザーのゴミ箱を汚さない）。
- `list` の出力はタブ区切り。タブは制御文字（Cc）なので名前規則で禁止済みであり、列がずれることはない。
