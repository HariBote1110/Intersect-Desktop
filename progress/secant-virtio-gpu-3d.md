# Secant の virtio-gpu の 3D（viogpu-wddm を動かすための段階）

## Decision
- 道は「既存の部品を組み合わせる」（`vmm_research/notes/gpu-3d-feasibility.md`、E0 の結果は `gpu-3d-e0-utm.md`）。ゲストは utmapp/viogpu-wddm（viogpu3d）、ホストは virglrenderer の Neptune ＋ DXMT／D3DMetal。Secant は virtio-gpu の 3D の機能と blob の割り当てだけを作る。
- 3D は `--virtio-gpu-3d` で付ける（`--virtio-gpu` が前提）。付けないときの 2D の動きは変えない。
- 段階:
  - **E2a**: 機能ビット VIRGL(0)・RESOURCE_BLOB(3)・CONTEXT_INIT(4)、`num_capsets`、`GET_CAPSET_INFO`(0x0108)・`GET_CAPSET`(0x0109)。capset は Neptune（id 7、max_version 0、60 バイト、先頭の u32 が wire_format_version = 2、caps_flags = 0）だけを出す。目標は viogpu3d の KMD の起動（デバイスの状態が「開始」）。
  - **E2b**: 64 ビットの prefetchable BAR、4 GiB より上の PCI の窓（DT の ranges と ACPI の QWordMemory）、virtio-pci の共有メモリーの capability（cfg_type 8、shmid 1）。
  - **E3**: virglrenderer をつなぎ、`CTX_*`・`SUBMIT_3D`・`RESOURCE_CREATE_BLOB`・`MAP_BLOB`・ring_idx 付きの fence を渡す。
- 根拠（viogpu-wddm v0.6 の KMD を読んだ結果。全文は side-session-notes の viogpu3d-start-requirements.md）: StartDevice は VIRGL・RESOURCE_BLOB・CONTEXT_INIT が無いと失敗する（viogpu_adapter.cpp:626/632/638）。HWInit は `GET_CAPSET_INFO` を num_capsets 回送り、id を記録するだけで、応答の失敗時に NULL を参照する不具合がある（:3271-3276）。そのため、出す capset の数と応答は必ず一致させる。共有メモリーと `GET_CAPSET` は起動時には使われない。

## Alternatives considered
- E2a と E2b を一度にやる案: PCI の土台（PCI.swift の 32 ビット限定の BAR、MachineConstants の窓、DeviceTree・AML）まで変更が広がる。KMD の起動の確認と切り離した。
- virgl の capset（VIRGL/VIRGL2）を E2a で出す案: 中身は virglrenderer が作るもので、作り物を返すと後で食い違う。E2a では Neptune だけにした。ただし、VENUS・NEPTUNE の CTX_INIT は VIRGL か VIRGL2 の影のコンテキストを要する（:1620-1628）ので、E3 では virgl の capset も要る。

## Constraints / Gotchas
- 受理された機能ビットは、いまは backend に渡らない（`VirtioPCI.swift` の driverFeatures は transport の中だけ）。ring_idx や blob の動きを機能の受理で変えるなら、E2b か E3 で通知の経路を足す。
- UTM の 3D は `hostmem=8G`。Secant の PCI の窓は 32 ビット（0x1000_0000〜0x3F00_0000、約 752 MiB）だけで、入らない。hv_vm_create(nil) の既定の IPA は 36 ビット（64 GiB）なので、窓は 64 GiB より下に置くか、IPA を広げる。
- viogpu3d が入ったゲストを、3D の機能ビット無しの `--virtio-gpu` で起動すると、起動ロゴで止まる（win-e0 で観測）。
- 資源の texture は、作られた時に current だった GL 文脈の共有グループに入る。ゲストは res 1 と 2 を ctx 0 で作ってから VIRGL2 の文脈 6 を作るので、全 GL 文脈を main と共有させる（c630967）。共有していないと読み出しの FBO に texture を付けられず、1282 になる（run24 で読み出しの失敗は 0 件。画面はまだ 100% 黒で、原因は別）。

