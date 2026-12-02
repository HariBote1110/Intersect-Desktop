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
- chdir（解消済み）: shim から chdir / fchdir を全部外した。原因は 2 つあった。ANGLE の libEGL は GLESv2 を `GLESv2.framework/...` の相対名で開き、libepoxy も `EGL.framework/...` と `GLESv2.framework/...` を相対名で開く。どちらも process のカレントディレクトリを基準に解決されるので、以前は prefix/lib へ移る必要があった。dlopen の先回り（絶対パスで先に読む）は効かなかった（相対名は読み込み前にファイルを探すため）。そこで prefix の部品の作り方を直した。`scripts/build-gpu-deps.sh` が ANGLE の `system_utils.cpp`（macOS の枝）を `SearchType::ModuleDir` に、libepoxy の `dispatch_common.c` を「libepoxy の置かれたディレクトリ基準で解決する」版に、ビルド前に当てる（どちらも冪等）。shim はどのライブラリも prefix の絶対パスで開く。
  - 新しい prefix は当初 `vmm_research/external/gpu-deps/prefix-p3` に作り、2026-12-02 に `prefix` へ置き換えた（旧 prefix は削除。virglrenderer は描画サーバーの絶対パスを埋め込むため、置き換え後に作り直した）。旧 prefix を APFS の複製（`cp -c`）し、ANGLE・libepoxy・virglrenderer・DXMT を `GPU_PREFIX=…/prefix-p3 GPU_STAMPS=…/stamps-p3 scripts/build-gpu-deps.sh` で作り直した（ANGLE 148 s、libepoxy 5 s、DXMT 30 s、virglrenderer 13 s）。旧 prefix は触っていない。
  - 注意: 旧 prefix（`prefix`）の libEGL と libepoxy は相対名のままなので、この shim では開けない。`INTERSECT_GPU_DEPS` などで prefix を指す場合は、prefix-p3 相当に作り直すか、旧 prefix の該当 stamp（angle・libepoxy・virglrenderer・dxmt）を消して同じスクリプトで作り直す必要がある。
  - テスト: `VirglWorkingDirectoryTests` の「描画器の初期化中もカレントディレクトリが変わらない」は、変更前は 13181 回のサンプルのうち 8391 回（約 64 %）で prefix/lib を見て失敗し、変更後は通る。「別のディレクトリからでも 2D の往復が通る」も通る。統合テストの prefix は prefix-p3 を指す。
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

## E3f: 4 KiB の IPA granule（run27、2026-11-30）

### 手順と API
- SDK（MacOSX.sdk の Hypervisor.framework/Headers/hv_vm_config.h）: `hv_ipa_granule` の `HV_IPA_GRANULE_4KB` / `HV_IPA_GRANULE_16KB`、`hv_vm_config_set_ipa_granule(config, granule)`、`hv_vm_config_get_ipa_granule`、`hv_vm_config_get_default_ipa_granule`。すべて `API_AVAILABLE(macos(26.0))`。このホストの SDK（Darwin 25.6）に存在する。
- 決め: 3D の VM だけ 4 KiB を設定し、`hv_vm_create` の前に行う。失敗または API が無いときは 16 KiB のまま動かし、ログに理由を出す（`chooseBlobMapGranule`）。
- `GPU3DConfiguration.blobMapGranule`（static から、device ごとの値へ）。VirtioGPU の offset 検査、VirglRendererBackend の host pointer の整列、GuestBlobMapper の大きさの切り下げと整列が、同じ値を使う。
- 配布の下限は macOS 15 のまま。API の呼び出しは `#available(macOS 26.0, *)` の中だけ。テストは各テストで availability を確かめる。
- 16 KiB のフォールバックは単体テストで確かめた（4 KiB で 0x1_0020_1000 / 0x201000 を張る、16 KiB では拒否）。

