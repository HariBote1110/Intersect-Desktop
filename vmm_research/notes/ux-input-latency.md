# UX 結果: 入力から画面までの遅延の基準値（2026-11-29）

## 目的 / 仮説
Windows を窓で使ったときの「体感の操作の速さ」を数字にし、どこに時間がかかっているかを分ける。仮説: 16 ms 周期の取り込み（DisplayWindow の FramePump）と、ソフトウェアカーソルの描き直しが主な遅れ。

## 環境
- Apple M4、macOS 26.6.2（25G83）
- Secant: ブランチ `ux-latency-probe`（6b85d1d、main a15ccc9 ＋ 遅延トレース）。`scripts/build-secant.sh` の release ビルド
- ゲスト: Windows 11 arm64 26300。`vmm_research/external/images/win-ux/`（win-desktop-base-nvme.img のクローンに、viogpudo 0.1.302 を `--usb-cdrom` の virtio-win ISO から pnputil で導入。1920×1080 で黒帯なし。作り方は同じ場所の README.txt）
- 起動: `--cpus 4 --memory-mib 8192 --usb-input --usb-net --virtio-gpu --gpu-boot-framebuffer --display-size 1920x1080 --window --control-fifo … --trace-latency …`

## 手順
- 計測点（`--trace-latency <path>`、CLOCK_UPTIME_RAW の ns）:
  - inputKey / inputPointer: HID の報告をデバイスのキューに積んだ時刻
  - hidComplete: その報告をゲストの TD に入れた時刻
  - gpuTransfer / gpuFlush: scanout への TRANSFER_TO_HOST_2D / RESOURCE_FLUSH
  - gpuCursor: カーソルの命令
  - captureChanged: 16 ms ごとの取り込みで変化した行を見つけた時刻
  - present: 主スレッドがレイヤーの contents を差し替えた時刻
- 集計: `vmm_research/tools/latency/analyse.py`。キーは押下だけを刺激として数える。
- 駆動: scratchpad の `lat/run-baseline.sh <label>`（1 回の起動で、何もしない 30 s → ポインター 150 回（`move` を 2 点交互、250 ms ごと）→ メモ帳でキー 150 回（300 ms ごと）。ポインターとキーを 2 周）。区間の切り分けは `lat/phase-report.py`。scratchpad は再起動で消えるので、数字はすべてここに写した。
- 計測していない区間: AppKit がイベントを受けてから報告を積むまで、present から実際の画面の更新まで（CA のコミットと表示のリフレッシュ）。

## 結果（ms、中央値 / p95、1 回の起動・2 周）
| 区間 | ポインター 1 | ポインター 2 | キー 1 | キー 2 |
|---|---|---|---|---|
| 刺激 → hidComplete | 0.01 / 0.01 | 0.01 / 0.01 | 0.01 / 0.01 | 0.01 / 0.01 |
| hidComplete → gpuFlush | 34.27 / 44.52 | 36.41 / 39.63 | 37.74 / 57.24 | 36.50 / 62.08 |
| gpuFlush → captureChanged | 8.81 / 14.90 | 8.73 / 15.31 | 9.44 / 15.76 | 7.97 / 15.64 |
| captureChanged → present | 0.48 / 0.61 | 0.42 / 0.56 | 0.51 / 0.62 | 0.32 / 0.65 |
| **刺激 → present** | **43.69 / 54.38** | **45.32 / 53.28** | **47.32 / 65.77** | **45.95 / 71.52** |
| present に届いた割合 | 97.3 % | 96.0 % | 98.0 % | 98.7 % |
| gpuFlush（/s） | 3.97 | 3.88 | 9.99 | 9.65 |

- hidComplete は全件「TD が待っていた」。hidNoTD は 0 件。HID の配送は最短で、ここに改善の余地はない。
- **gpuCursor は 0 件。** viogpudo はハードウェアカーソルを使っておらず、Windows がポインターをフレームバッファに描いている。
- ポインターの移動ごとの FLUSH は部分の矩形（約 92,000 px、例えば 304×304）。画面全体（2,073,600 px）の FLUSH は 0 件。キー入力では約半画面（約 95 万〜103 万 px）の FLUSH も出る。
- 何もしないとき（30.2 s）: gpuFlush 0.07/s、captureChanged 0.03/s、ホストの CPU 0.70 コア（入力中の 0.14〜0.38 コアより高い。起動後の作業が残っていたとみられる。後で測り直す）。

