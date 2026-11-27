# アプリの日本語化（Localizable.strings）

## Decision
- 仕組み: `Packaging/en.lproj/Localizable.strings`（英語。値は鍵と同じ）と `Packaging/ja.lproj/Localizable.strings`（日本語）。`scripts/make-app.sh` が両方の `.lproj` を `Contents/Resources` にコピーする（署名の前）。
- `Packaging/Info.plist` は `CFBundleDevelopmentRegion` を `en`、`CFBundleLocalizations` を `[en, ja]` にした。
- 鍵は英語の原文。SwiftUI の `Text` / `Button` / `Label` / `Section` / `Toggle` / `Picker` / `TextField` / `LabeledContent` / `.alert` / `.help` / `.navigationTitle` のリテラル、`String(localized:)`、`NSAlert` の文字列が対象。
- 変数や補間を含む文字列は `%@`（String）、`%lld`（Int）の書式指定子になる。日本語側も同じ順で書式指定子を置く。
- 数値の桁区切りは各言語のロケールに従う（日本語でも `2,048 GiB`）。

## Alternatives considered
- `.xcstrings`: `swift build` では確実に処理されないため採らなかった。
- `Package.swift` に resources を足す: 配布物は `make-app.sh` が組み立てるので不要。

## 文字列を足す方法
1. `en.lproj` と `ja.lproj` の両方に同じ鍵を足す（`en` は値を鍵と同じにする）。
2. 画面の文字列は SwiftUI のリテラルか `String(localized:)` を使う。
3. `String` を返す関数や三項演算子の中の文字列は、`Text(String)` や `.help(String)` では検索されないので、`String(localized:)` で包む。
4. `swift test` で `AppLocalizationTests` が通ることを確かめる。

## テスト
`Tests/IntersectAppModelTests/AppLocalizationTests.swift`:
- 両ファイルが読めること、鍵の集合が一致すること、値が空でないこと、英語の値が鍵と同じこと。
- 書式指定子（`%@` / `%lld`）が言語間で一致すること。未翻訳がないこと（`CPU`・`Linux`・`Windows`・`OK` だけは例外）。
- ソースの `Text("…")` などのリテラル（補間なし）に、英語の鍵があること。
- 補間を含む鍵は、実際に `ja.lproj` のバンドルを引いて、日本語の文が出ることを確かめる（鍵の生成規則の確認を兼ねる）。

限界: 正規表現による走査なので、`return "…"` のような String 返しの文字列と、複数行にまたがる引数は見ない。`PreviewRenderer.swift` は `--render-previews` 用の開発ツールなので対象外。

## Constraints / Gotchas
- `swift run` や debug ビルドは `Bundle.main` に `.lproj` がないので英語のまま。日本語の確認はパッケージしたアプリで行う。
- 日付は `Locale.current` で整形する（以前は `en_US` 固定だった）。

## 英語のまま残しているもの
- `VMLaunchMessages.describe` が作る失敗理由（`IntersectRuntime` と CLI で共有。CLI は英語のままにする必要がある）。例: `the bundle is missing …`, `QEMU did not open … in time`, `… exited with status … during start-up`。アプリに表示される分は、後の段階でランタイム側の表示を切り替えて訳す。
- VM の guest 識別子（`windows-arm` / `linux-arm`）。詳細画面の見出しと「対応していません」の文に出る。
- バックエンド名（`QEMU` / `Apple Virtualization` / `Secant Engine`）と単位（`MiB` / `GiB` / `NAT`）。
- `Windows` / `Linux` / `CPU` / `OK` は日本語でも同じ綴り。