### run27 の結果
- ログ: 3D の granule は `[v2] 3D: IPA granule 4 KiB`（16 KiB への戻しは無し）。
- RESOURCE_MAP_BLOB 95 件、すべて OK_MAP_INFO。拒否 0。run26 は 32 件中 16 件が ERR_UNSPEC だった。
- うち 85 件は offset が 4 KiB 境界のみ（16 KiB の外）。4 KiB granule で初めて張れた分。
- RESOURCE_UNMAP_BLOB 83 件。blob の hv_vm_map / hv_vm_unmap の失敗は 0 件。
- 画面（1920x1080）: 2 分・4 分・6 分の 3 枚は MD5 が同じ（b9b2a808...）。黒 98.38%、色 256、平均輝度 2.48。黒でない部分は中央の 368x509 の一塊（x 776〜1143、y 354〜862）。run26 は黒 60.8%、色 4000 超（README の数字。run26 の PNG は残っていない）。
- スキャンアウト: 2 分の時点で SET_SCANOUT_BLOB の res 14、4 分も res 14、6 分は res 15。停止時に SET_SCANOUT res 0 で無効化。boot framebuffer（BAR0）は "decode disabled" のまま。run26 は SET_SCANOUT 34 件で SET_SCANOUT_BLOB は無し。run27 は SET_SCANOUT_BLOB 3887 件。
- CTX_CREATE: run27 は 105 件。virgl-shadow-win32 51、名前無し 14、msedgewebview2.exe 11、msedge.exe 11、LogonUI.exe 3（ログの 1608 行目が初出）、Explorer.EXE 1（11799 行目）、msedge の初出は 13498 行目、dwm.exe 2、dxdiag.exe 2。run26 は 34 件（virgl-shadow 16、dwm.exe 16、virgl-gdi-blt 1。LogonUI や Explorer は無し）。run25 は 106 件（virgl-shadow 52、dwm.exe 20、Explorer 4、LogonUI 3 は 5595 行目）。
- guest の異常: vCPU の終了は CANCELED と EXCEPTION（esr=0x5a000000、HVC の EC）。data abort は 434,470 件（run26 は 541,944、run25 は 1,595,688）。hang や例外を示す行は無い。
- 所要: run27 は 382.57 s で停止、run26 は 420.53 s、run25 は 934.99 s。ログに時刻が無いため、Windows の logon の時刻は測れなかった。
- 停止: power を 08:45:20 に送り、secant は SIGTERM 無しで自然終了（done は 08:46:23）。残りのプロセス無し。

### 事実と推測
- 事実: 4 KiB の granule は VM に設定できた。16 KiB 境界の外の blob（85 件）も張れ、張った blob に hv_vm_map の失敗は無い。
- 事実: 画面は黒 98% に変わり、3 枚は同じ。run26 の黒 61%、色 4000 超よりも黒が多い。
- 推測（未確認）: guest は run26 より先へ進んだ（LogonUI と msedge の contexts が出る）が、表示に使われる res 14/15 の中身が読まれていない。
- 推測（未確認）: 中央の一塊が Intersect のスプラッシュかどうかは、画像検査（sub-agent）で確かめるまで分からない。
- 推測（未確認）: 2 分と 4 分の画面が同じことから、6 分まで表示が更新されなかった。

### 次の一手
- res 14 と 15 について、SET_SCANOUT_BLOB の後の TRANSFER と READ_PIXELS の trace を調べ、guest がそこへ描いているかを確かめる。
- 中央の一塊の中身は、画像検査の sub-agent に頼む（この段階では未確認）。

## U4: blob の走査出力を画面へ（run28、2026-11-30）

### 決め
- SET_SCANOUT_BLOB のときと RESOURCE_FLUSH のたびに、blob の host pointer から plane 0 の stride と offset に従って width × height 行を複写する（`readBlobScanout`）。フレームはスキャンアウトの形式のまま持ち、表示で色順を変える。2D の経路と同じ扱い。
- ポインタは、ゲストが MAP していればその mapping、なければ `mapBlob` を一度だけ呼んで host 専用の mapping として `blobHostMappings` に保持する。ゲストの MAP はその mapping を引き継ぎ、`mapBlob` を二度呼ばない。host 専用の mapping は、blob の unref と device のリセットで `unmapBlob`。
- virglrenderer の `virgl_renderer_resource_map` は、資源が既に mapped なら EINVAL を返す（virglrenderer.c の 1284 行）。だから同じ資源を二度 map しない設計にした。
- 範囲外の複写は拒否し、直前のフレームを残す。同じ資源・大きさ・形式の再設定ではフレームを引き継ぐ。
- trace: `SECANT_GPU3D_TRACE` で `BLOB_SCANOUT` の行を、取得元（guest-map / host-map）・大きさ・stride・offset・形式が変わったとき、と拒否されたときに出す。

