# E3 フェーズ 3: DXMT 側のパッチ（present・tris の CPU 経路）と win-e0 での計測

## 結論

- 3 本の DXMT パッチと 1 本の virglrenderer パッチを追加した。計測ではフレーム時間は変わらなかった。
  present は 2,575 fps で基準（同日の verify, 2,581 fps）と差がなく、目標 3,060 fps には届かなかった。
- tris は 1,837 fps で基準 1,691 fps より +8.6 % 高く、目標 2,030 fps には届かなかった。fill は 81.7 fps（基準 80.8）で +1.1 %。
- イベントプールは効いた。ゲストの 1 回の実行（約 24,000 フレーム、render server で command buffer 12,098 件）で DXMT のイベント作成は 3 件だった。
- 統合テストは緑にできなかった（後述「テスト」）。

## パッチ

場所は `scripts/patches/`。`scripts/build-gpu-deps.sh` は pinned commit を reset してから名前順に `git apply` し、失敗すると止まる（`apply_patches`）。pinned commit は変えていない。

| パッチ | 内容 |
|---|---|
| `dxmt/01-stats.patch` | `SECANT_DXMT_STATS=1` のときだけ計測する（既定では分岐 1 つ）。コマンドバッファ数、レンダーエンコーダ数、nextDrawable 数、イベント作成数、submit から完了までの中央値と p90。5 秒ごとと終了時に stderr へ出す。`src/util/util_stats.hpp` は header-only で、4096 件の reservoir を使う |
| `dxmt/02-qos.patch` | encode・finish スレッドを `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE)` にする。元の `SetThreadPriority` は util_win32_compat.h の no-op だった |
| `dxmt/03-event-exports.patch` | `dxmt_event_clear` と `dxmt_event_signal` を埋め込み ABI に出す。`dxmt_stats_events_created` は 01 で出している |
| `virglrenderer/01-event-pool.patch` | 発火して retire した fence の event handle を `dxmt_event_clear` で清めて、次の proxy で再利用する。プールは最大 8 件。タイムアウト（rc == 0）や読み出しできなかった fence（POLLERR など）は従来どおり閉じる。`npt_queue.c` の `fired` フラグで判定する |

「完了から dxn の signal まで」の計測は入れていない。signal はやはり WinMetal の C の block（winemetal_unix.c）で走るため、header-only の計測ユニットから触れない。今回は submit から完了（finish スレッドが `waitUntilCompleted` を抜けた時点）までだけを測った。

## 計測（SECANT_DXMT_STATS=1）

render server（12,098 command buffer の主プロセス）の最終行:

- command_buffers=12098 render_encoders=16567 events_created=3
- submit_to_complete_us: n=4096（reservoir）、中央値 424 us、p90 4,533 us
- nextDrawable は 0。このベンチでは presenter の encodeCommands を経由していないようだ。原因は未確認で、Q1-a の「drawable の待ち」は今回の計測では判断できない。

## ベンチ（win-e0、e3p2-1.iso、release 同一バイナリ a9c4233…、gpu-deps/prefix-p4）

ホストの 1 分ロード開始時 3.62（閾値 6 以下）。1 回のブート（計 5 回実行）の中央値。同日の verify ベース（gpu-deps/prefix、ロード 4.5）と比べる。

| シーン | prefix（verify） | prefix-p4（本計測） | 差 | 目標 |
|---|---|---|---|---|
| present fps | 2,581 | 2,575 | −0.2 % | ≥ 3,060 |
| tris fps | 1,691 | 1,837 | +8.6 % | ≥ 2,030 |
| fill fps | 80.8 | 81.7 | +1.1 % | — |

present の 5 回の範囲は基準が 2,428〜2,644、本計測が 2,366〜2,673 で、重なっている。悪化は見られなかったので、切り分けのための追加ブートは行っていない（上限 3 回のうち 1 回のみ使用）。

注意: 依頼には「静かなホストの基準 present 2,709 / tris 1,739 / fill 81.2」とあったが、今回の比較には同日の基準（present 2,581 / tris 1,691 / fill 80.8）を使った。

## テスト

- `Tests/SecantVirglTests/VirglRendererTests.swift` に `armedFencesReuseDXMTEvents`（500 回の arm・発火・retire）を追加し、コミット `d3f324b` を Red で入れた（未パッチの prefix で、フックのシンボルがないため失敗）。
- Green にできなかった。原因は、Neptune の renderer が virgl_render_server（別プロセス、`server/render_state.c` で `npt_renderer_init`）で動くことだ。テストプロセス内からは renderer が初期化されておらず、fence の発火フックも DXMT の計数も届かない。試作のフックは server 側で届かないため削除した。
- 既存の VirglRenderer 系 25 件は、未パッチの prefix と prefix-p4 の両方で緑。
- テストの扱いは未決。案: (a) server に制御コマンドを足して発火と計数を通す、(b) テストを外して VM 計測に任せる。

## ビルド

- `GPU_PREFIX=.../prefix-p4 GPU_STAMPS=.../stamps-p4 GPU_VENUS=0 scripts/build-gpu-deps.sh`（dxmt と virglrenderer の stamp を消して再ビルド）。
- `otool -D/-L` の install name は prefix-p4 自身を指す。`gpu-deps/prefix/` を指す絶対パスは見つからなかった。
- 1 回目のビルドは virglrenderer のプロトタイプ警告（-Werror）で止まった。その後パッチを作り直して成功した（試作のフックは後で削除）。

## 残り・未確認

- 目標（present ≥ 3,060、tris ≥ 2,030）は未達。present は基準と差がなく、DXMT の 01〜03 だけでは present の律速に届かなかったと読める。
- 「完了から dxn signal まで」の計測は未実装。
- nextDrawable が 0 の理由は未確認。
