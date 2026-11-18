# GUI アプリ（G1: VM の一覧・作成・起動・停止）

## Decision

### 目的と範囲

- VMM（`vmm_research/`）の完成を待たずに、Intersect Desktop の GUI を先に作る。G1 は「VM の管理」までを扱い、ゲストの画面は扱わない
- G1 で動かせるのは `backend = qemu` だけ（`intersect start` と同じ）。`vz` と `intersect` は一覧・作成・削除はできるが、起動ボタンは無効にし「まだ使えない」と表示する
- ゲストの画面は、G1 では QEMU が開く自分のウィンドウ（Cocoa）に出る。アプリの中に画面を埋め込むのは G2 以降（下の「G2 以降」）

### 作り方（ビルドと配布）

- Xcode プロジェクトは作らず、SwiftPM だけで作る（ビルドの仕組みを 2 つ持たない。`swift test` でモデルのテストが回る）
- 実行ファイル target `IntersectApp`（SwiftUI）を SwiftPM で作り、`scripts/make-app.sh` が `.app` にまとめる
  - `swift build -c release --product IntersectApp` → `build/Intersect.app/Contents/{MacOS/Intersect, Info.plist, Resources/}`
  - `Packaging/Info.plist`: `CFBundleIdentifier = app.intersect.desktop`、`CFBundleExecutable = Intersect`、`CFBundleName = Intersect`、`CFBundleDisplayName = Intersect`、`CFBundlePackageType = APPL`、`CFBundleShortVersionString = 0.1.0`、`CFBundleVersion = 1`、`LSMinimumSystemVersion = 14.0`、`LSApplicationCategoryType = public.app-category.developer-tools`、`NSHighResolutionCapable = true`。`NSPrincipalClass` は書かない（入口は SwiftUI の `@main struct IntersectApp: App`）
  - `Packaging/Intersect.entitlements`: `com.apple.security.virtualization` だけ（G2 の VZ のため。G1 では使わないが害は無い）。`com.apple.security.hypervisor` は付けない: G1 のアプリは Hypervisor.framework を直接呼ばず、HVF を使うのは子プロセスの QEMU（entitlement は子に引き継がれず、Homebrew の QEMU は自分の署名で動く）。サンドボックスは使わない: Homebrew の QEMU を子プロセスで起動し、`/tmp/intersect-<uid>` にソケットを置くため
  - `codesign --force --sign - --entitlements Packaging/Intersect.entitlements build/Intersect.app`（ad-hoc 署名。配布用の署名は後で）
- 対象は macOS 14 以上（Package.swift と同じ）。Swift 6 の厳格な並行性検査のまま通すこと

### target の分け方

| target | 種類 | 依存 | 中身 |
| :--- | :--- | :--- | :--- |
| `IntersectRuntime` | library | IntersectCore, IntersectQEMU | `StartCommand` の起動の準備（手順 1〜6 と警告の収集）を切り出したもの + 実行中の VM を表す `VMSession` |
| `IntersectAppModel` | library | IntersectCore, IntersectRuntime | 画面の状態（`import Observation` の `@Observable`、`@MainActor`）。SwiftUI にも AppKit にも依存しない。テストはここに書く |
| `IntersectApp` | executable | IntersectAppModel | SwiftUI の画面だけ（`@main struct IntersectApp: App`、SwiftUI と AppKit を import）。ロジックを持たない |
| `IntersectRuntimeTests` / `IntersectAppModelTests` | test | 上の各 target | |

- `IntersectCLI` は `IntersectRuntime` に依存するよう変え、`StartCommand` の手順 1〜6 を `VMLauncher.prepare` の呼び出しに置き換える。CLI の振る舞い（出力の文言・順序・終了コード）は変えない（既存の `IntersectCLITests` がそのまま通ること）
- 役割の境目: `VMLauncher.prepare` は標準出力・標準エラーに何も書かない（結果と警告の配列を返すだけ）。`warning: …` と `started <name>` の出力、シグナルの扱い（手順 8〜9）、`VMRunner` / `VMRunnerFactory` は `StartCommand` に残す

### `IntersectRuntime` のインターフェース（固定）