## 結論
- 仮説の前半（取り込みの周期）は**支持**: gpuFlush から取り込みまでに中央値 9 ms、p95 15 ms かかっている。半周期の待ちとして理屈どおり。
- 最大の区間は **hidComplete → gpuFlush の約 35 ms**（全体の約 8 割）。これはゲストが報告を受けて描いて FLUSH を出すまでの時間で、VMM の処理（virtio-gpu の命令の完了、割り込み）がこの中にどれだけ入っているかはまだ分かっていない。
- ソフトウェアカーソルなので、ポインターの動きもこの 35 ms ＋ 取り込みの待ちを毎回通る。

## 次の一手
1. 取り込みを RESOURCE_FLUSH を合図にする（virtio-gpu の scanout の中身は TRANSFER でしか変わらないので、ポーリングは要らない）。期待: gpuFlush → captureChanged が 9 ms → 1 ms 未満。
2. 35 ms の内訳: hidComplete → gpuTransfer → gpuFlush の分け、virtio-gpu の制御キューの処理と完了の割り込みの遅れ、Windows の DWM の合成周期（vblank の扱い）。
3. ハードウェアカーソルが使われない理由（viogpudo の条件、Secant が出している機能ビット）。
</content>
</invoke>
<invoke name="Bash">
<parameter name="command">cd /Users/yuki/GitHub/Intersect-Desktop; python3 - <<'EOF'
p='vmm_research/notes/INDEX.md'
s=open(p).read()
lines=s.split('\n')
i=next(k for k,l in enumerate(lines) if l.startswith('- ['))
lines.insert(i,'- [ux-input-latency.md](ux-input-latency.md) — UX 基準値: 入力から窓への反映まで中央値 約 45 ms（p95 53〜72）。内訳は HID 0.01 ms、ゲストの反応（hidComplete→FLUSH）約 35 ms、16 ms 周期の取り込み待ち 約 9 ms、反映 0.5 ms。ハードウェアカーソルは未使用（gpuCursor 0）')
open(p,'w').write('\n'.join(lines))
EOF
git add vmm_research/notes/ux-input-latency.md vmm_research/notes/INDEX.md && git commit -qm "research: 入力から窓への反映までの遅延の基準値（中央値 約 45 ms、ゲストの反応 35 ms・取り込み待ち 9 ms）を記録

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git log --oneline -1
## 追記（11-29 夜）: 取り込みを RESOURCE_FLUSH を合図にする（ブランチ ux-flush-capture 836ff8d、採用）

- 変更: VirtioGPU が scanout の FLUSH を `onScanoutFlush` で知らせ、FramePump がすぐ 1 回取り込む（合体あり）。scanout が出どころの間は 16 ms のタイマーでは取り込まず、念のため 250 ms ごとに 1 回だけ取り込む。ramfb と起動画面は従来どおり 16 ms のポーリング。
- 計測: 同じ手順（run-baseline.sh）を flush1 → base2 → flush2 の順に交互に 1 起動ずつ。base1 は上の基準値。

| 区間（中央値 / p95、ms） | base1 | base2 | flush1 | flush2 |
|---|---|---|---|---|
| gpuFlush → captureChanged（ポインター 1） | 8.81 / 14.90 | 8.51 / 14.97 | 1.05 / 1.50 | 0.99 / 1.36 |
| 刺激 → present（ポインター 1） | 43.69 / 54.38 | 43.30 / 52.74 | 37.36 / 51.02 | 38.46 / 42.24 |
| 刺激 → present（ポインター 2） | 45.32 / 53.28 | 43.86 / 57.83 | 35.98 / 49.85 | 39.29 / 50.86 |
| 刺激 → present（キー、正常な回のみ） | 47.32 / 65.77、45.95 / 71.52 | — | — | 38.76 / 65.29、38.43 / 62.21 |
| hidComplete → gpuFlush（ポインター 1） | 34.27 | 34.17 | 35.87 | 37.09 |
| 何もしないときのホストの CPU（コア） | 0.70 | 0.12 | 0.12 | 0.21 |

- 結論: 取り込み待ちは 8〜9 ms → 約 1 ms。全体の中央値は約 6〜8 ms 短くなった。ゲストの反応（約 35 ms）は変わらない（変えていないので当然）。**採用**。
- 異常: キーの区間で画面がほとんど更新されない回が flush1（key1・key2）と base2（key1・key2）にあった（present に届いた割合 0〜20 %）。両方のブランチで出たので変更とは無関係で、手順（メモ帳のフォーカスなど）の問題とみる。原因は未確認。
- gpuFlush の後 5 ms 以内に captureChanged が出たのは flush 版で 81〜91 %。残りは画素が変わらなかった FLUSH（memcmp で変化なし）とみる（未確認）。

