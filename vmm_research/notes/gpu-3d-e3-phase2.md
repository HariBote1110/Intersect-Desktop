# E3 フェーズ 2：走査出力の Metal テクスチャを CAMetalLayer で直接表示（1-B）

## 目的
外部レビュー（gpu-3d-optimization-plan.md）の 1-B。RESOURCE_FLUSH ごとの CPU の全画面コピーをやめ、virglrenderer の `id<MTLTexture>` をそのまま窓へ出す。

## 変更（main、未 push）
- 段階 A（テスト 8df1f5e、実装 03668dd）: シムに `vshim_scanout_texture`（3D 資源は `resource_get_info_ext`、blob は `create_handle_for_scanout`）と解放を追加。`GPUScanoutTextureSlot` がテクスチャ・大きさ・通し番号を公開する。テクスチャがある間、flush は通し番号を上げて CPU の写しを古いと印すだけ。`captureScanout` は GPU スレッドで遅延コピーする（失敗時は印を残して再試行、GPU スレッド上なら直接）。リセットは公開をロック内で即座に外し、解放だけ GPU スレッドへ回す。
- 段階 B（テスト 2c6c273、実装 9b2994b）: `MetalScanoutPresenter`（CAMetalLayer、テクスチャの device から作るコマンドキュー、blit 1 回、完了を待たない）。FramePump は（テクスチャ本体・通し番号・幅・高さ）が変わった時だけ表示し、取り込みを呼ばない。表示できない・無い時は IOSurface の経路へ戻り、戻った最初の回は面を必ず渡す。写す範囲は走査出力の大きさと描画先の小さい方。
- 実装は Logfare の MiniMax M3.1 Flash、レビューは Kimi K3.1 Pro（GLM 5.3 Flash は 503 で不成立）。

## 確認
- swift test 全体 2518 件通過（USBTablet の 1 件は負荷時のみの時間切れで、単独 3 回通過）。
- win-e0 を `--virtio-gpu-3d --window` で起動：`[ui] scanout shown through CAMetalLayer (80, 1024x768)`（80 = bgra8Unorm）。代替経路への落ち込みは 0 回。ユーザーの目視で「問題ない」（2026-12-01）。上下反転なし。

## 未検証・残り
- 描画との同期なし：ANGLE 側の描画完了を待たずに blit する（UTM と同じ方式）。途中の絵が見える兆候は目視では無し。MTLSharedEvent での同期は未着手。
- `nextDrawable()` は最長 1 秒止まり得る（隠れた窓など）。取り込みキューが止まるだけでメインスレッドは止まらない。
- CPU 時間・present 遅延の計測は未実施（次の計測で基準 e3p1-1 と比べる）。

## 3-B：kqueue 1 本の待機と起床の合体（テスト db7addf、実装 2525167）
- 起床は EVFILT_USER（EV_CLEAR）。フェンスの記述子は待機ごとに 1 回の kevent で EV_ADD（閉じて番号が使い回された記述子も拾うため毎回）、外れたものは EV_DELETE（ENOENT は無視）。
- 合図は、GPU スレッドが kevent の待機中で、その待機でまだ送っていない時だけ送る（`waiting`・`wakeSent` は condition で保護）。処理中の依頼 100 回で合図は 1 回以下（テストで確認）。
- 完了したフェンスは配列を作り直さず、その場で詰める。
- レビュー（Haiku）の指摘から：kevent 失敗時は登録の可能性がある記述子を残す。不正な記述子での眠りは代替の間隔（1 ms）だけ。
- 実装とレビューは Haiku 5.5（Logfare は MiniMax・DeepSeek が 503、Kimi がレート制限で使えなかった）。

### 計測（win-e0、e3p2-1、HEAD 2525167、手順は e3p1-1 と同じ、窓なし）

| 指標 | e3p1-1（基準） | e3p2-1 | 差 |
| :--- | :--- | :--- | :--- |
| present（fps） | 2,418（2,260〜2,662） | 2,709（2,521〜2,790） | +12.0 % |
| tris（fps） | 1,656（1,605〜1,753） | 1,739（1,667〜1,777） | +5.0 % |
| fill（fps） | 78.4（75.8〜80.5） | 81.2（79.7〜81.4） | +3.5 % |
| フェンス中央値 / p90（µs） | 256 / 416 | 256 / 416 | 0 % |
| フェンス最大（µs） | 73,371 | 96,693 | 単発 |
| 取り逃し | 0 | 0（安全網のタイムアウト 2 件、いずれも依頼待ちなし） | — |
| CPU（ms/フレーム、secant 本体） | 0.47 | 0.46 | −1.7 % |

- 中央値は結果ファイルから計算し直して一致を確認。
- 1 回ずつの比較。present の範囲は一部重なる（e3wake-1 の 2,563 とも近い）ので、+12 % の全部が 3-B の効果とは言い切れない。少なくとも悪化はなく、フェンスの遅延は変わらない（待機の仕組みの差は 1 回の起床あたり数 µs の規模のため）。
- 結果: `vmm_research/external/e0-downloads/results/secant-p2/`（e3p2-1/、vmm-logs/、cpu/）。ISO は `e3p2-1.iso`（E3P21）。起動スクリプトはリポジトリに無く、VMM ログのヘッダーから起動行を組み直した（パスと SMBIOS UUID 以外は同じ）。

## 3-A（範囲を絞った版）：描画器の呼び出し中はデバイスのロックを外す（テスト 0ad5771、実装 74c57c0）
- 1-B で表示側はフレームごとに captureScanout を呼ばなくなり、表示がロックで待たされる問題は大半が消えた。残っていたのは、カーソルの命令（vCPU のスレッドで処理）が同じロックを取るため、GPU スレッドの SUBMIT_3D 中にゲストがマウスを動かすと vCPU が止まること。
- SUBMIT_3D・TRANSFER_TO_HOST_3D・TRANSFER_FROM_HOST_3D だけ、命令の計数をロック内で行い、描画器の呼び出しはロックの外にした。TRANSFER_TO_HOST_3D の成功後は短くロックを取り直し、scanout を読み直して scanoutHasContent を立てる。ほかの命令は従来どおり。
- テスト：描画器の呼び出しを止めたまま、MOVE_CURSOR・cursorSnapshot・hasScanout が 1 秒以内に返る（変更前は時間切れ）。5 回連続で通過。全体 2523 件通過。
- レビュー文書の案のうち、GPU スレッド専有状態の全面的な分離（contexts・blob の対応表など）はしていない。効果に比べて競合の危険が大きいため。
- ベンチ（d3d11bench）はカーソルを動かさないので、この変更の効果は測っていない。体感の確認は未実施。