```swift
/// `intersect start` と GUI が共通で使う、起動の準備の結果
public struct VMLaunchPreparation: Sendable {
    public let bundle: VMBundle
    public let plan: QEMULaunchPlan
    public let warnings: [String]
}

public struct VMLaunchRequest: Sendable, Equatable {
    public var name: String
    public var installMedia: [URL]
    public var graphics: QEMUGraphics      // 既定 .ramfb
    public var clipboard: Bool             // 既定 false
    public init(name: String, installMedia: [URL] = [], graphics: QEMUGraphics = .ramfb, clipboard: Bool = false)
}

/// 外の世界との境目（テストでは偽物）。閉包は @Sendable なので @unchecked は要らない
public struct VMLaunchEnvironment: Sendable {
    public var environment: [String: String]   // INTERSECT_QEMU_PREFIX を見る
    public var fileExists: @Sendable (String) -> Bool
    public var userID: UInt32
    public init(environment: [String: String], fileExists: @escaping @Sendable (String) -> Bool, userID: UInt32)
    public static var live: VMLaunchEnvironment { get }   // ProcessInfo の環境変数、FileManager、getuid()
}

/// `--root` を付けないときの保存先（今の CommandRunner.rootURL の、フラグ以外の部分を移したもの。CLI もこれを使う）
public func defaultStoreRootURL(environment: [String: String]) -> URL

/// 失敗の説明文（今の StartCommand の private な describe / errorDescription(for:) の文言をそのまま移す。CLI もこれを使う）
public enum VMLaunchMessages {
    public static func describe(_ error: Error, name: String) -> String
}

public enum VMLaunchError: Error, Equatable, Sendable {
    /// この build ではできない、または QEMU が無い（CLI の終了コード 69）
    case unavailable(String)
    /// ソケットのディレクトリが使えない等（CLI の終了コード 1）
    case failed(String)
}

public enum VMLauncher {
    /// StartCommand の手順 1〜6 と同じ: load → backend の判定 → ツールの確認 → バンドルの準備 → ソケットのディレクトリ → 起動計画。
    /// メッセージの文言は今の StartCommand のものをそのまま使う。VMStore / VMDefinition のエラーはそのまま投げる
    public static func prepare(_ request: VMLaunchRequest, store: VMStore, environment: VMLaunchEnvironment) throws -> VMLaunchPreparation
}

public enum VMSessionState: Equatable, Sendable {
    case starting, running, paused, stopping
    case stopped                 // stop() で止めた
    case exited(Int32)           // ゲストの電源断を含め、QEMU が自分で終わった
    case failed(String)          // start() に失敗した（説明文は CLI の describe と同じ文言）
}

/// 実行中の VM 1 台。スレッド安全（状態の通知はどのスレッドからでも来る）。
/// 書き換えられるプロパティを持たない（通知の受け手は start の引数で 1 度だけ渡す）
public protocol VMSession: AnyObject, Sendable {
    var name: String { get }
    var state: VMSessionState { get }
    /// 起動する（数秒かかりうる。主スレッドで呼ばない）。onStateChange は状態が変わるたびに呼ぶ（呼ぶスレッドは決めない）。
    /// 2 回目以降の start は何もせず戻る
    func start(onStateChange: @escaping @Sendable (VMSessionState) -> Void) throws
    /// ゲストに電源ボタンを押す（ACPI）。状態は .stopping に
    func requestPowerOff() throws
    /// 強制停止
    func stop()
    // pause / resume は G1 では出さない（スナップショットは停止中だけ）。必要になったら足す
}

/// QEMUProcessController を包む実物。中の状態は NSLock で守る（`@unchecked Sendable`）
public final class QEMUVMSession: VMSession, @unchecked Sendable { public init(preparation: VMLaunchPreparation) }
```

- `QEMUVMSession` の状態の移り方: 作った直後 `.stopped` → `start` の始めに `.starting` → QEMU の `.running` で `.running`（G1 は `startPaused = false` で起動するので `.paused` は通らない）→ `requestPowerOff` で `.stopping` → QEMU が自分で終われば `.exited(status)`、`stop()` なら `.stopped`。`start` が投げたら `.failed(VMLaunchMessages.describe(...))` にしてから投げ直す
- `VMLaunchRequest` に `startPaused` は持たせない（CLI も GUI も常に `false`）

