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

## E2a の結果（2026-11-30）
- KMD は virtio の初期化を終えた（DRIVER_OK）。そのために VMM の 2 か所を直した: 起動 framebuffer はデコードが切れても割り当てを保つ（99a5be2）、MSI-X のベクターは Enable に関係なく受け付ける（f633a27、QEMU と同じ）。
- viogpu3d は主画面の資源も `RESOURCE_CREATE_3D` で作る。だから 3D の資源に答えられるまで（E3）、`--virtio-gpu-3d` では画面が出ない。
- 調べるときは `SECANT_VIRTIO_TRACE=<slot>` で virtio-pci の手続きが記録できる（virtio-gpu は slot 4）。
