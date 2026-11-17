# QEMU プロセス制御（swtpm → qemu → QMP）

## Decision

- `IntersectQEMU` に、`QEMULaunchPlan` に従って swtpm と qemu-system-aarch64 を子プロセスとして起動・停止する `QEMUProcessController` を置く。
- プロセスの起動と QMP の接続は差し替えられるようにする（`QEMUProcessLauncher`、`QMPSession`）。単体テストでは偽物を使い、実際の QEMU は使わない（この Mac には QEMU が入っていない。実機での確認は QEMU を入れたときにする）。
- 子プロセスの終了は QMP のイベントではなく、プロセスの終了通知で知る（QMP にはまだ待機中のイベントを読む API が無い。`qemu-backend.md`）。
- ファイル:
  - `Sources/IntersectQEMU/QEMUProcessLauncher.swift`（プロトコルと Foundation 版）
  - `Sources/IntersectQEMU/QEMUProcessController.swift`
  - テスト: `Tests/IntersectQEMUTests/QEMUProcessControllerTests.swift`、`QEMUProcessLauncherTests.swift`

### API

```swift
public protocol QEMUChildProcess: AnyObject, Sendable {
    var processIdentifier: Int32 { get }
    var isRunning: Bool { get }
    func terminate()                 // SIGTERM
    func kill()                      // SIGKILL
}

public protocol QEMUProcessLauncher: Sendable {
    /// 起動する。標準入力は /dev/null、標準出力と標準エラーは logFile に追記（無ければ作る）。
    /// onExit は終了時に一度だけ呼ばれる（終了コード。シグナルで終わったら 128 + シグナル番号）
    func launch(executable: URL, arguments: [String], workingDirectory: URL?, logFile: URL,
                onExit: @escaping @Sendable (Int32) -> Void) throws -> QEMUChildProcess
}

/// Foundation.Process で起動する既定の実装
public struct FoundationProcessLauncher: QEMUProcessLauncher { public init() }

public protocol QMPSession: AnyObject {
    func connect() throws
    func execute(_ command: String, arguments: [String: QMPValue]?) throws -> QMPValue
    func close()
}
extension QMPClient: QMPSession {}

public enum QEMURunState: Equatable, Sendable {
    case stopped                     // 一度も起動していない、または stop() 済み
    case paused                      // -S で止まっている、または pause() 済み
    case running
    case exited(Int32)               // qemu が自分で終わった（ゲストの電源断を含む）。終了コード
}

public enum QEMUControllerError: Error, Equatable, Sendable {
    case alreadyRunning(String)      // 同じバンドルを別の制御が使っている。バンドルのパス
    case invalidState(String)        // 今の状態ではできない操作。操作名（"start" 等）
    case socketPathOccupied(String)  // ソケットのパスにソケット以外のものがある
    case launchFailed(String)        // 起動できなかった。実行ファイルのパス
    case socketTimeout(String)       // 待ってもソケットが現れない。ソケットのパス
    case childExited(name: String, status: Int32)  // 準備中に子が終わった。"swtpm" / "qemu"
}

public final class QEMUProcessController: @unchecked Sendable {
    public init(bundle: VMBundle, plan: QEMULaunchPlan,
                launcher: QEMUProcessLauncher = FoundationProcessLauncher(),
                makeQMP: @escaping (URL) -> QMPSession = { QMPClient(socketPath: $0) },
                socketTimeout: TimeInterval = 10)
    public var state: QEMURunState { get }
    /// 状態が変わるたびに呼ぶ（呼び出しスレッドは問わない）
    public var onStateChange: (@Sendable (QEMURunState) -> Void)?
    public func start() throws
    public func resume() throws          // paused → running（QMP "cont"）
    public func pause() throws           // running → paused（QMP "stop"）
    public func requestPowerOff() throws // running / paused のとき QMP "system_powerdown"（ゲストに ACPI の電源ボタン）
    public func stop(timeout: TimeInterval = 5)  // 強制停止。どの状態でも呼べる
}
```

### start() の手順（この順）

