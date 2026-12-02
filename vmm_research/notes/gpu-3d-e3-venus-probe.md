# E3 研究: win-e0 の Venus 経路で Vulkan を動かす試み（vkprobe）

## 目的

win-e0（Windows 11 arm64）のゲストで小さな Vulkan プログラムを動かし、Venus 経路（capset 4）でどこまで届くかを確かめる。見えたデバイス、画素の検査、往復時間、capset 4 の証拠を記録する。

## 手順

- プローブ: `vmm_research/tools/vk-probe/vkprobe.c`（x64 PE、mingw-w64、`build.sh`）。`vulkan-1.dll` を実行時に読み込み、ヘッダーは Homebrew の vulkan-headers 1.4.363.0 を使う。import ライブラリは使わない。
- ISO: `vkprobe-p3-r3.iso`（ボリューム名 VKPROBEP3）。自動実行は bench と同じ仕組み（ゲストの `C:\e0\auto.cmd` が `D:\e0auto\loop.cmd` を呼ぶ）。結果は `C:\e0\out\vk-probe\` に書き、最後に電源を切る。
- 起動: release 版 secant（sha1 `dfd5bfa4e2a3ec4ea487937e934a86e3f1ec319d`、hypervisor エンタイトルメント付き）、`--gpu-deps vmm_research/external/gpu-deps/prefix`、`SECANT_GPU3D_TRACE=1`。win-e0 のみ。3 回起動し、いずれも自力で電源が切れた（停止までおよそ 112〜182 秒）。
- 回収: `hdiutil attach -readonly -nomount` と `diskutil mountDisk readOnly` で読み取り専用に読んだ後、取り外した。

## 結果

### デバイス（3 回とも同じ）

- ローダー: `C:\WINDOWS\SYSTEM32\vulkan-1.dll`、ローダーのバージョン 1.3.301。
- インスタンス: apiVersion 1.3 で `VK_SUCCESS`。
- 物理デバイスは 1 つ: `Virtio-GPU Venus (Apple M4)`、vendorID 0x106b、deviceID 0x0064、INTEGRATED_GPU、apiVersion 1.4.340。
- ドライバー: `venus`（driverID 22）、`Mesa 26.1.0-devel (git-68b837cda8)`、適合 1.4.0.0。
- メモリ: ヒープ 1 つ、25,559 MiB（device-local）、メモリ型 1 つ（propertyFlags 0xf）。
- キュー: ファミリー 0、フラグ 0x7（graphics、compute、transfer）、数 1。
- デバイス拡張: 132 個（`VK_KHR_external_memory_win32`、`VK_KHR_external_fence_win32` など）。
- `vkCreateDevice` と `vkGetDeviceQueue` は成功。

### 画素の検査と往復時間: 届かなかった

- `vkCreateImage`、メモリの確保と結合、バッファ、コマンドプール、`vkBeginCommandBuffer`、`vkEndCommandBuffer` は全て成功。
- `vkQueueSubmit`（clear と copy）は `VK_SUCCESS` を返した。
- しかし `vkGetFenceStatus` は submit の直後に `VK_NOT_READY`、5 秒待っても `VK_TIMEOUT`。フェンスは一度も完了しなかった。
- そのため画素の検査（期待値 64,128,191,255 ±1）は実行できず、結果は FAIL 扱い（未検査）。
- 空の submit と待ちの往復（1,000 回の計画）は、3 回目の実行で 20 回だけ試した。全て `VK_TIMEOUT`（1 秒ずつ、中央値 1,013,981 µs）。往復時間の数値は意味を持たない。

### 起動ごとの経過

| 回 | 処理 | 結果 | プロセスの終了 |
| :--- | :--- | :--- | :--- |
| 1 | 無限待ち | submit は成功、待ちの途中で異常終了 | 0xC0000409（約 24 秒） |
| 2 | 5 秒の待ち | 5 秒で `VK_TIMEOUT`、その後 異常終了 | 0xC0000409（約 27 秒、要約の前） |
| 3 | 5 秒の待ち、20 回の往復、デバイスの後始末を省略 | 要約まで出力、フェンス未完了 | 0xC0000409（約 94 秒、`PROBE_END` の前） |

- 0xC0000409 は STATUS_STACK_BUFFER_OVERRUN（fast-fail）。ドライバー側の中止か、プローブ側の不正な呼び出しが原因と考えられる。
- 3 回目は `vkDestroyInstance` を、生きたデバイスを残したまま呼んでいる。これは Vulkan の使い方として不正で、終了時の異常終了の原因はこれかもしれない（未確認）。
- 1・2 回目の異常終了の場所は特定できていない（プローブのログは最後の呼び出しまでしか残らない）。

### capset 4 の証拠（VMM ログ、`SECANT_GPU3D_TRACE=1`）

- 機能の列挙: `GET_CAPSET_INFO`（0x108）は 4 回（index 0〜3）。
- `GET_CAPSET`（0x109）の要求は id 4 が 1 回、id 7（Neptune）が 24 回以上。
- id 4 の要求の直後に `CTX_CREATE ctx=73 init=0x4 name=venus-win32 -> OK_NODATA`。Venus の文脈が作られた（3 回の起動とも同じ）。
- ctx 73 の `RESOURCE_CREATE_BLOB` と `RESOURCE_MAP_BLOB`（サイズ 135,168、1,048,576、4,096、8,388,608 バイトなど）が成功し、後に `UNMAP` と `CTX_DESTROY` で閉じた。
- 描画サーバーのログ（`virgl_render_server`、Neptune の `npt:` 行）に Venus の行は無い。ctx 73 のリングの作成（`created ring`）も無かった。Neptune の文脈（ctx 7、17、75 など）にはリングの作成が出る。
- `SUBMIT_3D` のログは先頭 200 件と 1000 件ごとに間引かれるため、ctx 73 の submit が描画サーバーまで届いたかは、このログからは確認できない。

## 結論

- 経路は一段目まで通る。ローダーは System32 の `vulkan-1.dll` を読み、Mesa の Venus ドライバー（`Virtio-GPU Venus (Apple M4)`）でインスタンスとデバイスまで作れた。前回の報告で「System32 の vulkan-1.dll は読み取り専用マウントでゼロ埋めに見えた」としたのは誤りで、ゲストでは正常に読み込まれた。
- ただし submit のフェンスが完了しない。空の submit も完了しない。経路のどこかで待ちが止まっていると見られる。仮説は、Venus の描画サーバーが submit を処理していない（リングが作られていない）ことだが、未確認。
- 異常終了（0xC0000409）が 3 回とも起きた。1 回目と 2 回目はフェンスの待ちの中、3 回目は終了時。

## 未確認の点と次の手

- Venus の描画サーバー（`vkr`）が動いているか。起動時に `ps` で別プロセスが出るか、描画サーバーのデバッグ変数を付けて確かめる。
- `SUBMIT_3D` の ctx 73 の分を間引かずに記録する（ctx ごとに数える）。
- 異常終了の場所。プローブに段階ごとのログを足す（`vkDestroyInstance` の前にデバイスを必ず破棄する）。
- 使われた ICD の DLL（vulkan_virtio.dll か別の Mesa Venus か）は、このプローブのログからは分からない。
- 往復時間と画素の値は未計測。

## 成果物

- ソース: `vmm_research/tools/vk-probe/vkprobe.c`、`build.sh`、`.gitignore`（`*.exe` を無視）。
- 結果（コミットしない）: `vmm_research/external/e0-downloads/results/secant-p3/vk/`（`run1-guest-out`、`run2-guest-out`、`run3-guest-out`、`vmm-logs/`）。

## 追加調査: Venus の仕事が完了しない原因（p3-vkdbg）

結論: Secant ではなく、ホストの Vulkan ICD（KosmicKrisp）が Metal の背景シェーダー・コンパイルで SIGABRT を起こし、Venus の描画ワーカー（ctx 73 の worker）が死んでいた。フェンスが完了しないのはこのため。Secant に修正は入れていない。

証拠（`vmm_research/external/e0-downloads/results/secant-p3/vk/vmm-logs/vmm-vk-run4-diag.log`、診断用に `SECANT_GPU3D_TRACE=all` と `VIRGL_LOG_LEVEL=info` を付けた起動。Secant の診断用一時変更は戻し済み）:

- `CTX_CREATE ctx=73 init=0x4 name=venus-win32 -> OK_NODATA`（13551 行目）。ctx 73 の `SUBMIT_3D` は 13 件あり、すべて `ring=0`。各フェンスは作られた直後に retire された（`FENCE retired ctx=73 ring=0`）。`ring>0` のフェンスは 0 件。
- 13635 行目（`RESOURCE_MAP_BLOB ctx=73 res=96`、8 MiB）の後、13639 行目に `virgl_render_server[19131] worker 20079 DIED on signal 6`（10:04:20）。以後、ctx 73 の命令は一つも記録されない。
- 同じ異常終了は 3 回の起動（run1〜run3）でも起きた。`~/Library/Logs/DiagnosticReports/virgl_render_server-2026-12-02-095030.ips`、`-095306.0002.ips`、`-095543.0003.ips` は全て SIGABRT。crashed スレッドは `MTLCompiler compileRequestInternal` → `AGX::Compiler::compileProgram<BackgroundObjectProgramKey>` → `_os_crash_msg` で、読み込まれた図像に `libvulkan_kosmickrisp.dylib` が含まれる。
- 診断ログの `vkr:` 行は 0 件（`VIRGL_LOG_LEVEL=info` でも vkr のエラーは出ていない）。ワーカーは vkr の処理中にエラーを出さずに Metal のコンパイルで落ちている。
- `DIAG watch` の先頭 400 件は ctx 7 と 17 だけで、ctx 73 は含まれない。ctx 73 のフェンスは即座に retire したため、Secant が ctx 73 の poll fd を待つ場面は無かった。

解釈と未確認の点:

- Secant は ctx 73 の SUBMIT_3D を受け取り、virglrenderer に渡している（`createFence` も成功）。submit が届かなかったとは言えない。
- 死因は Metal の背景シェーダー・コンパイル（KosmicKrisp の内部パイプライン）と見られる。どのパイプラインかは `.ips` のスタックからは特定できず、abort のメッセージも未取得。
- プローブのゲスト側の出力は run4 では読んでいない。死亡時刻とプローブの各 Vulkan 呼び出しの対応は未確認。
- 修正の対象は virglrenderer ではなく KosmicKrisp / Metal 側（スコープ外）。Secant 側では、ワーカー死亡を検知して Venus の文脈を失敗させる処理が無い点が気になる（ゲストの待ちが無期限になる）が、これは別途扱う。
