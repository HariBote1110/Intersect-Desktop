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

## 追加調査 (p3-vk-kk): ホストだけで再現するか、ツールチェーンの差か

### 目的 / 仮説
- 目的: Venus の描画ワーカーが KosmicKrisp の中で止まる（背景シェーダーのコンパイル中の SIGABRT）を、ホストだけの Vulkan 呼び出しで再現できるかを確かめる。再現できれば、原因が Mesa / KosmicKrisp 側かを切り分ける。
- 仮説 H1: UTM は別の LLVM で Mesa をビルドしており、その差で生成物（事前コンパイル済みカーネル）が壊れている。
- 仮説 H2: 単純な clear / copy の Vulkan 呼び出しで、ホスト上の KosmicKrisp が同じ中止を起こす。
- 反証となる結果: H2 は、ホストの直接呼び出しが同じ条件で中止しなければ棄却する。H1 は、UTM が本リポジトリと異なる Mesa / Loader を固定していれば棄却する。

### 環境
- ホスト: Mac（Apple M4）、macOS (Darwin 25.6.0)。
- KosmicKrisp: osy/mesa eed3e1d9（`scripts/build-gpu-deps.sh` の `MESA_COMMIT`）。`vmm_research/external/gpu-deps/prefix/lib/libvulkan_kosmickrisp.dylib`。ICD は `prefix/share/vulkan/icd.d/kosmickrisp_mesa_icd.json`。
- Vulkan ローダー: osy/Vulkan-Loader 6df86907（prefix の `libvulkan.1.dylib`）。ヘッダーは Homebrew vulkan-headers 1.4.363.0。
- LLVM: ビルド時のみ Homebrew llvm 23.1.6（mesa-clc と precomp のホスト側ツール）。prefix へは入れていない。
- `otool -L prefix/lib/libvulkan_kosmickrisp.dylib` の依存は System の図像と libz / libexpat / libc++ のみで、Homebrew の LLVM は含まれない。
- 試験プログラム: `vmm_research/tools/vk-host-repro/`（`vkhost.c`、`vkpipe.c`、`build.sh`、`build-pipe.sh`、`vert.vert`、`frag.frag`）。実行時は `VK_DRIVER_FILES=<prefix>/share/vulkan/icd.d/kosmickrisp_mesa_icd.json` を付ける。

### 手順
1. `vkhost 100`: 64x64 R8G8B8A8_UNORM への clear、buffer への copy、readback（ゲストのプローブと同じ操作）。その後、空の submit + フェンス待ちを 100 回（待ちは 5 秒）。
2. `vkpipe <mode> 75`: 動的レンダリングで 1 枚の描画。モードは `fs`（頂点 + フラグメント、対照）、`nofs`（頂点のみ。KosmicKrisp が空のフラグメントシェーダーを生成する経路）、`discard`（頂点のみで rasterizerDiscard）。描画の後、異常終了を捉えるため 75 秒保持する。
3. 最小環境（`env -i`、PATH と HOME のみ、ICD の指定だけ残す）で 1 と 2 を繰り返す。
4. KosmicKrisp の環境変数（`MESA_KK_DEBUG=force_robustness`、`MESA_KK_DEBUG=msl`、`MESA_KK_DISABLE_WORKAROUNDS=all`）を付けて 1 と 2 を繰り返す。
5. 既存の `~/Library/Logs/DiagnosticReports` の `.ips` を読み、中止の理由と呼び出しの流れを取り出す。

### 結果（ホスト直接呼び出し）

