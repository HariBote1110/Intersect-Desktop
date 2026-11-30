# E3 研究: フェンスの完了で GPU スレッドを起こす（投票をやめる）

## 目的 / 仮説
- 前の研究（gpu-3d-e3-poll-interval.md）で、1 ms の投票間隔がフェンスの完了を 1,018 µs 待たせ、present と tris の天井になっていると分かった。投票をやめ、描画器のフェンスの完了で GPU スレッドを起こす。
- 目標（既定の設定、SECANT_GPU3D_POLL_US 未設定）: present 中央値 ≥ 2,000 fps、tris ≥ 1,450 fps、フェンス中央値 ≤ 400 µs、fill ≥ 70 fps。加えて、アイドルとフェンス保留中に GPU スレッドが回り続けないこと（CPU の瞬間値で確かめる）。
- 仮説: 描画器（render server）がタイムラインを進めたときに書く fd を poll で待てば、起床は完了の時刻に近くなり、フェンスの中央値は 1 ms の半分より十分下がる。fill は GPU 側で律速しているので変わらない。
- 棄却の条件: 目標の present・tris・フェンス中央値のどれかを割る、または idle で GPU スレッドが定期的に回る（既定の経路）。

## 環境
- ホスト: Apple M4、macOS 26.x、空き 27 GiB。
- ビルド: Red は 4be1f58（テスト）、Green は 7b9b394（実装）。`scripts/build-secant.sh` で作った `.build/release/secant`。init フラグ 0x9202（RENDER_SERVER | NEPTUNE | NATIVE_SHARE_TEXTURE | THREAD_SYNC）。
- ゲスト: win-e0（Windows 11 arm64 26300、viogpu3d、Red Hat VirtIO GPU 3D controller）。ゲストの時計は UTC。
- ベンチ: d3d11bench（E3 と同じ）、1280×720、各場面 2 s の慣らしの後 10 s、fill 16 枚、`--timeline`、hw のみ 5 回。
- 起動: `caffeinate -dimsu .build/release/secant --firmware vmm_research/firmware/SECANT_EFI.fd --vars <efi-vars> --nvme disk.img --cpus 4 --memory-mib 8192 --usb-input --usb-net --usb-cdrom <iso> --virtio-gpu 1920x1080 --virtio-gpu-3d --gpu-boot-framebuffer --display-size 1920x1080 --control-fifo ctl.fifo --share e0-downloads/share --gpu-deps <prefix>`、`SECANT_VIRTIO_TRACE=0`。
- ISO: e3wake-1.iso（新、出力先 e3wake-1）、e3wake-b1000.iso と e3wake-b1000r.iso（poll 1000 の対照、`SECANT_GPU3D_POLL_US=1000` を明示。出力先はそれぞれ e3wake-b1000、e3wake-b1000r）。計画は e3poll-100.iso の loop.cmd の出力先だけを変えたもの。
- CPU の計測: 15 秒おきに、`top -l 2 -s 1 -pid <secant>` の 2 回目（瞬間値）と、`ps -o time`（累積 CPU 時間）で secant と全 virgl_render_server（文脈ごとに 1 プロセス）を記録。スクリプトは scratchpad の cpu-sampler.sh。
- 結果の回収: disk.img を `hdiutil attach -readonly -nomount` → `diskutil mountDisk readOnly`（NTFS は `/Volumes/Untitled`）。コピー後に unmount と detach。
- 保存先: `vmm_research/external/e0-downloads/results/secant-wake/`（e3wake-1、e3wake-b1000、e3wake-b1000r、cpu/、vmm-logs/）。

