# V4f: SIGUSR1 のハンドラの自己デッドロック（作業 S の固まりの正体）

## 目的 / 仮説
作業 S（v4f-install8.md）では、Setup の途中で VMM のプロセスごと固まった。撮影も SIGTERM も効かず、CPU は 0% だった。
- 仮説（GPT 6.2 Astra がコードを読んで第一候補に挙げた）: SIGUSR1 のハンドラ `ScreenshotRequest.ask()` が NSLock を取る。メインのループは同じロックを 10 ms ごとに `consume()` で取る。メインがロックを持っている間に SIGUSR1 がメインのスレッドに届くと、ハンドラは自分のスレッドが持つロックを永久に待つ。
- 棄却の条件: SIGUSR1 を連打しても、修正の前の VMM が固まらないこと。

## 環境
- ホスト: Apple Silicon の Mac（macOS 26）。Secant Engine は main の 1171633（修正の前）と 993507c（修正の後）。
- edk2 のみ（ISO なし）、`--memory-mib 1024 --cpus 2 --screenshot`。

## 手順
- `vmm_research/tools/vmm/stress-sigusr1.sh` を使う（4c7bee1）。
  1. 起動して 20 秒待つ。
  2. 120 秒間、`vmm` に SIGUSR1 を詰めたループで送り続け、5 秒ごとに撮影の行数を数える。
  3. 最後に SIGTERM を送る。
  4. 固まったら `sample` を採り、SIGKILL で止める。
- `VMM_BINARY` で、試す実行ファイルを選べる。

## 結果
| 版 | 回 | 結果 | 撮影の行数 | 終わり方 |
|:--|:--|:--|:--|:--|
| 修正の前（1171633） | 1 | FAIL | 0 のまま | SIGTERM の前にクラッシュ（ImageIO が Objective-C ランタイムのロックを持つ間に `ask()` が割り込んだ） |
| 修正の前 | 2 | FAIL | 0 のまま | SIGTERM を無視、SIGKILL |
| 修正の前 | 3 | FAIL | 1 のまま | SIGTERM を無視、SIGKILL |
| 修正の後（993507c） | 1〜3 | PASS | 120 秒で 538〜599 まで、毎回増えた | SIGTERM で 143 で終了 |

固まったときのメインのスタック（sample）は、次のとおり。
`main() → ScreenshotRequest.consume() → _sigtramp → SIGUSR1 handler → ScreenshotRequest.ask() → _pthread_mutex_firstfit_lock_wait → __psynch_mutexwait`

## 結論
- **仮説は採る。** 作業 S の固まりは、撮影のためのシグナルのハンドラの自己デッドロックだった。Windows とも、D-1 の修正（acf5987）とも関係がない。
- 監視で SIGUSR1 を何千回も送ったため、まれな窓に当たった。作業 P・Q で当たらなかったのは運。
- 修正（993507c、テストは 2b65027）では、ハンドラは Synchronization の `Atomic` で作った旗（`PendingSignalFlag`）を立てるだけにした。メインのループはその旗を見てから撮影する。シグナルのハンドラでロックを取らない。
- 作業者（Haiku）は、PNG の md5 が変わらないことを「画面が固まった」と読み、4 時間待った。撮影の行が増えないことで VMM の固まりを見分けられる。

## 次の一手 / 未検証事項
- 作業 T（v4f-install9）は修正の前の実行ファイルで流している（30 秒ごとに SIGUSR1）。
- Astra は、PCI の ECAM の書き込みで、INTx の線が変わるときに PCI bridge の NSLock を二重に取る経路（P→P）も挙げた。PCI.swift の ECAM の書き込みから、デバイスの割り込みの通知を経て `updateInterrupt` に戻る経路。MSI-X だけなら起きない。別に直す。
- `signalReceived` は原子的でない Int32。いまは害を確かめていない。
