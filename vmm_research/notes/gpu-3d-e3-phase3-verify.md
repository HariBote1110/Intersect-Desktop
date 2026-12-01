# E3 フェーズ 3 の検証: hw 計測と解像度要求（win-e0）

## (a) ベンチ（計測済みの値）

- バイナリ: release a9c4233（`.build/release/secant`、sha1 a9c423320d3cfebb34bd92e7df973b1b962dccde）
- 開始時の負荷: 4.50
- hw 5 回の中央値: present 2,581 fps（2,581 / 2,536 / 2,644 / 2,428 / 2,626）、tris 1,691（1,691 / 1,740 / 1,763 / 1,458 / 1,651）、fill 80.8（81.04 / 81.04 / 80.82 / 77.88 / 77.12）
- e3p2-1 との比較（present 2,709 / tris 1,739 / fill 81.2）: present 約 −5 %、tris 約 −3 %、fill 約 −0.5 %。日々のばらつきの範囲内と見なす。
- VMM ログには SET_SCANOUT_BLOB=12,167、RESOURCE_FLUSH=12,206 が出ている。ゲストは約 1 フレームに 1 回、走査出力の blob を設定し直している。これが 0ab147f の遅延複写（要求時だけ複写する）が効く理由。

## (b) 解像度要求（resize）

- 起動: `--virtio-gpu 1920x1080 --virtio-gpu-3d --gpu-boot-framebuffer --display-size 1920x1080`、CD-ROM なし、制御 FIFO 経由。VMM ログは `vmm-logs/vmm-resize.log`（結果ディレクトリ `secant-p3/verify/`）。
- 起動時刻は 08:04:21。`SET_SCANOUT` の行はこのログに出ない（`SECANT_VIRTIO_TRACE=0` のため）。そこで「デスクトップ到達」の判定はできず、起動後およそ 5 分 40 秒で最初の画面を取った。
- 要求 1: `resize 1280 800`（08:10:37 に送信）。VMM は `[ctl] resize 1280x800` を出力。その 20 秒後に取った画面は 1920x1080。
- 要求 2: `resize 1600 900`（08:11:15 に送信）。VMM は `[ctl] resize 1600x900` を出力。その 20 秒後に取った画面も 1920x1080。
- 結論（2026-12-02 追記、オーケストレーターがログを読み直した）: **ゲストは切り替わっている。** 描画サーバーのログで、要求を送ったのと同じ秒に DWM（ctx 7）が新しい大きさの swapchain を作っている（08:10:37 に `exported blob_id=3488 1280x800 … (ctx 7)` ほか 6 枚、08:11:15 に `exported blob_id=3495 1600x900 … (ctx 7)` ほか 6 枚）。切り替えにかかる時間は 1 秒未満。
- 画面の取得が 1920x1080 だったのは別の問題。窓なしの SIGUSR1 の画面取得が `frame source: boot framebuffer` を読んでおり、3D の走査出力を読んでいない（ベンチの起動の最後の取得も同じ）。画面取得の不具合として直す。
- 終了: 08:11:58 に `power` を送ったがゲストは止まらず、3 分後（08:15:01）に secant を kill した。クリーン終了ではない。
- 残件: 画面取得を走査出力（scanout）側に変えるか、`SET_SCANOUT` と `GET_DISPLAY_INFO` のログを出して、ゲストが 1280x800 / 1600x900 へ切り替えたかを確かめる。また `efi-vars.fd` のバックアップ（`images/win-e0/efi-vars-before-verify-resize.fd`）は、クリーン終了していないため削除していない。