### `IntersectAppModel` のインターフェース（固定）

```swift
/// 一覧の 1 行
public struct VMItem: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int          // disks の合計
    public var state: VMSessionState     // セッションが無ければ .stopped
    public var canStart: Bool            // backend == .qemu かつ state が .stopped / .exited / .failed のどれか
}

/// セッションの作り方（テストでは偽物）
public struct VMSessionFactory: Sendable {
    public var make: @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String])
    public init(make: @escaping @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String]))
    public static func live(environment: VMLaunchEnvironment) -> VMSessionFactory
}

extension VMBackend {
    /// 画面に出す名前（"QEMU" / "Apple Virtualization" / "Secant Engine"）。UI に文字列を散らさない
    public var displayName: String { get }
}

@MainActor @Observable
public final class LibraryModel {
    public init(store: VMStore, sessions: VMSessionFactory)
    public private(set) var items: [VMItem]
    public private(set) var brokenBundles: [URL]
    public var selection: VMItem.ID?
    /// 画面に出す 1 件のエラー（アラート）。閉じたら nil に
    public var presentedError: String?
    /// 起動の警告（plan.warnings）。最新のものだけ
    public private(set) var lastWarnings: [String]

    public func refresh()                                   // store.list() から items を作り直す。名前順
    public func create(_ draft: VMDraft) throws -> VMItem.ID
    public func delete(_ id: VMItem.ID, permanently: Bool)  // 起動中なら何もせず presentedError
    public func start(_ id: VMItem.ID, installMedia: [URL] = [])
    public func requestPowerOff(_ id: VMItem.ID)
    public func forceStop(_ id: VMItem.ID)
    public var hasRunningVMs: Bool
    /// アプリの終了時: 起動中の全 VM に requestPowerOff
    public func requestPowerOffAll()
}

/// 作成画面の入力
public struct VMDraft: Equatable, Sendable {
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend        // guest を変えたら guest の既定に戻す
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int
    public var limits: VMDraftLimits
    /// existingNames は store にある名前（名前の重複を避ける）
    public static func defaults(for guest: GuestOS, limits: VMDraftLimits, existingNames: Set<String>) -> VMDraft
    /// 空なら作れる
    public func issues(existingNames: Set<String>) -> [VMDraftIssue]
    public func makeDefinition() throws -> VMDefinition   // VMDefinition の検証をそのまま通す
}

/// ホストで決まる範囲。テストでは値を直接作る
public struct VMDraftLimits: Equatable, Sendable {
    public var cpu: ClosedRange<Int>       // 1...ホストの CPU 数
    public var memoryMiB: ClosedRange<Int> // 1024...(物理メモリの 3/4 を MiB にし 1024 単位に切り捨て。1024 未満なら 1024)
    public var diskGiB: ClosedRange<Int>   // 16...2048
    public init(cpu: ClosedRange<Int>, memoryMiB: ClosedRange<Int>, diskGiB: ClosedRange<Int>)
    /// ProcessInfo.processInfo.processorCount と physicalMemory から
    public static func host() -> VMDraftLimits
}

public enum VMDraftIssue: Equatable, Sendable {
    case emptyName, invalidName(String), duplicateName
    case cpuOutOfRange(ClosedRange<Int>), memoryOutOfRange(ClosedRange<Int>), diskOutOfRange(ClosedRange<Int>)
    case backendNotAllowed(VMBackend, GuestOS)
}

/// スナップショット（停止中だけ操作できる）
@MainActor @Observable
public final class SnapshotListModel {
    public init(bundle: VMBundle)
    public private(set) var snapshots: [VMSnapshot]   // 新しい順
    public private(set) var isBusy: Bool              // 操作中は true（画面のボタンを無効に）
    public func refresh() async
    /// clonefile やファイルの入出力は数秒かかりうるので、VMSnapshotManager の呼び出しは主スレッドの外（Task.detached）で行い、結果を @MainActor で反映する
    public func create(name: String) async throws
    public func restore(id: String) async throws
    public func delete(id: String) async throws
}
```