## E2a の結果（2026-11-30）
- KMD は virtio の初期化を終えた（DRIVER_OK）。そのために VMM の 2 か所を直した: 起動 framebuffer はデコードが切れても割り当てを保つ（99a5be2）、MSI-X のベクターは Enable に関係なく受け付ける（f633a27、QEMU と同じ）。
- viogpu3d は主画面の資源も `RESOURCE_CREATE_3D` で作る。だから 3D の資源に答えられるまで（E3）、`--virtio-gpu-3d` では画面が出ない。
- 調べるときは `SECANT_VIRTIO_TRACE=<slot>` で virtio-pci の手続きが記録できる（virtio-gpu は slot 4）。

## E3 の設計（2026-11-30）
- ホスト部品は `scripts/build-gpu-deps.sh` が `vmm_research/external/gpu-deps/prefix` に作る（ANGLE、libepoxy、LLVM 15、DXMT、virglrenderer dd0652b1 の neptune・venus なし、render server）。VM なしの確認は `vmm_research/tools/virgl-probe`（init、capset 1・2・7、Neptune と VIRGL2 のコンテキスト）。
- 境目: SecantCore に `GPU3DBackend` のプロトコルを置き、VirtioGPU はそれだけを呼ぶ。実装は新しいモジュール `SecantVirgl`（Swift）と C の `CVirglShim`。shim は virglrenderer と ANGLE を **実行時に dlopen** する（gpu-deps が無くても Secant はビルドでき、3D 無しで動く）。virglrenderer.h は固定のコミットから写して同梱する（MIT）。
- スレッド: virglrenderer と EGL のコンテキストは 1 本の GPU 専用スレッドだけが触る（QEMU が BQL 下のメインループで全部を呼ぶのと同じ考え）。VirtioGPU は 3D モードのとき、制御キューの処理をこのスレッドに渡し、1 ms ごとに `poll()` を呼ぶ。完了（used ring と割り込み）もこのスレッドから出す。
- fence: `VIRTIO_GPU_FLAG_FENCE` の付いたコマンドは、実行したあと `createFence`（INFO_RING_IDX があればコンテキストと ring、無ければ全体）を作り、応答は `fenceRetired` が呼ばれるまで遅らせる。fence の無いコマンドはその場で応答する。
- 画面: 最初の版は CPU で写す。3D の資源は `transferFromHost3D`／読み出しで、blob は `mapBlob` の指す先から、走査出力の枠に写す。EGL から Metal の装置が取れない（EGL_METAL_DEVICE_ANGLE が無い）ので、テクスチャの直接共有は後回し。
- blob の割り当て: `mapBlob` が返すホストのポインタを、BAR4 の基底 + ゲストの指定した offset に `hv_vm_map` する。ホストのページは 16 KiB。offset か大きさが 16 KiB にそろわないときは、まず記録して失敗を返し、頻度を見てから IPA の granule（macOS 26 の `hv_vm_config_set_ipa_granule`）を考える。
- U1 で分かった落とし穴（b9da3e9）: ANGLE の libEGL は GLESv2 を相対名（`GLESv2.framework/...`）で dlopen するので、カレントディレクトリが prefix/lib でないと読み込みで落ちる。shim は各呼び出しの間だけ prefix/lib に移って戻す。`virgl_renderer_callbacks` は virglrenderer がポインタを持ち続けるので、スタックに置くと後で壊れる（shim の状態に置く）。`virgl_renderer_create_fence` の fence id は int に切り詰められる。
- U2 の構成（96b8cde）: GPU スレッドは `GPU3DWorker`。完了は VirtioPCI の `usedRingUpdated` で割り込みを上げる（transport のロック下）。`fenceRetired` は積むだけで、poll の後に適用する（再入しない）。
- 単位: U1 = CVirglShim と SecantVirgl（読み込み、init、capset、各 API の包み）。U2 = VirtioGPU の 3D のコマンドと GPU スレッドと fence（偽の backend でテスト）。U3 = blob と BAR4 への割り当てと SET_SCANOUT_BLOB。U4 = 3D の走査出力を画面へ写す。U1 と U2 は並行。