## 手順
1. 機構の選択（ソースで確認）:
   - ASYNC_FENCE_CB（案 a）は採らなかった。vrend の threaded sync は `has_eventfd()` が偽の macOS では無効（`virglrenderer.c:949`）。vrend の文脈は ASYNC でも投票のまま。ASYNC は proxy の sync thread を文脈ごとに作るので、描画器の thread から Swift の状態へ入る経路が増える。
   - 採ったのは (b)、Neptune（render server）の文脈の fd。`THREAD_SYNC`（2）を立てると `proxy_context_init_fencing` が pipe を作り、render server に書き端を渡す（`proxy/proxy_context.c` の init fencing）。render server は timeline を進めるたびに pipe に書く（`server/render_context.c:20-27`）。読み端は `virgl_renderer_context_get_poll_fd`、macOS では pipe の読み端。
   - vrend の文脈（VIRGL2）と全体（ctx 0）のフェンスは fd が無い（-1）。そこは従来の 1 ms の投票を残した。
   - 投票の前に読みを空にする: `virgl_renderer_poll` は各 proxy 文脈の `retire_fences` を呼び、その中で pipe を flush してから timeline を読む（`virglrenderer.c` の foreach、`proxy_context.c` の `retire_fences_internal`）。よって起床と投票の間で完了を取り逃さない。
2. 実装（7b9b394）: `GPU3DWorker` は wake pipe と描画器の記述子を `poll` で待つ（`Sources/SecantCore/VirtioGPU3D.swift`）。要求・ジョブ・停止は pipe にも 1 バイト書く。記述子が無い、または -1 のときは 1 ms（従来の既定の間隔）。全部が fd のときの安全網は 50 ms。`SECANT_GPU3D_POLL_US` が明示されたら従来の定期投票のまま。
3. テスト: Red で 6 件（記述子で即起床、アイドル時に 1 回だけ serve、stop が待たない、安全網のタイムアウトの報告、記述子無しの 1 ms、明示時の従来動作）と統合 1 件（Neptune の記述子が 100 ms 以内に読める）。Green で全部通過。
4. 計測: 下の表。

## 結果

### 場面（hw 5 回の中央値と範囲、fps）

| 試行 | 変更 | present | tris | fill |
|---|---|---|---|---|
| 1（e3wake-1、既定） | 記述子で起床（本変更） | **2,562.7**（2,519〜2,638） | **1,686.9**（1,564〜1,735） | **74.5**（72.6〜80.1） |
| 対照（e3wake-b1000r） | SECANT_GPU3D_POLL_US=1000（従来） | 764.6（698.9〜770.0） | 737.4（704.0〜751.3） | 74.5（73.8〜75.4） |
| 対照（e3wake-b1000、初回） | 同上 | 740.2（690.0〜762.8） | 724.3（617.6〜746.3） | 73.4（70.3〜73.9） |

- 対照は前の研究の 1000 µs（742〜750 fps、tris 703〜722）と一致し、測定系は同じ。
- 試行は 1 回で目標を満たしたため、変更の反復はしていない。

### フェンス（作成から完了まで、µs）

| 試行 | フェンス数 | 中央値 | p90 | 最大 |
|---|---|---|---|---|
| 1（既定） | 379,999 | **256** | 446 | 90,130 |
| 対照 b1000r | 221,482 | 1,019 | 1,290 | 52,455 |
| 対照 b1000 | 217,408 | 1,018 | 1,298 | 101,741 |

### CPU（secant 本体と virgl_render_server）

| 区間 | 瞬間値（top、中央値 / 最大） | 累積（ps の時間差、secant） | 1 フレームあたり CPU |
|---|---|---|---|
| アイドル、既定（idle-new） | 1.8 % / 9.4 % | 8.6 %（secant）、0.13 %（render） | — |
| アイドル、poll 1000 | 1.3 % / 10.6 % | 9.4 %、0.14 % | — |
| ベンチ、既定（e3wake-1） | 20.8 % / 57.5 % | 47.2 %、5.0 %（render） | **0.50 ms**（108.0 CPU 秒 / 215,814 フレーム） |
| ベンチ、poll 1000（b1000r） | 19.2 % / 36.3 % | 25.1 %、1.5 %（render） | **0.71 ms**（54.8 CPU 秒 / 77,458 フレーム） |

- アイドルの窓は、ゲストのログオン後で power の前（9 標本）。
- 瞬間値の中央値は両者ともほぼ 1〜2 %。累積の値（8〜9 %）は瞬間値より大きく、差は解消していない。両者で同じ傾向なので、アイドル時の GPU スレッドの回り方の差とはみなさない。
- ベンチ中の CPU は、既定の方がフレームを約 3.4 倍多く描くので絶対値は大きい。フレームあたりでは既定の方が少ない（0.50 対 0.71 ms）。

