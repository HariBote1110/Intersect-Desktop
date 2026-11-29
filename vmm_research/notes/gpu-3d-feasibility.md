# 3D GPU の実現性の下調べ（Windows 11 arm64 でゲームを動かすために）

## 目的 / 仮説
- 目的: ゲームで Parallels を超えるための 3D GPU の道を決める。CPU の天井は QEMU・Parallels と同じ（どれも Hypervisor.framework）なので、差が付くのは GPU。いまの Secant の virtio-gpu は 2D だけで（`Sources/SecantCore/VirtioGPU.swift`、機能ビットなし、0x0100〜0x0107 とカーソルのみ）、Windows は WARP で CPU 描画している。
- 仮説 H1: virtio-win の上流に、Mesa を使った Windows の 3D ドライバー（viogpu3d）がある。
- 仮説 H2: ホスト側は virglrenderer（venus）→ MoltenVK → Metal の経路で、自作 VMM の上でも成り立つ。
- 仮説 H3: Parallels の DirectX→Metal の代わりを自作するのは、数人年の規模になる。

## 環境
- ホスト: Apple M4、macOS 26.6.2
- 調べた日: 2026-11-29。Web と GitHub の API で読んだだけで、何も動かしていない。調べは Haiku 3 体が並行で行い、要所は gh で裏を取った。

## 手順
- GitHub の API（`gh pr view`、`gh api repos/.../git/trees`、`contents`）、GitLab の API、各 README とリリースノートを読んだ。
- 結論を左右する箇所は自分で読み直した: PR #943 の状態、`utmapp/viogpu-wddm` のライセンスとリリース、`utmapp/virglrenderer` の `neptune` ブランチの `src/neptune/npt_library.c`・`npt_renderer.c`・`npt_ring.c`・`npt_shared.c`。

## 結果