- 既定値（`VMDraft.defaults`）:
  - Windows: backend `qemu`、CPU `min(4, limits.cpu の上限)`、メモリ `min(4096, limits.memoryMiB の上限)` MiB、ディスク 64 GiB
  - Linux: backend `vz`、CPU `min(2, limits.cpu の上限)`、メモリ `min(2048, limits.memoryMiB の上限)` MiB、ディスク 32 GiB
  - 名前は `"Windows 11"` / `"Linux"`。existingNames にあれば `"Windows 11 2"`, `"Windows 11 3"`… を 99 まで試す。全部埋まっていれば元の名前のまま（`issues` に `.duplicateName` が出る）
- 範囲は `VMDraftLimits`。外れたら `cpuOutOfRange` 等にその範囲を入れる
- 名前の規則・重複・backend の可否は `VMDefinition` と `VMStore` の既存の検証に従う（同じ規則を二重に書かない。`issues` は `VMDefinition` の検証エラーを写すだけでよい。重複だけは store を見て判定）
- セッションの状態の通知は `@MainActor` に移してから `items` に反映する。セッションが `.stopped` / `.exited` / `.failed` になったら手放し（次の起動で作り直す）、`.failed` の説明は `presentedError` に出す
- `start` は `canStart` が false の VM では何もせず、`presentedError` に理由を出す（qemu 以外: `"<displayName> is not available yet."`、起動中: `"'<name>' is already running."`）。`VMLauncher.prepare` が投げる `.unavailable` / `.failed` も `VMLaunchMessages.describe` の文言で `presentedError` に出す
- `LibraryModel` と `SnapshotListModel` の公開のプロパティとメソッドはすべて `@MainActor`。モデルの中から別スレッドで触らない
- 保存先は CLI と同じ `~/Library/Application Support/Intersect/VMs`（`defaultStoreRootURL(environment:)`。CLI の `CommandRunner` の private な決め方はこれに置き換えて消す）

### 画面（`IntersectApp`）

- メインウィンドウ: `NavigationSplitView`
  - サイドバー: VM の一覧（OS のアイコン・名前・状態の点（緑=実行中、黄=起動中/停止中、灰=停止、赤=失敗））。下に「＋」（作成）。壊れたバンドルは一覧の下にまとめて灰色で表示（削除だけできる）
  - 詳細: 見出し（名前・OS・状態）、ボタン（起動 / ISO を付けて起動… / シャットダウン / 強制停止）、構成（CPU・メモリ・ディスク・ネットワーク・backend）、スナップショット（一覧・作成・復元・削除。停止中だけ有効。復元と削除は確認ダイアログ）
  - 何も無いとき: 中央に「VM がありません」と作成ボタン
- 作成シート: OS の選択（Windows / Linux）→ 名前・CPU（Stepper）・メモリ（Stepper、1 GiB 単位）・ディスク（GiB）・backend（Picker、guest が許すものだけ）。`issues` があれば作成ボタンを無効にし、理由を欄の下に赤で出す
- 「ISO を付けて起動…」は `NSOpenPanel`（`.iso` / `.img`）。選んだファイルは今回の起動だけに使う（定義には保存しない）
- 削除: 確認ダイアログ（既定はゴミ箱、「完全に削除」はチェックボックス）
- 終了: 起動中の VM があれば確認（「シャットダウンを求めて終了」/「キャンセル」）
- backend の表示名: `qemu` → "QEMU"、`vz` → "Apple Virtualization"、`intersect` → "Secant Engine"（自作 VMM の名前。2026-11-18 決定。定義の JSON の値 `intersect` は変えない）。`VMBackend.displayName` だけで出す
- 文字列は英語で書く。画面では `Text("…")` のリテラル（自動で `LocalizedStringKey` になる）、モデルでは `String(localized: "…")` を使う。G1 では文字列カタログ（`.xcstrings`）も `.lproj` も置かない（日本語化は G2 でカタログを足すだけで済むように、文字列を組み立てで作らない）
- 見た目は macOS 標準の部品だけを使う（独自の色・フォントを持たない。ライト・ダークの両方で読めること）

### 見た目の確認の仕方