| 試験 | 内容 | 結果 |
| :--- | :--- | :--- |
| vkhost 100 | clear / copy / readback、空 submit 100 往復 | 画素 64,128,191,255 で一致。100/100 成功。個々の往復は約 50〜170 µs（表示された値の範囲） |
| vkpipe fs 75 s | 頂点 + フラグメント | 描画フェンス完了。75 秒保持後も異常終了なし |
| vkpipe nofs 75 s | 頂点のみ（空フラグメントを KosmicKrisp が生成） | 描画フェンス完了。異常終了なし |
| vkpipe discard 75 s | 頂点のみ、rasterizerDiscard | 描画フェンス完了。異常終了なし |
| 最小環境 | vkhost 50、vkpipe discard 20 s、fs 20 s | 全て成功 |
| MESA_KK_DEBUG=force_robustness | vkhost 20、vkpipe fs 10 s | 全て成功 |
| MESA_KK_DEBUG=msl | vkhost 20、vkpipe fs 10 s | 全て成功 |
| MESA_KK_DISABLE_WORKAROUNDS=all | vkhost 20、vkpipe fs 10 s | 全て成功 |

- 試験中に新しい `virgl_render_server` / `MTLCompilerService` の `.ips` は出なかった。

### 中止の理由（既存の `.ips` から）
- `virgl_render_server-2026-12-02-095543.0003.ips`（SIGABRT）: 中止しているのはワーカーのプロセスで、`_os_crash_msg` を呼んでいるのは MTLCompiler のコンパイル完了ハンドラ（`compileRequestInternal` → `AGX::Compiler::compileProgram<BackgroundObjectProgramKey>`）。ワーカーはコンパイル結果のエラーを受けて中止している。
- `MTLCompilerService-2026-12-02-100509.ips` と `-100510.ips`（run4、10:04〜10:05）: 中止の文言は `bitcode_url is NULL for bundle '%s', filename '%s', extension '%s' and subdirectory '%s'`。呼び出し元は `AGCLLVMObject::readBitcode` ← `AGCLLVMBackgroundObjectFragmentShader::buildStateless`。Apple の AGX コンパイラが、背景オブジェクトのフラグメントシェーダー用のビットコードを資源バンドルから引けず、assert で XPC のコンパイルサービスごと落ちている。ワーカー側の中止は、その失敗を受けた後続の結果である。
- 引数（バンドル名など）は `.ips` に含まれないため、どの背景プログラムかは特定できていない。

### 結論
- 原因の所在: Apple の Metal / AGX コンパイラ（システム側）の内部 assert。「背景オブジェクト・フラグメントのビットコード資源が見つからない」。KosmicKrisp や Mesa が生成した MSL の文法不正ではなく、Apple 側の資源参照の失敗として読める。
- H1（UTM と LLVM の差）: 棄却（根拠付き）。UTM master の `patches/sources` は、KosmicKrisp の本体を osy/mesa `eed3e1d9`、Vulkan-Loader を `6df86907` に固定しており、本リポジトリと同一。UTM の Mesa ホスト側ツールも `brew --prefix llvm`（ビルド時の Homebrew の版）を使う。つまり LLVM 版はどちらも未固定で、差があるとすれば Homebrew の版だけである。さらに、Mesa の LLVM は mesa-clc と precomp（Mesa 側のカーネル）にだけ使われ、Apple が後でコンパイルする MSL のビットコード資源には関与しない。このため LLVM 版で本件の assert を説明することはできない。LLVM 20 / 19 の追加導入、KosmicKrisp の再ビルド、prefix-kk は行っていない（必要性が無いと判断）。
- H2（ホストだけで再現する）: 棄却。上記の全試験で中止は起きなかった。
- 未棄却（未確認）: ゲストの Venus が送る具体的な状態（パイプラインの種類、レンダーパスの属性、デバイスの拡張や機能の組み合わせ）、およびワーカーの起動環境（Secant からの posix_spawn の子プロセス）。試したのは上記の環境変数とプローブの操作だけで、Venus の命令列は再生していない。
- 修正: 行っていない。Mesa にも Secant にも変更は無い。よって VM（win-e0）の再起動による検証も行っていない。

### 次の一手 / 未検証事項
- ワーカーの起動環境を Secant の起動に近づけて再試験する。Venus の命令列を virglrenderer 経由で再生するホスト harness があれば、ワーカーと同じ経路で再現できる可能性がある。
- 中止のメッセージの引数（バンドル名）を取るには、Metal のコンパイルのログ（`MTL_DEBUG_LAYER`、コンパイルサービスのログ）が要る。取得方法は未確認。
- 本件は Apple の内部 assert のため、KosmicKrisp 側での回避策は今のところ見つかっていない。Secant 側では、ワーカーの死亡を検知してゲストの待ちを失敗させる処理が無い点（前の節）が残る。これは別件として扱う。

