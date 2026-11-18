# progress 索引

- [gui-app.md](gui-app.md) — GUI アプリ G1（VM の一覧・作成・削除・起動・停止・スナップショット、qemu だけ起動可）。SwiftPM の 3 target（IntersectRuntime / IntersectAppModel / IntersectApp）と固定のインターフェース、Swift 6 の並行性の規則、--render-previews での見た目の確認、並列の分け方
- [vdagent-clipboard.md](vdagent-clipboard.md) — VD_AGENT のホスト側（IntersectAgent。チャンクの組み立てとクリップボードの状態機械）
- [research-windows-clipboard.md](research-windows-clipboard.md) — 調査: Windows のクリップボード（Phase A は qemu-vdagent + Cocoa、その先は VD_AGENT のホスト側を自前で）
- [research-windows-network.md](research-windows-network.md) — 調査: Windows ゲストのネットワーク（QEMU は slirp + virtio-net、自作 VMM は USB CDC-NCM + libslirp → virtio-net）
- [research-windows-shared-folder.md](research-windows-shared-folder.md) — 調査: Windows ゲストの共有フォルダ（Phase A は macOS のファイル共有の SMB、自作 VMM では内蔵 virtio-fs）
- [cli-start.md](cli-start.md) — `intersect start`（QEMU で Windows VM を前面で動かす。Ctrl-C で電源ボタン、2 回目で強制停止）
- [qemu-process-controller.md](qemu-process-controller.md) — QEMU の子プロセス制御（swtpm → qemu → QMP、ロック、停止の手順）
- [research-x86-windows.md](research-x86-windows.md) — 調査: Rosetta 縮小後の x86 Windows（Prism・TCG・FEX・TSO）
- [research-x86-games.md](research-x86-games.md) — 調査: Rosetta 縮小後の x86 Windows ゲーム（ARM64 Wine + FEX、途中まで）
- [qemu-backend.md](qemu-backend.md) — QEMU バックエンド: 起動計画の組み立て・バンドル準備・QMP クライアント
- [research-qemu-windows-arm.md](research-qemu-windows-arm.md) — 調査: QEMU で Windows 11 ARM を動かす構成（GLM）
- [windows-backend-decision.md](windows-backend-decision.md) — 決定: Windows ゲストは QEMU（HVF）、Linux は VZ
- [research-windows-arm-guest.md](research-windows-arm-guest.md) — 調査: VZ 上の Windows 11 ARM（VirtIO・SPICE・TPM）
- [vz-configuration.md](vz-configuration.md) — VMBundle から VZ 構成を組み立てる IntersectVZ
- [cli.md](cli.md) — intersect コマンドの仕様（list / create / show / delete）
- [vm-snapshots.md](vm-snapshots.md) — APFS クローンによるスナップショットの作成・一覧・復元・削除
- [vm-store.md](vm-store.md) — VM バンドル（.intersectvm）の構成と VMStore の作成・一覧・削除
- [vm-definition-schema.md](vm-definition-schema.md) — VM 定義 JSON スキーマ v1 と検証規則（v2: backend = vz / qemu / intersect）