1. 状態が `.stopped` か `.exited` でなければ `.invalidState("start")`
2. バンドルのロック: `<bundle>/qemu/run.lock` を作って開き、`flock(LOCK_EX | LOCK_NB)`。取れなければ `.alreadyRunning(bundle.url.path)`。ロックは stop() か qemu の終了まで持つ
3. 古いソケットの片付け: `plan.qmpSocket` と `plan.swtpmSocket` について、無ければ何もしない。ソケットなら `unlink`（失敗したら `.socketPathOccupied(path)`）。それ以外があれば `.socketPathOccupied(path)`（シンボリックリンクは辿らずに判定）
4. swtpm を起動する（`plan.swtpmExecutable`、`plan.swtpmArguments`、作業ディレクトリ `plan.swtpmWorkingDirectory`、ログ `<bundle>/qemu/swtpm.log`）。起動できなければ `.launchFailed`
5. `plan.swtpmSocket` にソケットが現れるまで 50 ミリ秒ごとに確かめ、最大 `socketTimeout` 秒待つ。その前に swtpm が終わったら `.childExited(name: "swtpm", status:)`（**毎回、ソケットより先に子の終了を確かめる**。bind 直後に落ちた子のソケットが残っていても見逃さないため）、時間切れなら `.socketTimeout(path)`
6. qemu を起動する（`plan.qemuExecutable`、`plan.qemuArguments`、作業ディレクトリ無し、ログ `<bundle>/qemu/qemu.log`）。`plan.qmpSocket` について 5 と同じく待つ（名前は "qemu"）
7. `makeQMP(plan.qmpSocket)` で QMP を作って `connect()`。`QMPError.connectionFailed` なら 100 ミリ秒空けて再試行する（最初の 1 回 + 再試行 3 回 = 最大 4 回）。それでもだめならその QMPError をそのまま投げる
8. 状態を、`plan.qemuArguments` に `-S` があれば `.paused`、無ければ `.running` にする

4〜7 のどこかで失敗したら、起動済みの子をすべて止め（terminate、1 秒待っても生きていれば kill）、QMP を閉じ、ロックを外し、状態を `.stopped` に戻してから投げる。

### 子の終了

- qemu の `onExit` が来たら（stop() 中を除く）、QMP を閉じ、swtpm が生きていれば terminate し、ロックを外し、状態を `.exited(status)` にする
- 起動後に swtpm だけが先に終わったら、qemu を stop() と同じ手順で止め、状態を `.exited(status)`（swtpm の終了コード）にする

### stop(timeout:)

1. `.stopped` か `.exited` なら何もしない
2. QMP がつながっていれば `"quit"` を送る（失敗は無視）
3. qemu の終了を最大 `timeout` 秒待つ。生きていれば terminate、さらに 1 秒待って kill
4. swtpm が生きていれば terminate、1 秒待って kill
5. QMP を閉じ、ロックを外し、状態を `.stopped` にする

### 2026-11-17 GLM 5.3 レビューで追加した規則

- **状態の遷移は予期した元の状態からだけ行う**。`resume()` は QMP の `cont` が成功した後、ロックの中で状態がまだ `.paused` のときだけ `.running` にする（その間に qemu が終わって `.exited` になっていたら、上書きしない）。`pause()` も同様。
- **子の終了通知には、どの子かを付ける**。`onExit` のクロージャに `QEMUChildProcess` を閉じ込め、今の swtpm / qemu と同一（オブジェクトの同一性）のときだけ処理する。前回の起動の子の通知は捨てる。
- **`start()` の入り口**: 状態の検査と「起動中」の印付けを、1 回のロックの中で行う。起動中なら `.invalidState("start")`。印を外すのは、その `start()` 自身だけ。
- **起動中の `stop()`**: 取り消しの印を立て、`start()` が戻るまで待つ。`start()` は、ソケットの待機ループと QMP の再試行の各回で印を見て、立っていれば後片付けをして `.invalidState("start")` を投げる（`stop()` 側から見ると、戻った時点で `.stopped`）。
- **子の終了による停止処理の途中の `stop()`**: その処理が終わって状態が `.stopped` か `.exited` になるまで待ってから戻る。
- **`deinit`**: ロックのファイル記述子が開いていれば閉じる（flock が外れる）。子プロセスは止めないので、呼び出し側は必ず `stop()` すること（ドキュメントに書く）。
- **`onStateChange` の順番**: 状態の書き換えと通知を、同じ通知用のロックの中で行う。通知の順番が状態の順番と一致するようにする。
- PID の再利用の競合（`isRunning` の確認と `kill` の間）は、許容するリスクとして残す（macOS では窓がごく小さい）。

### スレッド

- 状態と子プロセスの参照は 1 つのロックで守る。`onExit` は別スレッドから来る。
- `onStateChange` は、ロックを持たない状態で呼ぶ。

## Alternatives considered

- **QMP の SHUTDOWN イベントで終了を知る**: 待機中のイベントを読む API が要る。プロセスの終了通知で足りるので今は作らない。
- **ソケットをバンドル内に置く**: パスの長さ制限で使えない（`qemu-backend.md`）。

## Constraints / Gotchas

- swtpm の `--ctrl ...,terminate` により、qemu が切断すると swtpm は自分で終わる。stop() で swtpm を止めるのは保険。
- `flock` のロックはプロセスが死ねば OS が外す。アプリが落ちた後の再起動でロックが残ることはない。
- 実機（Homebrew の QEMU と swtpm）での確認は未実施。QEMU を入れたら、起動・`cont`・`system_powerdown`・`stop` を一通り試す。