### run28 の結果（修正 c0d3db2 より前の secant）
- 走査出力の blob（res 13・14・15）の host mapping は一度も張れず、`BLOB_SCANOUT failed ... reason=map` が 287 件。複写できた blob は 0 件。
- 画面は run27 と同じ MD5（b9b2a808...）、黒 98.38%、色 256、平均輝度 2.48。
- 停止は power の後 60 秒で終わらず SIGTERM が必要だった（run27 は自然終了）。残ったプロセスは無し。

### 事実と推測
- 事実: res 13 は HOST3D（mem 2、flags 0x2 = SHAREABLE）で、ctx 7 の Neptune が「shared: exported」したもの。ゲストは res 13 を MAP していない。
- 推測（ソースからの読み。実機では未確認）: Neptune の pending blob は map_info 0 を付ける。`virgl_renderer_resource_get_map_info` は cache が NONE（0）だと EINVAL を返す。旧 `VirglRendererBackend.mapBlob` は、`vshim_resource_map` で mapping を張った後にこれで失敗して nil を返し、資源が mapped のまま残った。以後の map は `res->mapped` のため EINVAL。trace の「毎回 reason=map」と合う。
- 修正（c0d3db2）: `mapBlob` は get_map_info が失敗しても mapping を返す（map_info 0）。キャッシュ種別 0 の mapping はゲストの MAP を従来どおり拒み（ERR_UNSPEC）、走査出力のための host mapping として残す。
- 単体テストは通る（SecantCore と SecantVirgl の対象 198 件、全体 2442 件）。ただし実機での確認は run28 の前の binary でしか無い。修正後の起動はまだ行っていない。

### 次の一手
- 修正後の起動（run29）で、BLOB_SCANOUT が `source=host-map` の成功行になり、画面が変わるかを見る。起動の回数は依頼で 1 回と決まっていたため、未実施。
- 中身の確認は画像検査の sub-agent に頼む。

### 段階 E3i（run29 の停止の調査、run30）
- run29 のログ: RESOURCE_FLUSH は 09:13:38 頃で途絶えた。SUBMIT_3D と FENCE はサンプル表示（先頭 200 件と 1000 件ごと）なので、そこで止まった証拠にはならない。終了時の集計では fence は作成と完了が釣り合う。
- 原因候補（コードから）: VirtioPCI の apply（線の上げ下げ）がロック外で実行されていた。GPU スレッドの used ring 通知と vCPU の ISR 読み出しが競合すると、下げが後から届いて線が低いまま残り、以後の割り込みが届かない。修正（0cb8a40、テスト 1b126cc）は apply をロック内に移した。
- BLOB_SCANOUT のフレームは FNV-1a（64 行ごと）で変化を記録する（3ebc244）。
- run30（修正後）: 6 分まで flush が毎分続いた（1723 件）。2〜4 分はフレームのサンプル行がほぼ変わらない（changed 6）。run29 の停止が修正で直ったかは、2〜4 分の静止の原因が分かるまで未確定。
- Neptune の共有 blob は、テクスチャ自身の割り当てを export している（npt_shared.c:83-168、118）。UTM も SET_SCANOUT_BLOB 時に一度だけ MTLTexture を作り、flush ごとの同期呼び出しは無い（virglrenderer.c:1534-1613）。Secant の flush ごとの複写で、追加の sync は要らないと見る。
- 詳細は win-e0/README.txt の段階 E3i。

## E3 フェンスの受信（描画器の記述子で GPU スレッドを起こす、2026-11-30）