## 追加調査 (p3-vk-trig): 中止を起こすゲストの操作と、ホストでの再現

### 結論

- 引き金は、ゲストの probe の `vkCmdClearColorImage`。対象は OPTIMAL タイリングの 64x64 R8G8B8A8_UNORM の画像で、そのメモリは Venus が **ホストポインター取り込み**（`VkImportMemoryHostPointerInfoEXT`、`VK_EXT_external_memory_host`）で作ったもの。ワーカーはこの clear の呼び出しの中で、背景オブジェクト・フラグメントシェーダーのコンパイル要求を出し、Apple の AGX コンパイラの assert で MTLCompilerService ごと落ち、ワーカーが SIGABRT で死ぬ。
- ホストだけでも再現した（`vkhostptr image` と `vkhostptr both`、終了コード 134、同じ assert）。通常のデバイスメモリでは再現しない（`plain` は成功）。
- 最も近い代替（`imagelinear`: 取り込みメモリ + LINEAR タイリング）は再現せず、画素も 64,128,191,255 で一致。
- 有力な原因箇所（仮説、未パッチ）: KosmicKrisp は取り込んだホストポインターを `MTLBuffer`（`newBufferWithBytesNoCopy`）にしかしないため、`bo->mtl_handle`（MTLHeap）が NULL のまま。OPTIMAL の画像を結びつけると `kk_image_plane_create_texture` が NULL のヒープから非線形テクスチャーを作る。この経路の前提は `assert(plane->layout.linear || mem->bo->mtl_handle)`（`kk_image.c:855`）で、ビルドは `--buildtype release` のため NDEBUG となり assert は効かない。

### 環境と手順

- ワーカーの起動環境: `proxy_server.c` の `proxy_server_spawn` は `posix_spawn` に `*_NSGetEnviron()` を渡すため、Secant の環境変数はワーカーに引き継がれる（`vmm_research/external/gpu-deps/src/virglrenderer/src/proxy/proxy_server.c:88`）。KosmicKrisp の debug 変数は `kk_debug.c`（`MESA_KK_DEBUG`: nir / msl / force_robustness）と `kk_physical_device.c:1096`（`MESA_KK_DISABLE_WORKAROUNDS`）のみ。VKR の変数は `VKR_DEBUG`（validate / udmabuf / gbm）で、Venus の呼び出しのログは出ない。そのため、API の呼び出しを記録するため、診断用の暗黙レイヤー（`vmm_research/tools/vk-host-repro/vktrace/vktrace.c`）を `VK_ADD_IMPLICIT_LAYER_PATH` と `VKTRACE_LOG` で読み込ませた。Secant のソースとプリフィックスは変更していない。
- VM: win-e0 を 1 回起動（`vk-trig/t1`、`SECANT_GPU3D_TRACE=1`、release secant `.build/release/secant`、ISO `vkprobe-p3-r3.iso`）。クリーンに停止し、EFI 変数の退避ファイルは削除済み。ワーカーは 10:39:35 に SIGABRT で死んだ（`virgl_render_server` の `worker 42936 DIED on signal 6`）。新しい `MTLCompilerService-2026-12-02-104009/104010.ips` と `virgl_render_server-2026-12-02-104010.0003.ips` が出た。
- ゲスト側の出力: 中止は probe の clear の直後。`vkQueueSubmit` の前に死んだため、probe は `vkWaitForFences` の 5 秒待ちでフェンスが完了せず、その後の往復は全て `VK_TIMEOUT`（前回までと同じ症状）。

### 層のログ（ワーカー、中止の直前まで）

