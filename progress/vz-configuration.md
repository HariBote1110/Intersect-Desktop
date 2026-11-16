# VZ 構成の組み立て（VZConfigurationBuilder）

## Decision

- 新しい target `IntersectVZ`（`IntersectCore` と Apple の Virtualization.framework に依存）を作り、`VMBundle` から `VZVirtualMachineConfiguration` を組み立てる部分だけをここに置く。起動・停止の制御は別単位。
- ファイル: `Sources/IntersectVZ/VZConfigurationBuilder.swift`。テスト: `Tests/IntersectVZTests/VZConfigurationBuilderTests.swift`。
- 組み立てた構成には最後に `validate()` をかける。これは entitlement 無しでも動く（`VZVirtualMachine` を作って起動するには entitlement と署名が必要。それは起動単位で扱う）。
- クリップボード共有は SPICE agent（`VZSpiceAgentPortAttachment`、`sharesClipboard = true`）を使う。ゲスト側は既存の spice-vdagent を入れる（PLAN.md §3「既存の公開エージェントが使える範囲では無理に自作しない」）。

### API

```swift
public struct VZBuildOptions {
    /// シリアルコンソールの入出力。definition.serialConsole が true のときだけ使う。
    public var serialPort: (read: FileHandle, write: FileHandle)?
    public init(serialPort: (read: FileHandle, write: FileHandle)? = nil)
}

public enum VZBuildError: Error, Equatable, Sendable {
    case cpuCountExceedsHost(requested: Int, maximum: Int)
    case memoryExceedsHost(requestedMiB: Int, maximumMiB: Int)
    case diskImageMissing(String)          // 関連値は diskURL(for:).path
    case sharedFolderMissing(String)       // 関連値は hostPath
    case serialPortRequired                // serialConsole が true なのに serialPort が nil
}

public enum VZConfigurationBuilder {
    public static func makeConfiguration(
        for bundle: VMBundle,
        options: VZBuildOptions = VZBuildOptions()
    ) throws -> VZVirtualMachineConfiguration
}
```

### 検査（構成を作る前、この順）

1. `cpuCount > VZVirtualMachineConfiguration.maximumAllowedCPUCount` → `.cpuCountExceedsHost`
2. `memoryMiB × 1024² > maximumAllowedMemorySize` → `.memoryExceedsHost`（maximumMiB は切り捨て）
3. 各ディスクのファイルが無い → `.diskImageMissing`（先頭から）
4. 各共有フォルダの `hostPath` がディレクトリとして無い → `.sharedFolderMissing`（先頭から）
5. `serialConsole == true` かつ `options.serialPort == nil` → `.serialPortRequired`

`cpuCount` / `memoryMiB` の下限側は VZ の最小値より `VMDefinition` の検証（1 CPU, 1024 MiB）の方が厳しいか同等なので見ない。

### 構成の中身

| 項目 | 設定 |
| :--- | :--- |
| CPU / メモリ | `cpuCount`、`memoryMiB × 1024²` バイト |
| プラットフォーム | `VZGenericPlatformConfiguration`。`machineIdentifier` は `<bundle>/machine-id`（`dataRepresentation` をそのまま保存）から読む。無ければ新規に作って保存する |
| ブートローダ | `VZEFIBootLoader`。変数ストアは `<bundle>/efi-vars.fd`。無ければ `VZEFIVariableStore(creatingVariableStoreAt:)` で作る |
| ストレージ | ディスクごとに `VZVirtioBlockDeviceConfiguration` + `VZDiskImageStorageDeviceAttachment(url: diskURL(for:), readOnly:)`。定義の順 |
| ネットワーク | `VZVirtioNetworkDeviceConfiguration` + `VZNATNetworkDeviceAttachment` を 1 つ |
| 共有フォルダ | フォルダごとに `VZVirtioFileSystemDeviceConfiguration(tag:)` + `VZSingleDirectoryShare(VZSharedDirectory(url:, readOnly:))`。定義の順 |
| シリアル | `serialConsole == true` のときだけ `VZVirtioConsoleDeviceSerialPortConfiguration` + `VZFileHandleSerialPortAttachment(fileHandleForReading:fileHandleForWriting:)` を 1 つ |
| クリップボード | `VZVirtioConsoleDeviceConfiguration` に、名前 `VZSpiceAgentPortAttachment.spiceAgentPortName` のポートを 1 つ。attachment は `VZSpiceAgentPortAttachment`（`sharesClipboard = true`） |
| 画面 | `VZVirtioGraphicsDeviceConfiguration`、scanout 1 つ（1920×1080） |
| 入力 | `VZUSBKeyboardConfiguration` と `VZUSBScreenCoordinatePointingDeviceConfiguration` |
| その他 | `VZVirtioEntropyDeviceConfiguration`、`VZVirtioTraditionalMemoryBalloonDeviceConfiguration`、`VZVirtioSocketDeviceConfiguration`（将来の自作エージェント用）を各 1 つ |

最後に `configuration.validate()` を呼び、失敗すればそのエラーを投げる。

## Alternatives considered

- **Linux は `VZLinuxBootLoader`（カーネル直起動）**: 配布 ISO から普通に入れられる EFI に揃えた方が Linux / Windows で手順が同じになる。
- **自作のクリップボードエージェント**: SPICE で足りるうちは作らない。Windows ARM で SPICE が使えるかは調査中（`progress/research-windows-arm-guest.md`）。

## Constraints / Gotchas

- `machine-id` と `efi-vars.fd` は初回の組み立てで作られる。2 回目以降は同じものを使う（ゲスト OS がハードウェアの同一性を保つため）。
- テストでは 1 GiB の疎ファイルのディスクで十分（中身は読まれない）。
- `VZVirtualMachineConfiguration` は `Sendable` ではない。テストは `@MainActor` 等で隔離しなくてよいが、並行に共有しないこと。
