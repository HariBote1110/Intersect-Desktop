# VMM 研究フォルダー

2026-11-28 に、このフォルダーの Swift のコードを本体のパッケージへ移しました。

- `Sources/VMMCore` → `Sources/SecantCore`（モジュール名も `SecantCore` に改名）
- `Sources/SecantNAT` → `Sources/SecantNAT`
- `Sources/vmm` → `Sources/secant`（実行ファイル名も `secant`）
- `Tests/VMMCoreTests` → `Tests/SecantCoreTests`
- `Tests/SecantNATTests` → `Tests/SecantNATTests`
- `vmm.entitlements` → `Packaging/secant.entitlements`

本体のビルドは、リポジトリのルートで `swift build`、ビルドと署名は `scripts/build-secant.sh` を使います。

このフォルダーに残したもの（`efi/` と各シェルスクリプト）は、研究の記録として残しています。
スクリプトは旧い配置（このフォルダーの `Package.swift` と `.build/debug/vmm`）を前提にしているため、そのままでは動きません。