- `IntersectApp` に隠しの引数 `--render-previews <dir>` を持たせる: `App` の body を作る前に引数を見て、`NSApplication.shared` を `.prohibited` の活性化方針で用意し（Dock に出さない）、偽のデータで次の画面を `ImageRenderer`（`@MainActor`、scale 2）で PNG に書き出してから `exit(0)` する。ウィンドウは開かない
  - 書き出すもの（それぞれ light と dark、`<名前>-light.png` / `<名前>-dark.png`、幅 900 × 高さ 600 の固定枠）: `sidebar-empty`、`sidebar-three`（停止・実行中・失敗の 3 台）、`detail-stopped`、`detail-running`、`create-valid`、`create-issues`（名前が空・CPU が範囲外）
  - `NavigationSplitView` を丸ごとは描かない（`ImageRenderer` が描けないため）。サイドバーの一覧・詳細・作成シートの中身を、それぞれ独立した View として描く。合格の条件は 12 枚の PNG がすべてでき、どれも真っ白・真っ黒でないこと（Kimi に確かめさせる）
- 作業者はこの PNG を画像の読めるモデル（Kimi）に確かめさせ、報告に結果を書く

## Alternatives considered

- **Xcode プロジェクト**: entitlement と `.app` は楽になるが、ビルドの仕組みが 2 つになり、作業者（CLI だけのモデル）が扱いにくい。G1 は SwiftPM + スクリプトで足りる。App Store 配布や Xcode の Preview が必要になったら再検討
- **AppKit**: 一覧・詳細・シートは SwiftUI で十分。ゲストの画面の埋め込み（G2）は `NSViewRepresentable` で AppKit / Metal を混ぜる
- **GUI から CLI（`intersect start`）を子プロセスで呼ぶ**: 状態の通知と停止の制御が粗くなる。ライブラリを共有する
- **モデルに SwiftUI を持ち込む**: テストが UI に引きずられる。`@Observable` は Observation だけで使える

## Constraints / Gotchas

- `QEMUProcessController.onStateChange` は主スレッド以外から呼ばれる。モデルへの反映は必ず `@MainActor` に移す
- `start()` は QEMU の QMP ソケットを待つので数秒かかりうる。主スレッドで呼ばない（`Task.detached` 等で呼び、終わったら `@MainActor` に戻す）。その間の状態は `.starting`
- アプリの終了で子プロセスの QEMU が残らないこと（`requestPowerOffAll` の後、一定時間で `stop()`）。G1 では終了確認の後に最大 30 秒待ち、残れば `stop()`
- テストでは本物の QEMU を起動しない（`VMSessionFactory` と `VMLaunchEnvironment` を偽物に）。VMStore は一時ディレクトリ、削除は `.permanent`（ユーザーのゴミ箱を汚さない）
- `ImageRenderer` は `NavigationSplitView` など一部の部品をそのまま描けない。だから画面は部分ごとの View に分けて作る（上の「見た目の確認の仕方」）
- Swift 6 の厳格な並行性検査: 閉包を持つ型は閉包を `@Sendable` にして `Sendable` を満たす。`@unchecked Sendable` は、中の状態を自分の lock で守るクラス（`QEMUVMSession`）にだけ使う

## 作業の分け方（並列）

- 先に Claude が `Package.swift` に 3 つの target と 2 つの test target を足し、空のファイルを置く（作業者どうしが Package.swift でぶつからないように）
- U1 `IntersectRuntime`（+ `IntersectCLI` の置き換え）、U2 `IntersectAppModel`（`IntersectRuntime` の型は上の固定のインターフェースを使う。U1 が終わるまでは自分のテストの中の偽物で回す）、U3 `IntersectApp` と `scripts/make-app.sh`・`Packaging/`（U2 の公開 API だけを使う）は、触るディレクトリが重ならないので同時に進める
- 結合（U3 が実物の U2・U1 で動くか、`.app` を起動して QEMU の VM が動くか）は最後に 1 回

## G2 以降（今は作らない）

- ゲストの画面をアプリの中に出す（QEMU は VNC / D-Bus display、自作 VMM はフレームバッファの共有、VZ は `VZVirtualMachineView`）
- 自作 VMM（`backend = intersect`）と VZ の起動
- クリップボード（IntersectAgent）、共有フォルダ、ネットワークの設定
- 日本語化、メニューバーの常駐、配布用の署名と公証
