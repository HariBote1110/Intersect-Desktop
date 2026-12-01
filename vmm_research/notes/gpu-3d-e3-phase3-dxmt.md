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
- テストの扱い: 削除した（コミット 41cf9e8）。理由は Neptune が virgl_render_server で動き、テストプロセスからは届かないため。プールの検証は VM での SECANT_DXMT_STATS の計数（win-e0 の 1 回の計測で約 12,000 command buffer に対しイベント作成は 3 件）で行う。

## ビルド

- `GPU_PREFIX=.../prefix-p4 GPU_STAMPS=.../stamps-p4 GPU_VENUS=0 scripts/build-gpu-deps.sh`（dxmt と virglrenderer の stamp を消して再ビルド）。
- `otool -D/-L` の install name は prefix-p4 自身を指す。`gpu-deps/prefix/` を指す絶対パスは見つからなかった。
- 1 回目のビルドは virglrenderer のプロトタイプ警告（-Werror）で止まった。その後パッチを作り直して成功した（試作のフックは後で削除）。

## 残り・未確認

- 目標（present ≥ 3,060、tris ≥ 2,030）は未達。present は基準と差がなく、DXMT の 01〜03 だけでは present の律速に届かなかったと読める。
- 「完了から dxn signal まで」の計測は未実装。
- nextDrawable が 0 の理由は未確認。

## 追記: Neptune リングのバックオフ（virglrenderer パッチ 02）

### 調べたこと

- ゲストの doorbell（`RING_NOTIFY`）は、直前の submit から idle_timeout 以上空いた後の submit にだけ鳴る。present のように 0.4 ms ごとに submit するループでは鳴らないので、リングは relax（yield 16 回のあと sleep が 10 us ずつ倍々に伸びる）のまま回る。submit の度に iter は 0 に戻るが、空の間は伸び続ける。
- したがってゲストの書き込みを見て起こす経路は無い（ring は共有メモリの tail を読むだけ）。(a) は使えず、(b) の上限を入れた。

### パッチ 02（`scripts/patches/virglrenderer/02-ring-backoff.patch`）

- `SECANT_NPT_RING_MAX_US`（既定 20、0 で上限なし＝従来の伸び方）: submit から 5 ms 以内のリングは relax の sleep を上限で打ち切る。5 ms より長く静かなリングは従来どおり伸びる。
- 計測: `SECANT_DXMT_STATS=1` のとき、submit の前にあった relax の待ち時間（バックオフの合計）を集め、5 秒ごとに stderr へ `npt-stats ... ring_wake_us n= median= p90= relax_max_us=` を出す。park（doorbell 待ち）の時間は含まない。

### 3 回のブート（win-e0、prefix-p4、同じバイナリ、ISO e3p2-1）

| 回 | 上限 | 開始時 load | present 中央値（5 回の範囲） | tris | fill | ring wake 中央値 / p90（最も忙しいサーバ） | サーバ CPU 合計 平均 / 最大 |
|---|---|---|---|---|---|---|---|
| 1 | 20 us | 5.67 | 2,520（1,798〜2,704） | 1,507 | 81.3 | 31 / 2,160 us | 未計測（旧サンプラ） |
| 2 | 0（上限なし） | 3.48 | 2,567（2,269〜2,673） | 1,807 | 77.9 | 31 / 2,233 us | 16.9 % / 44.6 % |
| 3 | 20 us | 5.20 | 2,680（2,578〜2,692） | 1,845 | 81.2 | 31 / 2,158 us | 14.7 % / 43.1 % |

- 同日の基準（verify）は present 2,581、tris 1,691、fill 80.8。前回の 01 だけのブート（wake 計測なし）は 2,575 / 1,837 / 81.7。
- fence の submit から完了まで（DXMT の計測、最も忙しいプロセス）は中央値 396〜402 us、p90 は 11.8 ms 前後（この p90 は実行全体の reservoir のため、起動直後の遅い区間を含む）。

### 読み取り

- 上限の有無で wake の分布は変わらなかった（中央値 31 us、p90 約 2.2 ms がどの回でも同じ）。リングのバックオフは present の律速ではない。p90 の約 2 ms は、ゲストが fence を待って次の submit が来るまでの空きで、リングのバックオフではなくゲスト側か GPU 完了待ちの時間と読める。
- present は 2,520〜2,680 の範囲で動き、上限の値との関係は見えない（ブート間のばらつきの方が大きい）。tris は上限を 20 us にした回の方が 0 の回より高いが、ブート 1 は負荷が高く、ブート 3 の 1,845 と 1,807 が近いので決め手にはならない。
- タイトなポーリングの CPU は、上限 20 us のブート 3 で 14.7 %（上限なし 16.9 %）と、少なくとも増えてはいない。ブート 1 は旧サンプラのため測れていない。
- 目標（present ≥ 3,060、tris ≥ 2,030）は未達。present の律速は、ring の wake でも DXMT のイベント作成でもない。残る候補は fence の完了経路（submit から完了まで中央値 400 us）と、ゲストの submit 間隔の側にある。

## 方針の決定（2026-12-02）
- ユーザーの判断で、d3d11bench の目標は「QEMU（DXMT）と同等」とした。120〜130 % の目標は取り下げ。
- 理由: present は 1 フレームごとの Metal の完了待ち（送信から完了まで中央値 約 400 µs）、fill は Mac の GPU でのシェーダー実行が上限で、どちらも QEMU と共通の経路。VMM 側の手（QoS、イベントの使い回し、リングの待ちの上限）では動かなかった。tris だけ +7〜9 % 伸びた。
- 残した手（未着手）: fill の fast math の上書き（精度が変わる、オプトイン）、ゲストのドライバー（viogpu-wddm）でのフレームごとの完了待ちの削減。