### 決め
- 起こし方は、Neptune（render server）の文脈の fence pipe（`virgl_renderer_context_get_poll_fd`）を GPU スレッドが poll で待つ方式。ASYNC_FENCE_CB は採らない: vrend の threaded sync は macOS の eventfd が無いため効かず、proxy に sync thread を文脈ごとに増やすことになる。
- THREAD_SYNC を init フラグに足した（0x9202）。vrend には効かない（`has_eventfd()` の判定）。
- `GPU3DBackend.fenceDescriptor(context:)` を追加。記述子が無いフェンス（vrend、全体）は 1 ms の投票、記述子ありの安全網は 50 ms。`SECANT_GPU3D_POLL_US` を明示したときは従来の投票。

### 結果
- 既定の起動の present 2,563、tris 1,687、fill 74.5、フェンス中央値 256 µs（投票 1000 µs は 765、737、74.5、1,019 µs）。アイドルの CPU は投票の場合と同程度。
- 詳細と CPU は vmm_research/notes/gpu-3d-e3-fence-wake.md。

### 未解決
- 取り逃し（安全網での完了）が 1 回ログに出た。回数と原因は未確認。

## P3 段階 1: Venus（ホストの Vulkan、2026-12-02）

### 決め
- Vulkan の実装は KosmicKrisp（Mesa、Vulkan on Metal）。revision は UTM の `patches/sources` の pin に合わせた（gitlab の osy/mesa `eed3e1d9`）。Vulkan-Loader も UTM の pin（github の osy/Vulkan-Loader `6df86907`）。MoltenVK は作らない（KosmicKrisp が作れる前提）。
- virglrenderer は dd0652b1（既存の pin と同じ）を `-Dvenus=true` で作る。render server は process のまま。
- `scripts/build-gpu-deps.sh` に `GPU_VENUS`（既定 1）を足した。Vulkan-Loader、Mesa（host の mesa-clc は Homebrew の LLVM）、virglrenderer の venus の段を、既存の段の後ろに置く。`GPU_VENUS=0` は従来の Neptune だけの prefix。Venus の段は `vulkan-loader`・`mesa-kosmickrisp`・`virglrenderer-venus` の別の stamp を使うので、既存の stamp と混ざらない。
- 実行時: prefix に `share/vulkan/icd.d/kosmickrisp_mesa_icd.json` があるときだけ Venus の flag（VENUS = 1 << 6）を init に足す。ICD の絶対パスを `VK_DRIVER_FILES` と `VK_ICD_FILENAMES` に入れる（render server は子プロセスなので同じ環境を受け取る）。
- capset は `[1, 2, 4, 7]` を問い合わせる。4 は renderer が Venus を持たないとサイズ 0 になり、既存の `selectCapsets` が落とす。
- 失敗時: Venus 付きの init が失敗したら 1 行（stderr）を出して、Venus 無しで開き直す。virglrenderer は init の失敗のあとに cleanup を行う（virglrenderer.c の fail:）ので、開き直しは同じプロセスでできる。
- D3D（Neptune・DXMT）の経路は変えていない。VREND_USE_GBM_LAYOUT は GBM の無い macOS では効かない（vrend_renderer.c:7698-7714）。

### 変更（コミット）
- テスト（先に書いた）: 50b2314（initFlags に VENUS を足す形、capset の順 1, 2, 4, 7、selectCapsets で 4 を残す）、ca47f54（KosmicKrisp の ICD で Venus 対応の prefix を判定する）。
- 実装: 9ce03c0（`initFlags(nativeShareTexture:venus:)`、`capsetQueryIDs`、`isVenusCapable(prefix:)`、開き直し、vshim の VK 環境変数）。
- 統合テスト: b57e0da（Venus の prefix でだけ動く。capset 4 の最大版と大きさ、Venus 文脈の作成と破棄）。
- スクリプト: 7eb9465（`GPU_VENUS` と Venus の段。構文チェックだけ済み、実行はしていない）。

### 結果と未確認（重要）
- **KosmicKrisp は未ビルド。** 理由は 2 つ。
  1. ディスク: 作業の開始時 14.3 GiB、30 分後 13.5 GiB（`/System/Volumes/Data`）。下限の 12 GiB まで 1.5 GiB しかなく、Mesa の source（shallow）と host・target の build 木は数 GiB になる。別の作業（benchmark の VM）が書き込み中だったので、止めた。
  2. Python の `mako`（Mesa の必須）が入っていない（Framework の Python と Homebrew の Python の両方）。入れるには pip の取得が要る（今回の許可の外）。
