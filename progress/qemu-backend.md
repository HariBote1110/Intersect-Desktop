# QEMU バックエンド（Windows 11 ARM）— 起動計画の組み立てと QMP

## Decision

- 新しい target `IntersectQEMU`（`IntersectCore` に依存、外部依存なし）。この単位では **プロセスを起動しない純粋な部分** だけを作る:
  1. `QEMULaunchPlanner`: `VMBundle` と起動オプションから、swtpm と qemu-system-aarch64 の引数列を組み立てる（ファイルにも触れない）
  2. `QEMUBundlePreparer`: 起動前にバンドル内へ必要なファイル（変数ストア・TPM 状態ディレクトリ・UUID）を用意する
  3. `QMPClient`: QMP（JSON 行プロトコル）を UNIX ソケットで話すクライアント
- プロセスの起動・停止・監視（swtpm → qemu の順、終了処理）は次の単位で作る。
- 構成の根拠は `progress/research-qemu-windows-arm.md`。QEMU と swtpm は当面 Homebrew のもの（`/opt/homebrew/bin`）を前提にし、パスは引数で受け取る（同梱は PLAN.md §10 で後日決める）。

### バンドル内のファイル

QEMU 用のファイルはすべて `<bundle>/qemu/` に置く（VZ の `efi-vars.fd` とは形式が違うので混ぜない）。

| パス | 中身 | 作るもの |
| :--- | :--- | :--- |
| `qemu/efi-vars.fd` | UEFI 変数ストア | `QEMUBundlePreparer`（無ければテンプレートをコピー） |
| `qemu/tpm/` | swtpm の状態 | `QEMUBundlePreparer`（無ければ作る） |
| `qemu/uuid` | VM の UUID（小文字文字列 + 改行） | `QEMUBundlePreparer`（無ければ生成） |
| `qemu/serial.log` | シリアル出力 | QEMU（`serialConsole == true` のとき） |

`qemu` はバンドルの予約ディレクトリとし、相対ディスクパスの最初の要素に使えない（`progress/vm-store.md` に追記する）。

### ソケット

UNIX ソケットのパスは 104 バイト未満という OS の制限があり、バンドルのパスは長くなりうる。そのためソケットはバンドルに置かず、呼び出し側が渡す短いディレクトリ `socketDirectory` に `qmp.sock` と `swtpm.sock` を置く。どちらかのパスが UTF-8 で 103 バイトを超えたら `.socketPathTooLong(path)`。

### API

```swift
public struct QEMUToolPaths: Sendable, Equatable {
    public var qemuSystem: URL          // qemu-system-aarch64
    public var swtpm: URL
    public var firmwareCode: URL        // edk2-aarch64-code.fd
    public var firmwareVarsTemplate: URL // edk2-aarch64-vars.fd
    public init(qemuSystem: URL, swtpm: URL, firmwareCode: URL, firmwareVarsTemplate: URL)
    /// /opt/homebrew/bin/... と /opt/homebrew/share/qemu/... を指す既定値
    public static let homebrew: QEMUToolPaths
}

public enum QEMUGraphics: String, Sendable, Equatable { case ramfb, virtioGPU }

public struct QEMULaunchOptions: Sendable, Equatable {
    public var socketDirectory: URL
    public var installMedia: [URL] = []       // ISO。usb-storage の CD として順に接続
    public var graphics: QEMUGraphics = .ramfb
    public var clipboard: Bool = false        // true で qemu-vdagent を付ける（viogpudo / vioserial 導入後に使う想定）
    public var startPaused: Bool = true       // -S。QMP で cont するまで止めておく
    public init(socketDirectory: URL, installMedia: [URL] = [], graphics: QEMUGraphics = .ramfb,
                clipboard: Bool = false, startPaused: Bool = true)
}

public struct QEMULaunchPlan: Sendable, Equatable {
    public var swtpmExecutable: URL
    public var swtpmArguments: [String]
    public var qemuExecutable: URL
    public var qemuArguments: [String]
    public var qmpSocket: URL
    public var swtpmSocket: URL
    public var warnings: [String]             // 無視した設定（共有フォルダ等）の説明（英語）
}

public enum QEMUBackendError: Error, Equatable, Sendable {
    case unsupportedGuest(String)             // guest の rawValue。windows-arm 以外
    case socketPathTooLong(String)
    case notPrepared(String)                  // 必要なファイルの相対パス（"qemu/efi-vars.fd" 等）
    case corruptUUID
}

public enum QEMULaunchPlanner {
    /// ファイルシステムには書き込まない。qemu/uuid と qemu/efi-vars.fd が無ければ .notPrepared。
    public static func makePlan(bundle: VMBundle, tools: QEMUToolPaths, options: QEMULaunchOptions) throws -> QEMULaunchPlan
}

public enum QEMUBundlePreparer {
    /// 冪等。既にあるものは変更しない。uuid が壊れていれば .corruptUUID。
    public static func prepare(bundle: VMBundle, tools: QEMUToolPaths) throws
}
```