## 次: ハードウェアカーソル（ブランチ ux-hw-cursor）
- viogpudo は `HWCursor`（デバイスのドライバキー HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\00NN、REG_DWORD、INF の既定 0）が 0 だとハードウェアカーソルを使わない（IoOpenDeviceRegistryKey(PLUGPLAY_REGKEY_DRIVER) で読む、viogpudo.cpp の GetRegisterInfo）。
- 上流の既知の問題: カーソル画像の TRANSFER の完了前に UPDATE_CURSOR が来る競合（virtio-win PR #990、未マージ）。Secant 側はカーソルのリソースへの TRANSFER のたびに画像を読み直して避ける。

## 追記（11-29 夜 2）: ハードウェアカーソル（ブランチ ux-hw-cursor 49ae0a3）の実機の結果

- ゲストの設定: `HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0000`（InfSection VioGpuDod_Inst）に `HWCursor` REG_DWORD 1、再起動。フレームバッファから矢印が消え、移動ごとに MOVE_CURSOR（0x0301）と cursorPresent が出る。
- 手順の直し: キーの区間の異常（前回の base2・flush1）は、メモ帳の起動が 3 s の固定待ちより遅く、打鍵がデスクトップに行っていたため。run-baseline.sh はフレームバッファでメモ帳が前に出たのを確かめてから打つ形にした（最大 15 s、3 回まで再試行）。

| ポインター 1（デスクトップの上、矢印） | cursor1 | cursor2 | 参考: flush2（ソフトウェアカーソル） |
|---|---|---|---|
| inputPointer → hidComplete | 0.01 / 0.08 | 0.01 / 0.01 | — |
| hidComplete → gpuCursor（MOVE） | 0.38 / 4.31 | 0.33 / 0.52 | — |
| gpuCursor → cursorPresent | 0.34 / 3.99 | 0.13 / 0.17 | — |
| **入力 → 窓のカーソル** | **0.81 / 7.84** | **0.48 / 0.69** | 38.46 / 42.24（入力 → present） |
| 区間中の gpuFlush | 1 | 0 | 約 150 |

- **矢印のカーソルの遅れは 約 38 ms → 約 0.5 ms**（中央値）。ゲストの合成を通らなくなった。
- ポインター 2（メモ帳の前に出た後、移動先がメモ帳の文字の欄の上）は、MOVE_CURSOR が 0 件、gpuFlush は約 160 で、遅れは 51〜55 ms（ソフトウェアカーソルと同じ経路）。仮説: 文字の欄の I ビームは白黒（monochrome）のカーソルで、viogpudo の SetPointerShape は monochrome を STATUS_UNSUCCESSFUL で断る → Windows がその形だけソフトウェアカーソルに戻す（未確認）。
- キーの区間（入力 → present）: cursor1 45.14 / 77.41、40.90 / 60.78、cursor2 39.14 / 63.94、36.83 / 61.33（flush2 は 38.76 / 65.29、38.43 / 62.21）。変わらない（キーはゲストの描画を待つので当然）。
- ホストの CPU: cursor2 は何もしないとき 0.27、ポインター 0.08〜0.10 コア。cursor1 は 0.75〜1.28 コアと高い（原因未確認）。
- 窓に重ねたカーソルの見た目: 計測の窓は撮れなかったが、ユーザーが窓付きで起動して目で確かめ、問題なし（11-29）。

### 次の一手
- I ビームの仮説を確かめる: ポインターの区間を、デスクトップの上とメモ帳の上で分けて測る。
- 白黒のカーソルへの対策の候補: (1) Windows の色付きのポインターの形（設定 > アクセシビリティ > マウス ポインター）で全部の形を色付きにする、(2) viogpudo に白黒 → ARGB の変換を足す（ドライバーの署名が要る）。

## 追記（11-29 夜 3）: I ビームの仮説（支持）と、色付きのポインターでの回避

- 計測: 1 回の起動（ibeam1、ux-hw-cursor、HWCursor=1、既定のポインター）で、デスクトップ・最大化したメモ帳の本文・本文とタイトルバーの往復を 60 回ずつ。別の起動（remedy1）で、設定 > アクセシビリティ > マウス ポインターとタッチ > マウス ポインターのスタイルを「カスタム」（色付き、既定の黄緑）にして本文の上を 60 回。