- そのため、Venus の実行時の確認（capset 4 の大きさ、Venus 文脈の作成）はまだできていない。統合テストの 2 件は prefix-p3 に ICD が無いので skip になる（テストは落ちない）。
- prefix-p3 は変更なし（166 MiB、170,300 KiB）。`prefix` とその stamp には触れていない。ビルド時間は測っていない（ビルドをしていない）。
- 未確認の点: UTM の pin の Mesa（osy の fork）を shallow fetch で取れるか。ICD manifest のファイル名（`kosmickrisp_mesa_icd.*.json`）と `library_path`。`render_server` の rpath（`@loader_path/../lib`）で libvulkan が解決するか。Venus の init が失敗したときの開き直しが実際に動くか。Mesa の rust（KosmicKrisp）に bindgen が要るかどうか。

### 次の一手
- ディスクを 12 GiB より十分に上へ戻す（benchmark の終了後、または不要な画像・ログの削除）。
- mako・pyyaml・ply を用意する（pip の取得を許可するか、既存の Python の site-packages にあるものを使う）。
- `GPU_PREFIX=…/prefix-p3 GPU_STAMPS=…/stamps-p3 scripts/build-gpu-deps.sh` で Venus の段を作る。作ったら `swift test --filter VirglRendererIntegrationTests` で Venus の 2 件が skip から通るかを確かめる。
- 旧 prefix（`prefix`）は `GPU_VENUS=0` 付きでしか再実行しない。既定のままだと Venus の段が走る。

## P3 段階 4: npt_event_arm の記述子の作り直し（調査のみ、2026-12-02）

### 決め
- 作業の対象は、プロファイルの候補 2（`npt_event_arm` が腕ごとに fd を dup・pipe・close する分）。ビルドの新しい prefix（`prefix-p4`）と統合テストは、修正の案が安全だと分かってから作る。今回は案を検証するところまでで止めた。
- 他の作業者が触っている `Sources/SecantCore`・`Sources/SecantDisplay`・`Sources/secant` と、`prefix` には触れていない。VM は起動していない。

### 事実（読んだコードと計測）
- Darwin の経路では `event_fd_dup_wait_fd` が `dxmt_event_dup_fd` を呼ぶ（`npt_event.c`）。`npt_event_arm` は腕ごとにこれを 1 回呼ぶ。
- 直接の計測（`prefix/lib/libdxmt-native.dylib` を dlopen し、`dxmt_event_create` の後に `dxmt_event_dup_fd` を 3 回呼んだ）: 呼ぶたびに新しい FIFO（`S_IFIFO`、`O_NONBLOCK` 設定済み、読むと EAGAIN）が 1 本ずつ増えた（fd 6, 7, 8）。つまり dup の 1 回が pipe の 1 本の作成に当たる。
- 腕の fd は `npt_queue_free_sync` で閉じられる（つまり開いたままの fd の数は増え続けない）。`fd 数が増えないこと` を確かめるだけのテストは、旧コードでも通ってしまう。作成の回数を数える仕組みが要る。
- 1 フレームの proxy（`event_proxy_create_locked`）は、トークンごとに 1 つ作られて 1 回だけ使われる（単発）。したがって proxy ごとの fd のキャッシュでは、フレームごとの pipe の作成は減らない。

### 棄却した案
- 「リングごとに pipe を 1 本作って使い回す」案は、正しさが崩れるので採らない。proxy の経路は、フェンスごとに別々の完了の合図を待つ（値の検査が無い）。同じ pipe を共有すると、先のフェンスの合図を後のフェンスの待ちが消費（`npt_queue_drain_wakeups` は全部読む）し、後のフェンスが timeout の 3 s まで待たされる。
- proxy の free-list（完了後に事象ハンドルを再利用する案）も採らない。DXMT の埋め込み API に `reset` が無く（`dxn_embedder.h` 相当の ABI に `event_create`・`event_close`・`event_dup_fd` だけ）、手動リセットの事象を再利用すると、新しい dup が最初から読める状態になり、フェンスが早すぎて完了するおそれがある。