## 結論
- **目標を満たした（試行 1）。** present 2,563 ≥ 2,000、tris 1,687 ≥ 1,450、フェンス中央値 256 µs ≤ 400 µs、fill 74.5 ≥ 70。
- 投票をやめたことで、フェンスの中央値は 1,018 から 256 µs へ下がり、present は約 3.4 倍、tris は約 2.3 倍になった。fill は変わらない（GPU 律速）。
- **アイドルで回り続けない。** アイドルの瞬間値は 1〜2 %、既定と poll 1000 で差は無い。フェンス保留中は記述子で待つ（1 ms の投票はしない）。ただし、記述子の無い vrend の文脈や全体のフェンスが保留になると、その間は 1 ms で回る（従来と同じ）。

## 未検証事項 / 次の一手
- **取り逃し（missed wake）が 1 回起きた。** 既定の起動のログに「a fence retired at the safety poll, its descriptor did not wake the GPU thread」が 1 行出た。このログは一度だけなので、発生回数は分からない（約 38 万フェンスの中で 1 回以上）。原因は未確認。候補は (i) render server の書き込みと読み端の順序、(ii) OOB のイベントフェンス（npt_queue の経路）が timeline 更新を経ずに完了すること、(iii) 文脈の破棄の前後。次は回数を数える（一度だけの記録をやめる）と、OOB の経路を見る。
- 最大のフェンス時間は 90 ms（既定）と 52〜102 ms（対照）。起動直後や再初期化の一度きりの待ちと見られるが、未確認。
- 目標の CPU 判定は、アイドル 9 標本・1 回ずつの起動で行った。繰り返しはしていない。
- 途中で一度、SECANT_GPU3D_POLL_US 未設定の起動で、サンプラーが起動しない不具合（起動スクリプトの変数）があった。その回のアイドルと対照のベンチの CPU は取り直した。
- 画像は見ていない。画面の中身（デスクトップが出ているか）は、ログのフレーム数（RESOURCE_FLUSH 12,054）と 3 回の結果から判断した。画像検査は未実施。

## 取り逃し（missed wake）の調査（e3miss-1 / e3miss-2）

### 目的
e3wake-1 の起動で、安全網（50 ms）の poll が、記述子で起きなかった退役済みの fence を 1 件見つけ、一度だけ記録された。回数、どの fence か、なぜかを確かめる。Secant 側の原因なら直す。

### 計測の仕組み（8bb3f8b）
- 安全網のタイムアウトで終わった待機の後の poll で回収された完了を、全件数える（`MissedWakeLog`）。
- 種類は文脈、capset、ring、その文脈の記述子が待機の対象だったか、poll の直前にその記述子が読めたか（読めたなら、バイトは待機の後に届いた＝遅れた起床で、失われていない）。
- 安全網のタイムアウトの回数、タイムアウト時点で要求が未処理だった回数、詳細行は先頭 50 件。要約は console の summary に出る。

### 結果（同じ bench、hw 5 回、1280×720、中央値）

| 試行 | 版 | 安全網のタイムアウト | 取り逃し | フェンス中央値 / p90 / 最大（µs） | present | tris | fill |
|---|---|---|---|---|---|---|---|
| e3wake-1（参考） | 記録は一度だけ、件数不明 | 不明 | 1 件以上 | 256 / 446 / 90,130 | 2,563 | 1,687 | 74.5 |
| e3miss-1 | 修正前（計数のみ） | 0 | 0 | 281 / 657 / 77,468 | 1,382（491〜2,580） | 1,546 | 73.6 |
| e3miss-2 | 修正後（要求の取り逃しを修正） | 0 | 0 | 259 / 440 / 39,566 | 2,491（2,385〜2,736） | 1,639 | 77.3 |

- e3miss-1 の present は、起動中のホストの負荷（load average 約 11）と、ホストで別に動いていた VM 検査の影響の可能性がある（確認できていない）。e3miss-2 の present は e3wake-1 より 2.8 % 低く、tris も 2.8 % 低く、fill は 3.7 % 高い。いずれも 5 % の許容内。
- 両方とも安全網のタイムアウトは 0 回。つまり、保留中の fence は記述子（または要求の起床）で起きていて、50 ms の安全網には達していない。取り逃しは計数上の 0 件。
- 結果の保存先: `vmm_research/external/e0-downloads/results/secant-miss/`（e3miss-1、e3miss-2、vmm-logs/）。