### makePlan の検査（この順）

1. `bundle.definition.validate()`
2. `guest != .windowsARM` → `.unsupportedGuest`
3. ソケットパスの長さ → `.socketPathTooLong`
4. `qemu/uuid` が無い → `.notPrepared("qemu/uuid")`、読めても UUID として解釈できない → `.corruptUUID`
5. `qemu/efi-vars.fd` が無い → `.notPrepared("qemu/efi-vars.fd")`

### swtpm の引数（この順）

`socket`, `--tpm2`, `--tpmstate`, `dir=<bundle>/qemu/tpm`, `--ctrl`, `type=unixio,path=<swtpmSocket>,terminate`, `--log`, `level=1`

### qemu の引数（この順。値の中のパスは `URL.path`）

| 順 | 引数 | 条件 |
| :--- | :--- | :--- |
| 1 | `-name`, `<definition.name>` | |
| 2 | `-uuid`, `<qemu/uuid の値>` | |
| 3 | `-nodefaults` | |
| 4 | `-machine`, `virt,gic-version=3` | |
| 5 | `-accel`, `hvf`, `-cpu`, `host` | |
| 6 | `-smp`, `<cpuCount>`, `-m`, `<memoryMiB>` | |
| 7 | `-drive`, `if=pflash,format=raw,readonly=on,unit=0,file=<firmwareCode>` | |
| 8 | `-drive`, `if=pflash,format=raw,unit=1,file=<bundle>/qemu/efi-vars.fd` | |
| 9 | `-chardev`, `socket,id=chrtpm,path=<swtpmSocket>`, `-tpmdev`, `emulator,id=tpm0,chardev=chrtpm`, `-device`, `tpm-tis-device,tpmdev=tpm0` | |
| 10 | ディスクごと（i = 0, 1, ...）: `-device`, `nvme,drive=disk<i>,serial=disk<i>[,bootindex=0]`、`-drive`, `if=none,id=disk<i>,format=raw,file=<diskURL>,discard=unmap,detect-zeroes=unmap[,readonly=on]` | bootindex は i = 0 のみ。readonly は readOnly のとき |
| 11 | `-device`, `qemu-xhci`, `-device`, `usb-kbd`, `-device`, `usb-tablet` | |
| 12 | インストール媒体ごと（j = 0, 1, ...）: `-device`, `usb-storage,drive=media<j>,removable=on[,bootindex=1]`、`-drive`, `if=none,id=media<j>,media=cdrom,format=raw,readonly=on,file=<path>` | bootindex は j = 0 のみ |
| 13 | `-device`, `ramfb` または `-device`, `virtio-gpu-pci` | graphics |
| 14 | `-display`, `cocoa` | |
| 15 | `-netdev`, `user,id=net0`, `-device`, `virtio-net-pci,netdev=net0,mac=<MAC>` | network.mode == .nat（常に） |
| 16 | `-device`, `virtio-serial-pci`, `-chardev`, `qemu-vdagent,id=vdagent,clipboard=on`, `-device`, `virtserialport,chardev=vdagent,name=com.redhat.spice.0` | clipboard |
| 17 | `-serial`, `file:<bundle>/qemu/serial.log` | serialConsole |
| 18 | `-qmp`, `unix:<qmpSocket>,server=on,wait=off` | |
| 19 | `-S` | startPaused |