### 結果と未確認
- 今回の変更（コミット）は無し。`scripts/build-gpu-deps.sh` にパッチの仕組みは足していない（当てるパッチが無いため）。`prefix-p4` は作っていない。
- コマンドバッファの commit の計数（候補 1 の前提）: Neptune 側（`vmm_research/external/gpu-deps/src/virglrenderer/src/neptune`）には Metal の command buffer の commit は無い。送信は DXMT 側（`libdxmt-native.dylib` とその中の command queue）で行われるので、計数はそこで入れる必要がある。DXMT のソースは `src/dxmt` にあるが、`dxmt_event_dup_fd` の定義は見つからなかった（バイナリのみの可能性）。
- 未確認: DXMT の `dxmt_event_dup_fd` が、同じ事象に対して登録した pipe 全部へ SetEvent で書くか。`dxmt_event_close` が pipe を閉じるか。

### 次の一手
- DXMT 側の変更（dup_fd のキャッシュ、または事象のリセット API を directx-native ABI に足す）を、DXMT の所有者と一緒に決める。wrapper 側だけでは、この降りかかる作成を安全に減らせない。
- その前に、DXMT の `dxmt_event_dup_fd` と SetEvent の対応を逆アセンブルか DXMT のソースで確かめる（上の未確認の 2 点）。
- 上の案が決まったら、Swift の統合テストは ARM_EVENT_FENCE の命令を直接組み立てて（`npt_cmd_arm_event_fence`）、dup の作成回数を計数する形にする。旧コードでは回数が N になり、Red になる。

### P3 追記: prefix-p4 での試行（2026-12-02）
- 新しい prefix は `vmm_research/external/gpu-deps/prefix-p4`（prefix を APFS 複製し、stamps-p4 を作り直した。170 MiB）。
- **Mesa（KosmicKrisp）は未完了。** この Mesa の revision（eed3e1d9）は host・target とも CLC（precomp-compiler の既定の経路）を使い、CLC は LLVM と SPIRV-LLVM Translator（`LLVMSPIRVLib`）を要る。Translator は Homebrew に式はあるが入っていない。入れるには bottle か源の取得が要り、今回の許可の外。そのため Venus の段（Vulkan-Loader は成功、Mesa と virglrenderer-venus は未実施）は止まっている。
- venv: `vmm_research/external/gpu-deps/venv` に mako・pyyaml・ply・packaging（PyPI、build 専用）。system の Python は触っていない。
- 発見（prefix をコピーすると壊れる）: コピーした prefix で統合テストが 14 件失敗した（`initFailure(rc: -1)`、EGL が `EGL_KHR_surfaceless_context` を見つけられない）。原因は、コピー元の `libepoxy`・`libdxmt-native`・`libvirglrenderer` が古い prefix の絶対パスを install name に持ち、プロセスに 2 つ目の `libGLESv2` が入ったこと（DYLD_PRINT_LIBRARIES と objc の警告で確認）。libepoxy・DXMT・virglrenderer を prefix-p4 で作り直すと、絶対パスの参照は 0 件になり、35 件すべて通った。
- 結果: `SECANT_TEST_GPU_DEPS=…/prefix-p4 swift test --filter 'SecantVirgl|GPUFenceWake'` は 35 件通過（Venus の 2 件は ICD が無いので skip）。既定の prefix でも 35 件通過。
- capset（`secant --probe-gpu`、VM は起動しない）: 1（308 B）、2（1408 B）、7（60 B）。capset 4 は出ない（virglrenderer が Venus 無しで作られているため。サイズ 0 は `selectCapsets` で落とされる）。
- 次の一手: Translator を入れる許可（bottle か源）が出れば、Mesa の段を再実行する。その後 `GPU_PREFIX=…/prefix-p4 GPU_STAMPS=…/stamps-p4 scripts/build-gpu-deps.sh` を Venus 有効で走らせ、ICD と capset 4 を確かめる。