| 区間 | UPDATE / MOVE_CURSOR | gpuFlush | 入力 → 窓のカーソル（中央値 / p95、ms） | 入力 → present（ms） |
|---|---|---|---|---|
| デスクトップ（矢印） | 2 / 61 | 5 | **0.53 / 6.57** | — |
| メモ帳の本文（既定の I ビーム） | 0 / 0 | 67 | —（ハードウェアカーソルの経路に乗らない） | 35.48 / 52.04 |
| 本文とタイトルバーの往復 | 30 / 117 | 61 | 矢印に戻ると UPDATE と MOVE が再開 | 37.30 / 59.35 |
| メモ帳の本文（カスタムの色付き） | 0 / 60 | 1 | **0.53 / 1.10** | — |

- スクリーンショットでも、既定の I ビームはフレームバッファに描かれ（ソフトウェアカーソル）、矢印と色付きの I ビームは描かれていない（ハードウェアカーソル）。
- 結論: 仮説は**支持**。既定の I ビーム（白黒）のときだけ、Windows はハードウェアカーソルを使わない。色付きのポインターのスタイルにすると、本文の上でも 0.5 ms で届く。ユーザーも、文字の欄の上で少し遅れる感覚を報告していた。
- 未確認: viogpudo の SetPointerShape が白黒の形で失敗していること自体（ドライバーのログを見ていない）。往復の区間で、矢印側でも入力 → present が下がらない理由。
- win-ux のイメージには、カスタム（黄緑）のポインターの設定が残っている。

### 製品にするときの選択肢
1. ゲスト側の設定（インストール時）: `HWCursor=1` と、色付きのポインターのスタイル（色を白にすれば見た目は既定に近い）。手早いが、ユーザーのポインターの好みに触れる。
2. viogpudo を直す: SetPointerShape で白黒の形を ARGB に変換して受け付ける。見た目は変わらないが、ドライバーの作り直しと署名が要る。上流への提案にもなる。

## 追記（11-29 夜 4）: ゲストツールで HWCursor=1 を入れる（main cf2ab37）
- Packaging/GuestTools/install.cmd の手順 1b が display/enable-hwcursor.ps1 を実行する。表示クラスの下で InfSection = VioGpuDod_Inst（または MatchingDeviceId が pci\ven_1af4&dev_1050）のキーに HWCursor=1 を設定し、`pnputil /restart-device` で virtio-gpu を再起動する。
- win-ux で確かめた: HWCursor を 0 に戻してからこのスクリプトだけを実行すると、再起動なしで MOVE_CURSOR が 0 件 → 21 件（20 回の移動）になった。画面はデバイスの再起動の後も戻った。
- 未確認: 自動インストールの最初のログオンで install.cmd 全体を通したときの動き。

## 追記（11-29 夜 5）: I ビームを色付きの .cur に差し替える（main 529f84b〜fc5e30b）
- ゲストツールの手順 1c（display/set-ibeam-cursor.ps1）が、`HKCU\Control Panel\Cursors\IBeam` が空のとき（＝標準の白黒）だけ、白に 1 px の黒の縁の 32 bpp の I ビーム（cursors/intersect-ibeam.cur、32・48・64 px、scripts/make-ibeam-cursor.py で生成）に差し替える。既定のユーザーのプロファイル（Users\Default\NTUSER.DAT）にも入れる。
- win-ux（ポインターを標準の白に戻した後）: メモ帳の本文の上での 40 回の移動で、MOVE_CURSOR は適用前 0 件 → 適用後 42 件（UPDATE_CURSOR 2 件）。I ビームでもハードウェアカーソルの経路に乗る。
- SystemParametersInfo(SPI_SETCURSORS) は、カーソルが変わっているのに FALSE（GetLastError 0）を返した。警告の扱いにした。
- 標準の Windows で値が空（組み込みの白黒とみられる）だったのは IBeam と Crosshair（精密選択）。Crosshair はまだ差し替えていない。
- ゲストツールの手書きのファイルは scripts/guest-tools/ が元。build-guest-tools.sh はそこから写す（以前は install.cmd を中に書き込んでいて、今日の手順を消すところだった）。
- 色付きの I ビームの見た目は、ユーザーが窓で目で確かめて問題なし（11-29）。
- 未確認: 自動インストールで install.cmd 全体を通したとき。新しいユーザーへの反映。