MAC は `52:54:00:` + UUID の先頭 3 バイト（16 進小文字、`:` 区切り）。

共有フォルダは QEMU では未対応（macOS の QEMU では virtio-fs が使えない）。1 つ以上あれば `warnings` に `"shared folders are not supported by the QEMU backend yet; use SMB via macOS File Sharing (\\\\10.0.2.2)"` を 1 件入れる。

### QEMUBundlePreparer.prepare

1. `qemu/` が無ければ作る
2. `qemu/uuid` が無ければ `UUID().uuidString.lowercased() + "\n"` を atomic に書く。あれば読み、前後の空白を除いて `UUID(uuidString:)` で解釈できなければ `.corruptUUID`
3. `qemu/efi-vars.fd` が無ければ `firmwareVarsTemplate` をコピー（クローンでなくてよい）
4. `qemu/tpm/` が無ければ作る

### QMPClient

```swift
public final class QMPClient: @unchecked Sendable {
    public init(socketPath: URL)
    /// 接続し、greeting（{"QMP": {...}}）を読み、qmp_capabilities を送って {"return": {}} を待つ
    public func connect() throws
    /// {"execute": command, "arguments": arguments?, "id": <連番>} を送り、同じ id の応答を待つ。
    /// 待つ間に来たイベント（"event" キー）は events に溜める。
    /// {"error": {"class", "desc"}} なら QMPError.commandFailed(class:desc:)
    public func execute(_ command: String, arguments: [String: QMPValue]? = nil) throws -> QMPValue
    public func drainEvents() -> [QMPEvent]
    public func close()
}

public indirect enum QMPValue: Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([QMPValue]), object([String: QMPValue])
}
public struct QMPEvent: Equatable, Sendable { public var name: String; public var data: QMPValue? }
public enum QMPError: Error, Equatable, Sendable {
    case connectionFailed(errno: Int32)
    case protocolViolation(String)          // 期待した形でない JSON 等
    case commandFailed(class: String, desc: String)
    case disconnected
}
```

- 同期 API（ブロッキング）。1 行 = 1 JSON（QMP は改行区切り）。受信は行単位にバッファリングする
- タイムアウトは `connect` と `execute` で各 10 秒（`SO_RCVTIMEO`）。超えたら `.disconnected`
- テストは、テスト内でスレッドを立てて UNIX ソケットの偽 QMP サーバを動かして行う（実際の QEMU は使わない）

## Alternatives considered

- **VNC で表示してアプリに埋め込む**: 最終的にはそうしたいが、Homebrew の QEMU ではクリップボードが cocoa 表示でしか働かない。Phase A は QEMU 自身のウィンドウ（cocoa）で始める。
- **qcow2**: APFS クローンのスナップショットと二重の CoW になり利点が無い。raw に統一（調査レポート参照）。
- **virtio-blk でインストール**: Setup で viostor の読み込みが必要になる。NVMe なら不要。

## Constraints / Gotchas

- Homebrew のファームウェアは Secure Boot 非対応。Setup で `BypassSecureBootCheck` が必要（TPM は swtpm で通る）。セットアップ補助で案内する。
- `virtio-net-pci` はインストール直後はドライバが無く、NetKVM の導入まで通信できない（OOBE はネット無しで進める）。
- HVF を使う QEMU を子プロセスとして起動するには、QEMU 側に `com.apple.security.hypervisor` が必要（Homebrew の QEMU は署名済み）。
- M4/M5 で Windows が起動途中で止まる報告がある（UTM #7850）。実機確認まで「どの Apple Silicon でも動く」とは言わない。
