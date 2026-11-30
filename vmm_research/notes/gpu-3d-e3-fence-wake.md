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