## GPU スレッドで renderer を作る（2026-11-30）
- 決定: `GPU3DConfiguration.makeBackend` は GPU スレッドで一度だけ実行され、`VirtioGPU` の初期化がその完了を待つ（capset は起動前に決まっている必要がある）。投げられた error は初期化の失敗になり、機械の構成で「virtio-gpu 3D renderer failed to start」として出る。`backend`（テスト用）は従来どおり動く。
- 公開の順序: 状態（`backend`、`capsetList`）は、待たれている側ではなく GPU スレッドのジョブの中で書く。ジョブの直後に GPU スレッドが `serve` を呼ぶので、呼び出し側で書くと競合する。
- 指定の順序: `--gpu-deps <dir>`（`--virtio-gpu-3d` のときだけ有効）、無ければ環境変数 `SECANT_GPU_DEPS`、どちらも無ければ Neptune の capset のみ（3D のコマンドは拒否）。
- chdir: prefix/lib への移動は `vshim_open` と `vshim_init` だけにした。統合テストは他のラッパーで移動無しに通る（テストの cwd はパッケージの根）。
- 概要の件数: 3D のコマンドは GPU スレッドからも `execute()` で数えられている。名前の無いコマンドは 16 進で出ていたので、3D の名前（CTX_CREATE、SUBMIT_3D など）を付けた。E2a の実機で `[none]` だった原因は、数えた経路の欠落ではなく、コマンドが解析されなかったことの可能性があり、未確認。
- 署名: `scripts/build-secant.sh` は ad-hoc 署名で hardened runtime を付けない（flags=0x2）。gpu-deps の dylib は `secant --probe-gpu <prefix>` で開け、capset 1・2・7 が出る。entitlements は変えていない。
- ゲストを起動せずに試す方法: `--kernel` の読み込みは機械の作成より前なので、機械の作成まで進んで止まる設定は無い。そのため隠しフラグ `--probe-gpu <dir>` を置いた。

## E3b: 黒画面の原因（要約の件数と表示先の読み出し）
- 要約が [none] だった原因: ゲストは停止時にデバイスをリセットし（`device_status` を 0 に書く）、リセットが件数と scanout を消していた。総数は別に持つようにした（bbb81c4）。要約には fence の作成数・完了数とリセット回数も出る。
- 表示先の読み出しの失敗（trace で確認、run19）: `READ_PIXELS failed` は全部、VIRGL2 の文脈（gdi-blt、ctx 6）に `CTX_ATTACH_RESOURCE` された 3D の表示先（res 1、1024x768、BGRA）だった。読み出しは文脈 0 で行っていたため、GL error 1282 になり、画面は黒のまま。attach された文脈を記録し、その文脈で読むようにした（cd43bbc）。
- Gotcha: Neptune の文脈に付いた資源を、その文脈で読むと失敗する（統合テストで確認）。Neptune の source に transfer の経路が無いのが理由らしい。文脈 0 で読むと true を返すが、内容は確かめていない。dwm の表示先の扱いは未解決。
- trace の使い方: `SECANT_GPU3D_TRACE=1` で GPU スレッドのコマンドを 1 行ずつ出す（ctx・資源・主な引数・応答）。SUBMIT_3D と 3D の転送と fence と読み出し失敗は先頭 200 件のあと 1000 件ごとに間引く。
- 注意: 統合テストは同じプロセスで renderer を 2 つ開けない（EBUSY）。suite は serialized。
- HOST3D の blob: `RESOURCE_CREATE_BLOB` の文脈を 0 にしていたため renderer に拒否され（0x1200）、dwm の blob が作れなかった。コマンドの ctx を渡すよう直した（6441b5a）。修正後は blob も map も通る（run21）。
- 残る問題（未解決）: 修正後も表示先（res 1、gdi-blt の文脈）の読み出しは全部失敗し（GL error 1282）、画面は 98.4% 黒のまま。`SET_SCANOUT_BLOB` は届かなかった。原因は未特定。候補は読み出し前に残った GL の状態（PIXEL_PACK_BUFFER など）。確認していない。

## E3d: Metal のテクスチャ共有（run25、2026-11-30）
- 決定: ANGLE の EGL_DEFAULT_DISPLAY は CGL の装置で EGL_ANGLE_device_metal が無い。`ANGLE_DEFAULT_PLATFORM=metal`（未設定時のみ）で Metal の装置を取り、`NATIVE_SHARE_TEXTURE`（flags 0x9200）を立てた。probe は available=yes、init rc=0。
- 読み出し: SCANOUT の資源は MTLTexture から、glFinish の後に blit で共有バッファへ写して読む。テストは通る（統合テスト 14 件）。
- run25: res 1 と res 10 は metal 経路、読み出し失敗 0 件。画面は 3 枚とも 100% 黒、色 1 種、MD5 dc92591000b555efd2209032defd7ec6（run24 と同一）。
- Gotcha: テクスチャ共有を有効にしても、画面の黒は直らなかった。黒の原因は読み出しの経路ではない（ゲストが描いた内容が res 1 に届いていない可能性が高い、未確認）。
- Gotcha: `secant` の停止は SIGTERM を pid で送ること（`pgrep -n` は caffeinate を拾う）。run25 では誤った pid に送られ、手動で止めた。