```
vkCreateInstance app='vkprobe' apiVersion=0x403000 exts=1 (VK_KHR_portability_enumeration)
vkCreateDevice exts=2 (VK_EXT_external_memory_host, VK_KHR_external_fence_fd)
vkCreateImage type=2D format=37 (R8G8B8A8_UNORM) 64x64 usage=0x3 tiling=OPTIMAL
vkAllocateMemory 16384 (pNext: IMPORT_MEMORY_HOST_POINTER_INFO_EXT)
vkCreateBuffer 16384 usage=0x2 / vkAllocateMemory (host pointer import)
vkCreateBuffer 4096 usage=0x3 / vkAllocateMemory (host pointer import)
vkCmdPipelineBarrier (UNDEFINED -> TRANSFER_DST)
vkCmdClearColorImage color=(0.25,0.5,0.75,1) layout=TRANSFER_DST   <- 中止はこの呼び出しの中
```

ワーカーが記録した以降の呼び出し（`vkCmdPipelineBarrier` 2 回目、`vkCmdCopyImageToBuffer`、`vkQueueSubmit`）は、中止のため一度も届いていない。

### クラッシュレポートの要点（`MTLCompilerService-2026-12-02-104010.ips`）

- 中止: `libsystem_c` の `_os_crash_msg`、assert `bitcode_url`（`AGCLLVMObject::readBitcode`）。呼び出し元 `AGCLLVMBackgroundObjectFragmentShader::buildStateless` → `AGCLLVMBackgroundObjectFragmentShader(...AGCDrawBufferState...)` → `AGCCodeGenServiceBuildRequestInternal`。
- ホストの再現（`vkhostptr-2026-12-02-104238.0004.ips`）も、同じ `_os_crash_msg` と、`AGXMetalG16G_B0` の `findOrCreateDriverProgramVariant<BackgroundObjectProgramVariant>` を経由する。`compileProgram<BackgroundObjectProgramKey>` の呼び出しと一致する。
- 中止の文字列の引数（バンドル名）はレポートに含まれない。

### ホストでの再現（`vk-host-repro/vkhostptr.c`）

| モード | 内容 | 結果 |
| :--- | :--- | :--- |
| plain | 通常のデバイスメモリ（`vkhost.c` と同じ） | 成功（画素 64,128,191,255、往復 2 回成功） |
| image | 画像だけ取り込みメモリ（OPTIMAL） | SIGABRT（終了 134）、`vkCmdClearColorImage` の中で死ぬ |
| both | 画像と buffer を取り込みメモリ（ゲストの配置） | SIGABRT（終了 134） |
| imagelinear | 取り込みメモリ + LINEAR タイリング | 成功（画素 64,128,191,255） |

- 前提: `vkhostptr` は `VK_EXT_external_memory_host` を有効にし、`vkGetMemoryHostPointerPropertiesEXT`（拡張関数として取得）の結果の型を使う。ホストポインターは `posix_memalign` の 16 KiB 境界。
- 再現は host 単独で可能。ゲストの VM 状態に依存しない。

### 候補の回避策（未パッチ、file:line）

1. `vulkan/kk_image.c:855`: `assert(plane->layout.linear || mem->bo->mtl_handle)` が、取り込みメモリ（`mtl_handle == NULL`）に非線形の画像を結びつけても、release ビルドでは止まらない。ここで取り込みメモリに対する非線形の結びつけを拒否する（`VK_ERROR_...`）か、線形レイアウトに切り替えるのが候補。
2. `vulkan/kk_device_memory.c:132-139`: ホストポインターの取り込みは `MTLBuffer` のみで、ヒープを作らない（コメントにも「buffer 専用」と記載）。ここで取り込みメモリに結びつく画像の型を制限する。
3. `vulkan/kk_image.c:402-406`: 画像のフォーマット照会は既に「host memory import image must be linear」を返す。Venus は画像作成時に照会しないため素通りする。照会に合わせて、結びつけ時も同じ判定を行うのが一貫した方法。
4. `vulkan/kk_device_memory.c:67-82`（`kk_GetMemoryHostPointerPropertiesEXT`）: 取り込みメモリの型ビットを、OPTIMAL の画像に対しては返さないようにする案もある（ただし Venus の guest 側の型選択に影響する）。