### 仮説（ソースで確認、file:line は VirtioGPU3D.swift を除き gpu-deps 内）
- (a) パイプのバイトが、待機の後で poll に消費され、こちらが見落とす（edge と level）: **棄却**。
  `proxy/proxy_context.c:157` が先に flush し、`:105` が timeline を load する。`server/render_context.c:25` が timeline を store してから `:27` でパイプに書く。store が flush の後なら、そのバイトは残り、次の待機で起きる。flush より前の store は、その flush の後の load で見える。計測でも、取り逃しのうち「パイプ未読」の種類は 0 件。
- (b) 記述子リストが古い（作成後の文脈を見ていない）: **棄却**。`VirtioGPU3D.swift:442` の `descriptors()` は、serve の後にループの先頭で取り直す。計測でも「記述子の監視なし」の種類は 0 件。
- (c) 判断から待機までの隙間の取り逃し: **採用（要求側のみ）**。判断（ロック下）から待機までの隙間で届いた要求の起床バイトを、待機側の `drainWake`（修正前は `waitForDescriptors` の中、ロックの外）が捨て、要求が次の完了か安全網まで処理されなかった。テスト `GPUFenceWakeRequestTests`（35dc249）で、修正前は 2 秒以内に処理されないことを確認（Red）。修正（497af4f）で `drainWake` をロックの下へ移し、Green。ただし、これが fence の取り逃しの原因だとは確認できなかった。計測では保留要求つきのタイムアウトも 0 件。
- (d) Neptune の OOB／イベント fence が、パイプに書かずに完了する: **棄却（ソース）**。`neptune/npt_event.c:612` の `npt_event_drain_parked` は `ctx->retire_fence` を呼び、描画器の callback（`server/render_state.c:129`）が `render_context_update_timeline` を通して書く。timeline の更新は、この 1 箇所だけ。e3wake-1 のログにある「outran its ARM; parked」は、並べ替えで遅れた完了であり、取り逃しではない。
- (e) vrend（global、fd の無い fence）の完了が、保留の fd 付き fence がないときに起きる: **棄却（構造）**。fd の無い fence が 1 件でも保留なら、`VirglRendererBackend.swift:358-361` の記述子が -1 になり、待機は 1 ms の投票（`hasFallback`）。このとき `lastWakeTimedOut` は偽なので、取り逃しとして数えられない。仮定上は、取り逃しの対象にならない。
- 参考: `virgl_renderer_poll`（`virglrenderer.c:787-796`）は、proxy 文脈の `retire_fences` を呼ぶ。`virgl_renderer_context_poll`（`:455-463`）は Secant から呼ばれない。

### 結論
- 2 回の計測（e3miss-1 は修正前、e3miss-2 は修正後）では、安全網のタイムアウトも取り逃しも 0 件だった。e3wake-1 の 1 件（約 38 万 fence 中）の原因は、この計測では再現せず特定できなかった。
- ソース上、Secant 側で fence の完了を見落とす経路は見つからなかった（a、b、d、e）。
- Secant 側の修正は、要求の起床の取り逃し（c）のみ。テストで再現でき、直した。遅延の上限は、保留の完了がなければ安全網（50 ms）だった。
- 未確認: e3wake-1 の 1 件の正確な条件。「poll 直前に読めた」（遅れた起床）か「読めなかった」（失われた）かは、当時の計数がないため不明。取り逃しの発生率（0 件 / 2 回、e3wake-1 の 1 件 / 約 38 万 fence）は、この計測では統計として足りない。

### 未検証事項 / 次の一手
- 取り逃しの発生を、より多くの起動で数える（安全網のタイムアウトが起きる負荷、例えば、完了が長く保留される場面）。
- 起動中の VM 検査（ホストの別プロセス）が性能に与えた影響を、切り分けて測り直す。
- 計数の記録は、poll の直前の読み取りを含むため、遅れた起床と失われた起床を区別できる。次に 1 件出たら、その種類で原因が決まる。