## E3e: blob の割り当て（RESOURCE_MAP_BLOB を hv_vm_map へ、run26、2026-11-30）

### 手順 0（run25 の trace からの事実）
- res 4 と 5（dwm の blob）は ctx 7 に CTX_ATTACH_RESOURCE された（res 33 は ctx 55）。ctx 6 へ付いたのは res 1 と 2 だけ。
- ctx 6 の SUBMIT_3D は 200 件すべて OK_NODATA（ctx 7 は 2 件、同じく OK_NODATA）。
- RESOURCE_MAP_BLOB は 102 件、すべて OK_MAP_INFO。offset は 0x1_0000_0000（16 KiB 境界）と 0x1_0020_1000（4 KiB 境界のみ）が交互に来る。
  blob の size は 2101248（16 KiB の倍数でない）と 1048576（倍数）。offset と size が両方 16 KiB の倍数なのは 7 件、offset のみは 35 件。
  ゲストは blob を 4 KiB 単位で詰めて置いている。

### 決め
- VirtioGPU: offset が `GPU3DConfiguration.blobMapGranule`（16 KiB）の倍数でなければ ERR_UNSPEC、ゲスト範囲（blob の size）が既存の mapping と重なれば ERR_INVALID_PARAMETER。
- 領域の基底が動いたら、各 mapping を旧基底から外して新基底へ張り直す（`blobMapped` の既存の契約で通知）。reset は従来どおり全部外す。
- SecantMachine の `GuestBlobMapper` が hv_vm_map / hv_vm_unmap と、張った先の表を持つ（ロックで保護）。大きさは 16 KiB 単位に切り下げ、切り上げない。
- SecantVirgl: 仮想 pointer が 16 KiB でなければ renderer が拒否し、ゲストへは ERR_UNSPEC を返す。
- 発見: device のロックは `execute` が command 全体で持つ。MAP/UNMAP の中で取り直すと自己デッドロックする（テストで止まって見つけ、修正した）。

### 試して捨てた案
- 4 KiB の offset を hv_vm_map へ張る: HVF の granule は host のページ（16 KiB）で、4 KiB では張れない。
- 切り上げて張る: 次の blob と同じ granule に入り、張る先の host メモリが別の blob のものになるため不可。

### run26 の結果
- MAP_BLOB 32 件: OK_MAP_INFO 16 件（offset 0x1_0000_0000）、ERR_UNSPEC 16 件（offset 0x1_0020_1000）。ERR_UNSPEC は全部 16 KiB 境界の外。
- hv_vm_map / hv_vm_unmap の失敗は 0 件。READ_PIXELS の失敗は 0 件、GL error は 0 件。
- 画面（1920x1080、SIGUSR1）: 2 分 黒 60.83%、色 4032、平均輝度 21.82。4 分 黒 60.78%、色 4094、平均輝度 21.88。6 分 黒 60.78%、色 4094、平均輝度 21.88。
  MD5 は 3 枚とも別。run25 は 3 枚とも 100% 黒、色 1 種だった。
- 停止: power の後 60 秒で SIGTERM（exit 143）。secant と virgl_render_server は残っていない。

### 事実と推測
- 事実: 16 KiB 境界の offset の blob だけが張られた。画面は run25 の 100% 黒から、黒 61%・色 4000 超へ変わった。
- 推測（未確認）: 変化は張られた blob の内容が見えたことによる。残りの黒 61% の中身は未確認。
- 推測（未確認）: 4 KiB 境界の blob（大半）が張れないことが、画面が完全には出ない原因の一つ。

### 次の一手
- 4 KiB 境界の blob を張る方法が要る。候補は (a) 張れない範囲を MMIO として trap し、renderer のメモリへ中継する（遅い）、(b) ゲストが 16 KiB 境界で割り当てるよう KMD 側の offset 決めを確かめる。どちらも未検討。
