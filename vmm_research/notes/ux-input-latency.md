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