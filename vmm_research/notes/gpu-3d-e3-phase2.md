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
- 3-A（ロック分割）・3-B（kqueue 統合、起床の合体、fd の保持）は未着手。
