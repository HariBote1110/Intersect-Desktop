# CLI: `intersect start`（QEMU バックエンドで Windows VM を動かす）

## Decision

- `intersect start <name> [--install-media <iso>]... [--graphics ramfb|virtio-gpu] [--clipboard]` を足す。`backend == .qemu` の VM（スキーマ v2。v1 の Windows ARM も既定値で qemu）を起動し、終わるまで前面で待つ。
- `backend == .vz` は VZ の起動単位を作るときに足す。今は終了コード 69 で `starting Linux guests is not implemented yet`。`backend == .intersect` は 69 で `the Intersect VMM backend is not available yet`（2026-11-17、スキーマ v2 に合わせて guest ではなく backend で振り分けに変更）
- 起動の中身は `IntersectCLI` の `StartCommand`（新規）に置き、外部とのやりとりは `VMRunnerFactory` で差し替えられるようにする。テストでは偽物を使い、実際の QEMU は起動しない。
- `IntersectCLI` が `IntersectQEMU` に依存するようにする（Package.swift の target と testTarget の依存に足す）。

### 手順

1. `--root` / `INTERSECT_ROOT` の規則で VMStore を開き、`load(name)`。無ければ既存の `no VM named` エラー（1）
2. guest が windows-arm でなければ 69
3. ツールの場所: 環境変数 `INTERSECT_QEMU_PREFIX` があれば `<prefix>/bin/qemu-system-aarch64`、`<prefix>/bin/swtpm`、`<prefix>/share/qemu/edk2-aarch64-code.fd`、`<prefix>/share/qemu/edk2-arm-vars.fd`。無ければ `QEMUToolPaths.homebrew`。どれか 1 つでも無ければ、終了コード 69 と `error: QEMU is not installed (missing <path>); install it with: brew install qemu swtpm`
4. `QEMUBundlePreparer.prepare`
5. ソケットのディレクトリ: `/tmp/intersect-<uid>/<qemu/uuid の先頭 8 文字>` を作る。親も子も権限 0700。既にあって自分の持ち物でない、またはディレクトリでなければ 1
6. `QEMULaunchPlanner.makePlan(startPaused: false)`。インストール媒体、画面、クリップボードは引数から。`warnings` は 1 件ずつ `warning: <文>` として標準エラーに出す
7. runner を作って `start()`。標準出力に `started <name>`
8. 終わるまで待つ。待っている間に SIGINT / SIGTERM を受けたとき:
   - 1 回目は `requestPowerOff()`。標準エラーに `requesting shutdown; press Ctrl-C again to force` を出す
   - 2 回目は `stop()`
9. 終了コード:
   - qemu が終了コード 0 で終わった（`.exited(0)`）か、2 回目の Ctrl-C で止めた → 0
   - それ以外の `.exited(n)` → 1。標準エラーに `error: QEMU exited with status <n>`（ログは `<bundle>/qemu/qemu.log` と添える）
   - start が投げたエラー → 1（説明は下の表）

### 差し替えの口

```swift
public protocol VMRunner: AnyObject {
    func start() throws
    func requestPowerOff() throws
    func stop()
    /// 終わるまで待ち、最後の状態を返す（.exited(n) か .stopped）
    func waitUntilFinished() -> QEMURunState
}
public struct VMRunnerFactory {
    public var makeRunner: (VMBundle, QEMULaunchPlan) -> VMRunner     // 既定は QEMUProcessController の薄い包み
    public var fileExists: (String) -> Bool                           // 既定は FileManager
    public var installSignalHandler: (@escaping () -> Void) -> Void   // 既定は DispatchSource で SIGINT と SIGTERM
    public var userID: UInt32                                         // 既定は getuid()
    public static let live: VMRunnerFactory
}
// CommandRunner.run に引数 factory: VMRunnerFactory = .live を足す（既存の呼び出しは変えない）
```

`QEMUProcessController` 用の包みは、`onStateChange` が `.exited` か `.stopped` を通知するまで、条件変数で `waitUntilFinished` を待たせる。

### エラーの説明（英語）

| エラー | 説明 |
| :--- | :--- |
| `QEMUBackendError.notPrepared(p)` | `the bundle is missing <p>` |
| `QEMUBackendError.corruptUUID` | `the bundle's qemu/uuid is corrupt` |
| `QEMUBackendError.invalidBundleItem(p)` | `the bundle item <p> has the wrong type` |
| `QEMUBackendError.socketPathTooLong(p)` / `.unsupportedPathCharacter(p)` | `cannot use the socket path <p>` |
| `QEMUControllerError.alreadyRunning` | `'<name>' is already running` |
| `QEMUControllerError.socketTimeout(p)` | `QEMU did not open <p> in time; see <bundle>/qemu/qemu.log` |
| `QEMUControllerError.childExited(name, s)` | `<name> exited with status <s> during start-up; see <bundle>/qemu/<name>.log` |
| その他 | 既存の規則（`localizedDescription`） |

## Alternatives considered

- **バックグラウンドで起動して戻る（デーモン化）**: 状態の管理先（後でアプリが持つ）が決まるまで作らない。前面で待つ形なら、Ctrl-C で止められて分かりやすい。

## Constraints / Gotchas

- QEMU がこの Mac に入っていないので、実機での確認は未実施。テストは偽の runner で行う。
- Homebrew の edk2 の変数テンプレートは `edk2-arm-vars.fd`（`QEMUToolPaths.homebrew` と同じ名前にそろえる。違っていれば `QEMUToolPaths.homebrew` を正とする）。