### 1. Windows のゲスト側のドライバー（H1 は一部だけ当たり。本命は別にあった）
| 名前 | 場所・状態 | API | arm64 | 備考 |
|---|---|---|---|---|
| viogpu3d（max8rr8） | [virtio-win PR #943](https://github.com/virtio-win/kvm-guest-drivers-windows/pull/943)、**OPEN**（2023-07-18〜、最終更新 2026-11-24、競合あり）。上流には未マージ（`viogpu/` には viogpudo などだけ） | D3D10 UMD（Mesa の d3d10umd）＋ OpenGL（WGL、virgl）。WDDM 1.3 | vcxproj に ARM64 の構成はある。aarch64 で「色の縞とノイズ」の報告（2023-11） | virgl（ホストの OpenGL）が前提。Mesa !24223 は Draft のまま、virglrenderer !1185 はマージ済み（2023-08-03）。**Mesa 26.3 で d3d10umd が削除**され（Phoronix 2026-10-01）、この道は先細り |
| **viogpu-wddm（osy、UTM）** ＝報道で言う「Triton」 | [utmapp/viogpu-wddm](https://github.com/utmapp/viogpu-wddm)、BSD-2-Clause、**v0.6（2026-11-17）**、v0.5 10-29、v0.4 10-15。PR #943 の上の作業 | KMD `viogpu3d` ＋ `neptune_umd.dll`（**D3D12 の UMD**。D3D11 は Windows の D3D11 ランタイム経由、D3D9 は D3D9On12）＋ `vulkan_virtio.dll`（**Venus の Vulkan ICD**） | **x64 と ARM64 の両方**。ARM64X を足すと、x64 エミュレーションのアプリにも D3D と Vulkan が届く | テスト署名のみ（ゲストで testsigning が要る）。PCI 1AF4:1050 の virtio-gpu を使う。UTM v5.0.9 で「DirectX（実験的）」。v0.6 で Quake II RTX（Vulkan）、FORSPOKEN、Unreal の D3D11 の修正。性能の数字は公開されていない |

- 通信は [osy/neptune-protocol](https://github.com/osy/neptune-protocol)（Apache-2.0）。DirectX の MIDL から生成した、DXGI・D3D11・D3D12 の **COM 呼び出しをそのまま直列化する API 転送**。シェーダーは変換せず、DXBC/DXIL のままホストに渡る（推定。ホストの D3D 実装に Create*Shader を転送する作りのため）。
- 他の道: VMware SVGA3D（Fusion 13.5 以降、Windows 11 ARM で DX11、ドライバーは非公開）、qemu-vmvga（作者の自己申告のみ）、Microsoft の GPU-PV（Hyper-V 専用）。どれも Secant に使えない。

### 2. ホスト側の経路と、VMM に要るもの（H2 は venus について支持。DirectX は別の経路）
- **UTM の `neptune` ブランチ**（[utmapp/virglrenderer](https://github.com/utmapp/virglrenderer/tree/neptune)、最終コミット 2026-07-26 と報告）が、Neptune を virtio-gpu の **コンテキスト型**として受ける。
  - `npt_renderer.c`: capset `VIRTGPU_DRM_CAPSET_NEPTUNE` でコンテキストを作り、`ring_idx` 付きの fence を出す。`virgl_renderer_init` の旗は `VIRGL_RENDERER_NEPTUNE (1 << 15)`。
  - `npt_ring.c`: コマンドのリングは **blob リソース**の上にある（venus と同じ形）。
  - `npt_shared.c`: 共有・提示のテクスチャは blob リソースで出す。
  - `npt_library.c`: ホストの D3D 実装は dlopen。**arm64 では DXMT**（`libdxmt-native.dylib`、D3D11→Metal、[3Shain/dxmt](https://github.com/3Shain/dxmt)、LGPL-2.1）。DXMT には D3D12 が無いので **D3D12 は E_FAIL** とコメントにある。**x86_64（Rosetta）では Apple の D3DMetal**（`libd3dmetal-native.dylib`、D3D11 と D3D12。GPTK の一部で、配布の条件は未確認）。Linux では DXVK と vkd3d-proton。
  - venus 側には `vkr_metal_helpers.m`、vrend 側には `vrend_metal.m` がある（Metal 向けの手当て。中身は未読）。
- **libkrun / krunkit** は macOS で venus と virgl を実装済み（rutabaga_gfx 経由）。blob の割り当ては `RESOURCE_MAP_BLOB` → ホストのポインタ → VMM のスレッドで `hv_vm_map(host_ptr, gpa, len)`（`src/libkrun/src/vmm/macos/vstate.rs`）。自作 VMM が真似るにはこれが一番近い。
- Venus の性能の目安（Linux ゲスト、llama.cpp、M2 Max）: プロンプト処理 428 t/s 対ネイティブの Metal 746 t/s（約 57 %）（[llama.cpp #12985](https://github.com/ggml-org/llama.cpp/discussions/12985)）。Red Hat は native の 75〜80 % と書いている。ゲームの数字は macOS ホストでは見つかっていない。

Secant の VMM に要るもの（Linux の `include/uapi/linux/virtio_gpu.h`、virtio v1.3 §5.7、libkrun の実装より）:

| 項目 | 中身 | いまの Secant |
|---|---|---|
| 機能ビット | `VIRGL`(0)、`EDID`(1)、`RESOURCE_UUID`(2)、`RESOURCE_BLOB`(3)、`CONTEXT_INIT`(4)、`BLOB_ALIGNMENT`(5) | なし |
| capset | `GET_CAPSET_INFO`・`GET_CAPSET`。venus と Neptune の capset を virglrenderer から取って返す | なし |
| コンテキスト | `CTX_CREATE`（context_init の capset id 付き）、`CTX_DESTROY`、`CTX_ATTACH/DETACH_RESOURCE`、`SUBMIT_3D` | なし |
| リソース | `RESOURCE_CREATE_BLOB`、`RESOURCE_MAP_BLOB`・`UNMAP_BLOB`（3D の `RESOURCE_CREATE_3D`・`TRANSFER_*_3D` は virgl だけで、Neptune と venus では要らない見込み、推定） | 2D の作成と転送のみ |
| fence | `VIRTIO_GPU_FLAG_FENCE` ＋ `INFO_RING_IDX`。リングごとに順に完了を返す | 完了は同期で返している |
| 共有メモリ | virtio-pci の `VIRTIO_PCI_CAP_SHARED_MEMORY_CFG`、shmid 1（host visible）。BAR の中の窓に、blob の実体を `hv_vm_map` で出し入れする | 起動画面の framebuffer を BAR の場所へ `hv_vm_map`／`hv_vm_unmap` する前例あり（`Sources/SecantMachine/SecantMachineBuild.swift:600`） |
| ページの大きさ | ホストは 16 KiB、Windows は 4 KiB。ずれた割り当ては黙って失敗し、ゲストの読み書きが後で壊れる（QEMU の議論）。`BLOB_ALIGNMENT` で 16 KiB を広告するか、macOS 26 の `hv_vm_config_set_ipa_granule()` で 4 KiB にする | 未対応（granule の設定は無し） |
| ホストのライブラリ | virglrenderer（`neptune` ブランチ、C）を dlopen かリンク。下に DXMT・MoltenVK | なし |

### 3. Parallels のやり方と、自作の規模（H3 は支持）
- Parallels の公式の上限は **DirectX 11.1 と OpenGL 4.3**（[KB 129497](https://kb.parallels.com/en/129497)）。DX12 は記述が食い違い、独立の報道は「Version 27 でも DX12 は動かない」。OpenGL 4.3 は 27（2026-08-25）からの自前ドライバー。仕組みは「DX11 の呼び出しを Metal に変換」とだけ公開されていて、API 転送か命令列かは不明。カーネルのアンチチートは動かない。
- つまり Parallels の天井は DX11。viogpu-wddm ＋ DXMT は同じ DX11 の土俵で、D3DMetal（x86_64 の経路）を使えれば DX12 まで届く可能性がある。
- 自作する場合の部品と規模（行数の一次資料は見つからず、推定）:
  - Windows の WDDM の KMD ＋ D3D11 の UMD: 数人年。署名も要る。
  - ホストの D3D11→Metal: DXMT や DXVK の規模（数万行）。シェーダー変換（DXBC→MSL/AIR）が一番重い。
  - viogpu-wddm と DXMT がこの 2 つをもう解いているので、作り直す理由が無い。

## 結論
- **H1: 一部棄却。** 上流の virtio-win には 3D ドライバーは無い（PR #943 は 3 年 OPEN、d3d10umd は Mesa から削除済み）。ただし、その上に作られた **utmapp/viogpu-wddm（BSD-2、v0.6）が ARM64 で D3D12/D3D11/Vulkan を出す**本命として実在する。
- **H2: 一部支持。** venus（Vulkan）は libkrun が macOS で成り立たせている。DirectX は virgl/venus ではなく、**Neptune のコンテキスト型 → DXMT（arm64）／D3DMetal（x86_64）→ Metal** の経路。どちらも VMM に要るのは同じ土台（context_init、blob、host visible の共有メモリ、ring_idx 付きの fence）。
- **H3: 支持。** 自作は数人年で、勝ち目のある理由が無い。
- **勧める道: 既存の部品を組み合わせる道。** ゲスト側は viogpu-wddm、ホスト側は utmapp/virglrenderer（`neptune`）＋ DXMT ＋ MoltenVK を、Secant の virtio-gpu から呼ぶ。Secant が自作するのは virtio-gpu の 3D の機能（上の表）と、blob の `hv_vm_map` の管理だけ。
- 根拠: (1) Parallels の天井（DX11.1）と同じところまで、ゲスト側とホスト側の両方が公開の部品でそろう。(2) VMM 側の仕事は virtio の範囲に収まり、Secant にはすでに BAR に `hv_vm_map` する前例がある。(3) 同じ部品の上で UTM が先に動かしているので、Secant の欠陥と部品の欠陥を UTM と比べて切り分けられる。
- 注意点（ユーザーの判断が要る）:
  - **外部依存**: Secant は外部依存を無くす方針（libslirp を自作 NAT に替え、edk2 は自前ビルド）。virglrenderer・DXMT・MoltenVK は C/C++/Objective-C のライブラリなので、edk2 と同じく **自前でビルドして同梱する**扱いになる。自作で置き換えるのは非現実的。
  - **DX12**: arm64 の DXMT は D3D11 まで。DX12 は D3DMetal（Apple、x86_64 で Rosetta）だけで、配布の条件の確認が要る。Parallels も DX12 は動かないので、まず DX11 で並ぶのが目標になる。
  - **署名**: ゲストのドライバーはテスト署名で、Windows に testsigning を入れる必要がある。
  - **まだ実験的**: viogpu-wddm は v0.6 で、性能の数字も公開されていない。Parallels を「超える」かは測るまで分からない。

## 最初の小さな実験（順番に。どれもコードの変更は最後の段だけ）
1. **E0: 部品の天井を UTM で測る（Secant は触らない）。** UTM 5.0.9 以降に Windows 11 arm64 を入れ、viogpu-wddm v0.6 の `viogpu3d-arm64x-signed.zip` を testsigning で入れる。D3D11 の簡単なデモ（Microsoft の DirectX-Graphics-Samples の D3D11 の三角形、または軽いベンチマーク）と Vulkan の vkcube を動かし、fps と CPU を測る。WARP（いまの Secant）と、あれば Parallels と比べる。ここで「DX11 のデモが動く」「Parallels と比べてどうか」が分かる。**ディスクの空きが約 20 GiB しかないので、UTM と Windows のイメージの置き場（既存の Secant の raw を UTM に取り込めるか）を先にユーザーと決める。**
2. **E1: ホストのライブラリだけをビルドする。** `utmapp/virglrenderer` の `neptune` ブランチと DXMT を macOS arm64 でビルドし、`vtest`（virglrenderer の、VMM なしで試すソケットのサーバー）で Neptune・venus の capset が取れるかを見る。UTM のビルドの手順（utmapp/UTM の依存のスクリプト）をなぞる。
3. **E2: Secant に capset と共有メモリだけ足す。** 機能ビット（`CONTEXT_INIT`・`RESOURCE_BLOB`・`BLOB_ALIGNMENT`）、`GET_CAPSET_INFO`／`GET_CAPSET`、shmid 1 の共有メモリの capability を出し、viogpu-wddm の KMD が 3D のアダプターとして起動するか（デバイス マネージャーでコード 0、`dxdiag` で D3D の機能レベル）を見る。描画はまだ要らない。
4. **E3: blob と SUBMIT_3D をつなぐ。** `RESOURCE_CREATE_BLOB`・`MAP_BLOB`（16 KiB の境界、または IPA granule 4 KiB）・`CTX_*`・`SUBMIT_3D`・ring_idx の fence を virglrenderer に渡し、E0 と同じ D3D11 のデモを Secant で動かす。E0 の数字と並べる。

## 次の一手 / 未検証事項
- viogpu-wddm の KMD が要る機能ビット・hostmem の大きさ・capset の id（`VIRTGPU_DRM_CAPSET_NEPTUNE` の値）は、ソースを読んで確かめる（E2 の前に）。
- UTM の QEMU 側の変更（utmapp/qemu）に、Neptune のための VMM の手当てがあるか。あれば E2・E3 の仕様になる。
- MTLBuffer／IOSurface の実体を `hv_vm_map` できるか（libkrun の経路の実体が Metal 由来かは未確認）。
- DXMT の性能と、D3DMetal の配布条件。
- 自作で勝つ余地（例えば DXMT の上に自前の最適化）は、E0〜E3 の数字を見てから考える。
