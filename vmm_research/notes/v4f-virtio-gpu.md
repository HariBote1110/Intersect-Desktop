# V4f 結果: virtio-gpu を作り、Windows の viogpudo を動かしたが、画面の更新が止まる

## 目的
ramfb の 1024×768 の上限を越えるため、virtio-gpu（2D）を作り、Windows 11 arm64 に virtio-win の viogpudo を入れて大きな解像度にする。

## 環境
- Secant Engine main（c0490d1〜ae653db）、Windows 11 arm64 26300、4 vCPU、4096 MiB、NVMe、USB 入力
- virtio-win 0.1.302（viogpudo\w11\ARM64）

## 作ったもの（main に取り込み済み）
- `--virtio-gpu [WxH]`: PCI slot 4、class 0x038000、subsystem 0x1100（0x0010 だと edk2 が束縛しない）。
- TRANSFER_TO_HOST_2D は QEMU と同じ意味（offset が矩形の起点、行ごとに stride）。
- ramfb は常に公開し、GPU の走査出力に転送が届いてから撮影と窓を GPU に切り替える（`hasScanoutContent`）。
- virtio-pci に MSI-X（BAR0 32 KiB、0x4000 表、0x5000 PBA）。MSI-X が無いと viogpudo は初期化に失敗し、Windows が IRQL_NOT_LESS_OR_EQUAL で止まった。
- 4 GiB 以上のメモリで virtio の queue アドレスの上位 32 ビットを捨てていた不具合を修正（virtio-blk にも効く）。

## 結果
- edk2: 1920×1080 で描画できる。
- Windows: viogpudo は bugcheck なしで入り、DRIVER_OK まで進み、GPU の走査出力（1024×768）で描かれる。
- ただし、最初の 8〜18 秒のあと、OS からの present が約 60 秒に 1 回（時計の更新と思われる）しか来なくなる。
  - 入力は届いている（停止中に盲目で `shutdown /s /t 0` を打つと 17 秒後に電源が切れた）。
  - 新しい窓が開くと present がまとめて来るが、マウスの移動、文字入力、カレットの点滅では来ない。
  - カーソルの queue は有効化されるが、一度も使われない。

## 棄却した仮説（VMM 側）
| 仮説 | 根拠 |
| --- | --- |
| 割り込みの喪失、キューの滞留 | 全 notify で avail と used が一致し、完了ごとに MSI が出て GIC が受理（H12） |
| fence | Windows の要求は flags=0 のみ（H12） |
| 同期完了（notify の書き込み中に MSI） | 別スレッドで 0/1/16 ms 遅らせても同じ 60 s の周期（H13） |
| NO_INTERRUPT による抑止 | 抑止されたのは edk2 の段階だけ。Windows の段階の完了 246 件はすべて MSI を送った（H13b/c） |
| 記述子の枯渇 | head は 20/22 を再利用、リングは埋まらない（H13c） |
| 入力が届かない | 盲目の shutdown が効いた（H13d） |
| ゲストの spin、IPI の詰まり | 停止中は全 vCPU が WFI で眠り、GIC に保留なし（H12b） |

## 結論
- VMM 側の欠陥は、測った範囲では見つからない。
- Red Hat の課題管理に、Windows 11 などで VirtIO GPU DOD ドライバーを使うと画面が固まるという報告がある（RHEL-114593 ほか）。ドライバー側の既知の問題である可能性が高い（未確認）。
- 当面、Windows は ramfb（1024×768）で使う。`--virtio-gpu` は残すが、既定では付けない。

## 次の一手 / 未検証
- 新しい virtio-win（0.1.302 より後）が出たら試す。
- ramfb で 1024×768 を越えるには、QemuRamfbDxe のモードの一覧を増やした edk2 を作る必要がある（ArmVirtQemu の自前ビルド）。
