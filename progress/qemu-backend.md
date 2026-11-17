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

起動単位（次の単位）は、swtpm と QEMU を起動する前に両ソケットのパスに残っている古いファイルを `unlink` する（SIGKILL された前回の QEMU が残したソケットがあると `bind` が `EADDRINUSE` で失敗するため）。同じバンドルを同時に 2 回起動・準備しないことも起動単位が保証する（`QEMUBundlePreparer` 自体は排他しない）。

### オプション値のカンマ（2026-11-17 の GLM 5.3 レビューで追加）

- QEMU のオプション文字列（`key=value,key=value`）では値の中のカンマを `,,` と書く。**ユーザー由来の文字列（パス・VM 名）を QEMU のオプション値に入れるときは、必ず `,` を `,,` に置き換える。** 対象は `-name`、pflash の `file=`、`-chardev` の `path=`、ディスク・媒体の `file=`。
- `-serial file:...` と `-qmp unix:...` の旧形式は値の扱いが一貫しないので使わず、`-chardev` + `-serial chardev:` / `-mon` の形にする（下の表 17・18）。
- swtpm のオプション解析には `,,` のような逃がし方が無い。そこで swtpm は作業ディレクトリ `<bundle>/qemu` で起動し、状態ディレクトリは相対パス `dir=tpm` で渡す（バンドルのパスにカンマがあっても困らない）。ソケットのパスだけは絶対パスなので、`socketDirectory` のパスにカンマがあれば `.unsupportedPathCharacter(path)`（ソケット長の検査の直後）。

### API

