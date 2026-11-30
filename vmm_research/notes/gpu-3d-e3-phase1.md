# E3 フェーズ 1（2-B・2-A・1-A）の結果

対象: `gpu-3d-optimization-plan.md` の案 2-B（`FenceLatency` の固定長ヒストグラム）、案 2-A（制御要求・`SUBMIT_3D`・応答ヘッダのコピー削減）、案 1-A(1)（Metal 読み出し用 `MTLBuffer` の再利用）、案 1-A(2)（走査出力の矩形コピー）。基準は `gpu-3d-e3-fence-wake.md` の e3miss-2（497af4f）。

## 結論

- 4 項目すべてを TDD（赤のテストを先に、緑の実装を後に）で入れた。全テストは `git archive` の HEAD（77cb1d2）で 2,486 件が通過（`swift test --no-parallel`）。
- win-e0 で d3d11bench を 5 回（hw、1280×720）。present・tris・fill の中央値は基準の ±3 % 以内（許容 5 % 内）。
- 1 フレームあたりの secant の CPU は 0.47 ms（e3wake-1 は 0.50 ms）。許容内。
- フェンスの中央値・p90 は 256 µs・416 µs（基準は正確値で 259 µs・440 µs）。ヒストグラムの誤差の範囲内。
- 取り逃し（安全網での完了）は 0 件。

## コミット

| コミット | 内容 |
| :--- | :--- |
| 272fe29 | test: ヒストグラムのパーセンタイルが正確な順位統計と同じビンに入ること、件数に依らずメモリが一定であることを検証 |
| b89b2ba | feat: `FenceLatency` を固定長の対数ビンヒストグラムに置き換え |
| 83a0825 | test: SUBMIT_3D の分割ディスクリプタと末尾バイト、要求作業領域の再利用、応答ヘッダの旧実装とのバイト列の照合（ゴールデン） |
| d40a123 | feat: 要求の作業領域、`submit3D` のポインタ渡し、`ReplyHeader`（24 バイトの値） |
| d3a98a0 | test: Metal 読み出しバッファが読み出しの間で保たれ、必要な時だけ大きくなること（gpu-deps の結合テスト） |
| 7f5044c | feat: Metal 読み出し用共有バッファを保持し、必要な大きさの時だけ作り直す |
| b49d287 | test: 走査出力の反映が RESOURCE_FLUSH の矩形だけを写し、最初の反映は全体を写すことを検証（赤: 旧実装は全画面を写し、2 件が失敗） |
| 77cb1d2 | feat: 矩形だけを写す。SET_SCANOUT_BLOB の後の最初の反映は全体 |

## 設計と精度

### 2-B: `FenceLatency` のヒストグラム

- 128 µs までは 1 µs 刻み（128 ビン）。以降は 2 のべき乗のオクターブごとに 8 分割、2^21 µs（約 2.1 s）まで（14 オクターブ × 8 = 112 ビン）。合計 240 ビン、固定。
- 百分位は、順位（最近傍順位法）に当たるサンプルを含むビンの下端を返す。128 µs 未満の整数 µs は正確。それ以上は、ビン幅（オクターブの 1/8、つまり値の最大 12.5 %）以内で真の値より小さい。
- 最大値（100 パーセンタイル）・合計・件数は正確（ナノ秒）。2^21 µs を超える値は末尾のビンに入り、百分位はその下端になる（最大値は正確）。
- 試験: 乱数（決定的）2 万件の p10・p50・p90・p99 が、正確な順位統計と同じビンに入ること。件数 100 万増やしてもビン数が変わらないこと。既存の正確値のテスト（1〜10 µs）は変更なしで通る。
- 要約行の書式は変更なし。`summaryText` に精度は書いていない（型の説明に記した）。

### 2-A: 制御要求・SUBMIT_3D・応答

- 3D 制御要求は `VirtioGPU.requestScratch` へ読む（`removeAll(keepingCapacity:)`）。容量は最大要求で一度決まり、以降は変わらない（テスト済み）。非 3D の経路（`handleControl`・カーソル）は従来の `readBytes(_:)` のまま。
- `GPU3DBackend.submit3D(context:commands:)` の引数を `UnsafeRawBufferPointer` にした（API 変更）。要求の本体から、`Array` を作らずに渡す。フェイク backend は `Array(commands)` を記録する（テストの期待値は変えていない）。
- `VirglRendererBackend.submit3D` は、`virgl_renderer_submit_cmd`（非 const の `void *` を取る）へ渡すため、再利用する `submitScratch` へ 1 回コピーする。`Array` の新規確保はない。virglrenderer が読むだけかは確認せず、コピーで安全側に倒した。
- 応答は `ReplyHeader`（24 バイトの値、3 語の little endian）と `payload` に分け、連結しない。`copyOut(_:to:)` はヘッダとペイロードを続けて書く。`PendingFence.reply` は `ControlReply`。
- golden: 旧 `reply` の本体をテストに写し、全応答種別（0x1100〜0x1206、0x11FF）× 要求 6 種（nil、フェンスなし、フェンスと ring フラグ、ring のみ、最大値）× ペイロード 3 種で、新旧のバイト列が一致することを確認。

### 1-A(1): 読み出しバッファ

- `VirglRendererBackend.readBuffer`（GPU スレッド専有）。要求が現在より大きい時だけ作り直す。縮めない。
- 結合テストは gpu-deps のある環境でのみ実行される（`VirglRendererBackend against the built prefix`）。