注意: 候補の 1 と 3 は仮説で、Metal の背景オブジェクトのコンパイルが本当に NULL のヒープに由来するかは未確認。Apple の内部 assert のため、`bitcode_url` の引数（バンドル名）は取れていない。Mesa へのパッチは行っていない。

### 未確認の点

- 背景プログラムの正確な状態（描画バッファの形式、ロードアクション）。ログから確定できるのは clear の呼び出しまで。
- 他の取り込みメモリ（buffer 単独、LINEAR 以外のテクスチャー）が同じ中止を起こすか。
- Secant 側の修正は無し。ワーカー死亡でゲストの待ちが無期限になる点は前回から変わらず、別途扱う。

### 成果物

- 再現ツール: `vmm_research/tools/vk-host-repro/vkhostptr.c`、`vktrace/vktrace.c`、`vktrace/VkLayer_vktrace.json.in`、`build.sh`（両方をビルド）。
- VM のログ（コミットしない）: `vmm_research/external/e0-downloads/results/secant-p3/vk-trig/t1/`（`vktrace.log`、`vmm-logs/`、`guest-out/`）。

## 修正 (kk-fix): ホストポインター取り込みメモリの OPTIMAL 画像

### 原因と修正
- 取り込みメモリは MTLBuffer だけで MTLHeap を持たない（`kk_device_memory.c:132-139`）。そこへ非線形の画像を結びつけると、ヒープ経路が NULL のヒープからテクスチャーを作り、Apple の AGX コンパイラが背景シェーダーのコンパイル中に assert で落ちていた。
- 修正（Mesa, `scripts/patches/mesa/01-host-pointer-optimal-images.patch`）: ヒープを持たないメモリに結びつく非線形の画像は、MTLDevice から直接プライベート記憶域のテクスチャーを作り、常駐集合へ登録する（`kk_image.c` の `kk_image_plane_bind`、3D 画像の配列ビューも同様）。解放時は常駐集合から外してから Metal オブジェクトを解放する（`kk_image_plane_finish`）。OPTIMAL の内容は実装依存のため、ホストポインターとは共有しない。ヒープのある経路は変更しない。
- `scripts/build-gpu-deps.sh` の `build_mesa_kosmickrisp` が、固定 commit の取得後に `apply_patches` でパッチを当てる。

### 検証
- 赤: `vmm_research/tools/vk-host-repro/test-hostptr.sh`（コミット 53f536d）を修正前の prefix に対して実行。image と both が終了コード 134 で失敗。
- 緑: Mesa のみ再ビルド（`mesa-kosmickrisp.done` を削除して `build-gpu-deps.sh` を実行、87 秒、rc=0）。パッチは `01-host-pointer-optimal-images.patch` として適用された。テストは plain / image / both / imagelinear の全てが終了コード 0 で画素 64 128 191 255。
- prefix の再配置性: `libvulkan_kosmickrisp.dylib` に `/Users/` や `/opt/homebrew` の参照は無し。DXMT と virglrenderer-venus のスタンプは変更前のまま（再ビルドなし）。Mesa のビルドディレクトリは残っていない。
- win-e0（Venus, vk-probe ISO, `vktrace-boot.sh kkfix1`）: ゲストの probe は clear / copy / readback が成功。画素 4096 点すべてが 64,128,191,255 で一致（PIXEL_TEST PASS）。フェンスは完了（最初の待ちは 43 ms）。往復 1000 回は errors=0。secant はクリーンに停止し、EFI 変数の退避は削除済み。VM は起動していない。
- 起動の後に、新しい `virgl_render_server` / `MTLCompilerService` の `.ips` は出ず、ワーカーの DIED 行も無し。
- 未確認: この起動では trace layer の `vktrace.log` が書かれなかった（ワーカーの環境に層が載ったかは未確認）。合否はゲストの読み出し結果で判定した。

### 残り
- ワーカー死亡時にゲストの待ちが無期限になる点は前回と同じ。今回は扱わない。
- 別のメモリ組み合わせ（buffer 単独の取り込み、LINEAR 以外のテクスチャー）は、この修正の範囲で再試験していない。