```swift
public struct QEMUToolPaths: Sendable, Equatable {
    public var qemuSystem: URL          // qemu-system-aarch64
    public var swtpm: URL
    public var firmwareCode: URL        // edk2-aarch64-code.fd
    public var firmwareVarsTemplate: URL // edk2-arm-vars.fd（QEMU が配布する AArch64 用の変数テンプレートの名前。aarch64 の名前のものは無い）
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
    public var swtpmWorkingDirectory: URL     // <bundle>/qemu。swtpm はここを作業ディレクトリにして起動する
    public var warnings: [String]             // 無視した設定（共有フォルダ等）の説明（英語）
}

public enum QEMUBackendError: Error, Equatable, Sendable {
    case unsupportedGuest(String)             // guest の rawValue。windows-arm 以外
    case socketPathTooLong(String)
    case notPrepared(String)                  // 必要なファイルの相対パス（"qemu/efi-vars.fd" 等）
    case corruptUUID
    case unsupportedPathCharacter(String)     // swtpm に渡せない文字（カンマ）を含むパス
    case invalidBundleItem(String)            // 種類の違うものがある（qemu/efi-vars.fd がディレクトリ等）。相対パス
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
3. ソケットパスの長さ → `.socketPathTooLong`（qmp.sock、swtpm.sock の順）
4. `socketDirectory` のパスにカンマ → `.unsupportedPathCharacter(socketDirectory.path)`
5. `qemu/uuid` が無い → `.notPrepared("qemu/uuid")`。あるが、通常ファイルでない（ディレクトリ等）・1024 バイトを超える・UTF-8 として読めない・前後の空白を除いて UUID として解釈できない → `.corruptUUID`
6. `qemu/efi-vars.fd` が無い → `.notPrepared("qemu/efi-vars.fd")`。あるが通常ファイルでない（ディレクトリ・シンボリックリンク等。リンクは辿らずに判定）→ `.invalidBundleItem("qemu/efi-vars.fd")`

### swtpm の引数（この順）

`socket`, `--tpm2`, `--tpmstate`, `dir=tpm`, `--ctrl`, `type=unixio,path=<swtpmSocket>,terminate`, `--log`, `level=1`（作業ディレクトリは `swtpmWorkingDirectory` = `<bundle>/qemu`）

### qemu の引数（この順。値の中のパスは `URL.path`。`<…>` のうちパスと VM 名は `,` → `,,` に置き換えたもの）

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
| 15 | `-netdev`, `user,id=net0`, `-device`, `virtio-net-pci,netdev=net0,mac=<MAC>` | network.mode == .nat（常に）。`switch` で網羅的に書き、モードが増えたらコンパイルエラーになるようにする |
| 16 | `-device`, `virtio-serial-pci`, `-chardev`, `qemu-vdagent,id=vdagent,clipboard=on`, `-device`, `virtserialport,chardev=vdagent,name=com.redhat.spice.0` | clipboard |
| 17 | `-chardev`, `file,id=serial0,path=<bundle>/qemu/serial.log`, `-serial`, `chardev:serial0` | serialConsole |
| 18 | `-chardev`, `socket,id=qmp,path=<qmpSocket>,server=on,wait=off`, `-mon`, `chardev=qmp,mode=control` | |
| 19 | `-S` | startPaused |

MAC は `52:54:00:` + UUID の先頭 3 バイト（16 進小文字、`:` 区切り）。

共有フォルダは QEMU では未対応（macOS の QEMU では virtio-fs が使えない）。1 つ以上あれば `warnings` に `"shared folders are not supported by the QEMU backend yet; use SMB via macOS File Sharing (\\\\10.0.2.2)"` を 1 件入れる。

### QEMUBundlePreparer.prepare

種類の判定はシンボリックリンクを辿らない（`attributesOfItem` の `.type`）。

1. `qemu/` が無ければ作る。あるがディレクトリでない → `.invalidBundleItem("qemu")`
2. `qemu/uuid` が無ければ `UUID().uuidString.lowercased() + "\n"` を atomic に書く。あれば makePlan の検査 5 と同じ規則で読み、だめなら `.corruptUUID`
3. `qemu/efi-vars.fd` が無ければ `firmwareVarsTemplate` をコピー（クローンでなくてよい）。あるが通常ファイルでない（壊れたシンボリックリンクを含む）→ `.invalidBundleItem("qemu/efi-vars.fd")`
4. `qemu/tpm/` が無ければ作る。あるがディレクトリでない → `.invalidBundleItem("qemu/tpm")`

uuid の読み取り規則（最大 1024 バイト、通常ファイルのみ、UTF-8、空白除去、`UUID(uuidString:)`）は planner と preparer で 1 つの internal 関数を共有する（置き場所は `QEMUBundlePreparer.swift`）。

### QMPClient

```swift
public final class QMPClient: @unchecked Sendable {
    public init(socketPath: URL, timeout: TimeInterval = 10)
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
- タイムアウトは `connect` と `execute` の 1 回ごとの**合計**時間（既定 10 秒、`timeout` 引数で変えられる。テストでは短くする）。読み書きそれぞれに `SO_RCVTIMEO` / `SO_SNDTIMEO` を設定し、さらに呼び出し全体の期限を見る（1 バイトずつ送り続ける相手でも期限で止まる）。超えたら `.disconnected`
- 1 行の上限は 1 MiB。超えたら `.protocolViolation`
- 応答の照合: `id` が今の要求と一致するもの、または `id` の無い `error`（QEMU は解析エラーに id を付けない）だけを今の要求の応答とする。他の id の応答は `return` でも `error` でも読み捨てる
- `execute` が `.disconnected` / `.protocolViolation` で失敗したら接続を閉じる（再度 `connect()` できる状態にする）。`.commandFailed` では閉じない
- 有限でない数（NaN・無限大）を含む引数は送らずに `.protocolViolation("non-finite number")`
- 何も実行していない間に届いたイベントを読む API（`SHUTDOWN` の監視など）は起動単位で必要になったときに足す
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

### 2026-11-17 GLM 5.3 実装レビューで採らなかったもの

- `tpm-tis-device` に `ppi=on`: `ppi` プロパティは ISA の `tpm-tis` と `tpm-crb` のもので、Arm の sysbus 版 `tpm-tis-device` には無いと判断（付けると QEMU が起動しない）。QEMU を入れた環境で `-device tpm-tis-device,help` を見て確かめる（未確認）。
- コードの pflash に `file.locking=off`: 読み取り専用の共有ロック同士は衝突しないので、複数 VM が同じファームウェアを開いても困らない。問題が出たら足す。
- 起動前のメモリ・CPU の上限検査: 起動単位でホストの値と比べる（VZ の組み立てと同じ考え方）。
- `connect(2)` の EINTR 再試行: AF_UNIX で実害が出る場面がほぼ無い。
- テスト用偽サーバのスレッドが `accept` で止まったまま残る、という指摘: レビュー自身の試験で `close` 後に `accept` が `ECONNABORTED` で戻ることを確認しており、当たらない。