### 1-A(2): 走査出力の矩形コピー

- `BlobScanout.needsFullCopy`（既定 true）。`SET_SCANOUT_BLOB` で作る時に true。最初の反映（`RESOURCE_FLUSH`）は全体を写して false にする。以降の反映は矩形の行・列だけを写す。
- `readBlobScanout(_:area:)` は `area` が nil か、フレームの画素がまだ無い時に全体を写す。範囲の検査（`needed`）は従来どおり全フレーム分。
- 前提: guest が反映（RESOURCE_FLUSH）で示した矩形だけが変わったと扱う。矩形の外を書き換えて反映しなかった場合、画面には出ない（viogpu の通常の使い方では、変わった範囲を反映する）。

## 計測（win-e0、e3p1-1）

- 手順は e3miss と同じ（d3d11bench 1280×720、各場面 2 s の慣らしの後 10 s、fill 16 枚、`--timeline`、hw 5 回）。ISO は `e0-downloads/e3p1-1.iso`（ボリューム名 E3P11、出力先 `e3p1-1\`）。
- 起動は `SECANT_VIRTIO_TRACE=0 caffeinate -dimsu` で、`--gpu-deps` は `vmm_research/external/gpu-deps/prefix`。起動前に `efi-vars.fd` を `cp -c` で `efi-vars-before-e3p1-1.fd` へ保存。
- 起動前に、`win-e0/disk.img` を使う secant が無いことを確認（別の clone の VM のみ）。ディスクの空きは 25 GiB。
- ゲストは `shutdown /s` で終了し、secant は 318 s で止まった（SIGTERM は不要だった）。結果は停止後に NTFS を読み取り専用で回収（`diskutil mount readOnly`）。
- 保存先: `vmm_research/external/e0-downloads/results/secant-p1/`（`e3p1-1/`、`vmm-logs/vmm-e3p1-1.log`、`cpu/cpu-e3p1-1.txt`）。

### 結果（中央値は 5 回の中央値、基準は e3miss-2）

| 指標 | e3miss-2（基準） | e3p1-1（今回） | 差 | 判定（±5 %） |
| :--- | :--- | :--- | :--- | :--- |
| present（fps） | 2,491（2,385〜2,736） | 2,418（2,260〜2,662） | −2.9 % | 合格 |
| tris（fps） | 1,639（1,558〜1,779） | 1,656（1,605〜1,753） | +1.0 % | 合格 |
| fill（fps） | 77.3（68.7〜80.6） | 78.4（75.8〜80.5） | +1.4 % | 合格 |
| フェンス中央値（µs） | 259 | 256 | −1.2 % | 参考 |
| フェンス p90（µs） | 440 | 416 | −5.5 % | 参考（ヒストグラムのビン下端） |
| 取り逃し（件） | 0 | 0 | — | — |

- 個別の present は 2,260〜2,662、tris は 1,605〜1,753、fill は 75.8〜80.5。

### CPU（secant 本体のみ）

- 手順: 15 秒ごとに `top -l 2 -s 1 -pid <secant>` の 2 回目と `ps -o time`（累積 CPU）を記録した（`cpu/cpu-e3p1-1.txt`）。ベンチの区間は、ゲストの `loop.log` の `loop start`（03:28:35）から `loop done`（03:32:25）まで。ホストの時計（12:28:35〜12:32:25）で、累積 CPU を直線補間した。
- 区間の CPU は 98.5 s、フレームの合計は 209,482（present 122,093・tris 83,479・fill 3,910）。1 フレームあたり **0.47 ms**（e3wake-1 は 0.50 ms、108.0 s / 215,814）。
- 基準との比較は、e3wake-1 の値（0.50 ms）に対して行った。e3miss-2 の CPU は計測していない。
- virgl_render_server の CPU は採らなかった（secant 本体のみ、e3wake の記録方法と揃えた）。

## 未確認・注意

- アイドル時の CPU は、この計測では取っていない（フェーズ 1 の変更はアイドル経路に触れていない）。
- 2-A の `submit3D` の 1 回のコピーは残した。virglrenderer が渡されたバッファを書かないことは確認していない。
- 1-A(2) の矩形の外は前の画素のまま。guest が矩形の外を変えて反映しなかった場合、画面は古いままになる。実際の viogpu がこの前提を満たすかは、Windows の画面（スクリーンショット）で確かめていない。
- 計測時の HEAD には、他の作業者のコメントだけの変更（cbb46fb、`FrameCapture.swift`）が含まれていた。振る舞いは変わらない。
- 同じ 5 回の計測の範囲では、present の下限（2,260）は基準の下限（2,385）より低い。中央値は基準より 2.9 % 低いが、基準と同じ誤差の範囲内。

## ウィンドウ表示の目視確認（2026-12-01）
- IOSurface を表示層へ直接渡す変更（d03c8e4）は、3D の実画面をウィンドウで出す経路では自動の撮影で確かめられなかった（`screencapture -R` は上に重なった別のウィンドウを写し、`-l` は secant の窓の番号が CGWindowList に出ず使えなかった）。
- 838260e を `--virtio-gpu-3d --window` で起動し、ユーザーが目で確かめて「問題なさそう」（色、透け、ちらつき）。X バイトを alpha として読む心配は、この確認では表に出ていない。