### P3 Venus の prefix-p5（2026-12-02）
- prefix-p5（prefix の APFS 複製、stamps-p5）に Venus を入れた。Mesa（KosmicKrisp）を完走し、Vulkan-Loader・KosmicKrisp・venus 付きの virglrenderer が入った。
- Mesa の build 時の道具は Homebrew の LLVM 23.1.6 と spirv-llvm-translator 23.1.4 だけ（ユーザー承認）。host の mesa_clc・kk_clc は target の後で prefix から消した。prefix に `/opt/homebrew` の参照は無い（otool・grep で確認）。
- 旧 prefix の参照（libepoxy・libdxmt-native・libvirglrenderer）は、それぞれを prefix-p5 で作り直して解消した。`grep` で `gpu-deps/prefix/` の参照は 0 件。
- 相対化: shim は `RENDER_SERVER_EXEC_PATH` を prefix の render server に上書きする（virglrenderer の proxy_server.c:117 が実行時にこれを読む）。ICD の絶対パスも実行時に入れる。
- スクリプトの修正: libvirglrenderer の rpath は実体（`libvirglrenderer.1.dylib`）に付ける。symlink を対象にすると付かず、`libvulkan.1.dylib` が読めなかった。
- 結果（secant --probe-gpu、VM は起動しない）: capset 1（max 1、308 B）、2（max 2、1408 B）、4（max 0、160 B、先頭 wire version 1）、7（max 0、60 B）。capset 4 が出た。
- テスト: `SECANT_TEST_GPU_DEPS=…/prefix-p5 swift test --filter 'SecantVirgl|GPUFenceWake'` は 35 件通過（Venus の 2 件も実行されて通る）。既定の prefix では 35 件通過（Venus の 2 件は ICD が無いので skip）。
- Venus の capset 4 の max version は 0 が正しい。テストの期待値を直した（大きさ > 0、先頭 wire version 1）。
- 未確認: 移動した prefix（コピー先）での Venus の起動。render server の path の上書きは読んだ上で入れたが、コピー先の試験は、コピーの libepoxy が元の prefix を向くため別の理由で失敗するので書いていない。
- 所要（prefix-p5）: Vulkan-Loader 15 s、Mesa（host + target）65 s、virglrenderer（venus）12 s、libepoxy 3 s、DXMT 24 s。prefix-p5 は 191,116 KiB（約 187 MiB）。

### P3 再配置（install name と rpath の相対化、2026-12-02）
- `scripts/build-gpu-deps.sh` の `fixup_install_names` を全 Mach-O（lib/*.dylib・libexec・bin）に広げた。dylib の id は `@rpath/<名前>`、prefix 内の依存は `@rpath/<名前>`、LC_RPATH は lib/ が `@loader_path`、libexec/ と bin/ が `@loader_path/../lib`。変更したファイルは ad hoc で署名し直す。各段階の終わりでも呼ぶので、一部だけ作り直した場合も直る。
- `scripts/make-app.sh` は Venus の部品（libvulkan.1.dylib・libvulkan.dylib・libvulkan_kosmickrisp.dylib・ICD の json）を複製する。複製後に検証し、バンドルの gpu-deps が `/Users/` や `/opt/homebrew` を load 参照（install name・依存・LC_RPATH）に持つ、または `@rpath` 依存が lib/ に無い場合は失敗する。
- 既存の prefix には、ビルドし直さず fixup だけを当てた（全段の stamp は有効のまま）。結果、prefix の Mach-O に load 参照の `/Users/` は無い。例外は静的ライブラリ（lib/*.a、ビルド時のみ）の内部のオブジェクト名と、pkgconfig・cmake の数ファイル（バンドルには入らない）だけ。
- 残り（読み込みには影響しない）: virglrenderer の render server の既定パスと、libvulkan_kosmickrisp・libdxmt の中の debug 用の文字列。render server の実行パスは vshim が `RENDER_SERVER_EXEC_PATH` で上書きする。
- 相対化の確認: prefix の複製（reloc-prefix）を `SECANT_TEST_GPU_DEPS` に指定した `SecantVirgl` の 25 件が通る。`swift test` の子プロセスでは `DYLD_PRINT_LIBRARIES` が出力に現れなかったため、`vshim_open` を呼ぶ試験用の小さなプログラム（scratchpad）で見た。gpu-deps の dylib（libEGL・libGLESv2・libvirglrenderer・libepoxy・libvulkan）は全て複製の側から読まれ、元の prefix からは読まれなかった。
