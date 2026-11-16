# V2 結果: PCIe + virtio-blk でディスクを読み書きできた

## 目的 / 仮説

`v2-design.md` の構成（ECAM ホストブリッジ、modern virtio-pci、virtio-blk、INTx）で、Linux がディスクを `/dev/vda` として読み書きできる。検証: 64 MiB の乱数ファイルの md5 がゲストとホストで一致すること、ゲストからの書き込みがホストのファイルに残ること。

## 環境

- ホスト: Apple Silicon Mac、macOS 26.6.2、Xcode 26.5、Swift 6.3.2
- ゲスト: Alpine 3.24.4 netboot（Linux 6.18.60）。`virtio_blk` は initramfs のモジュール、`pci-host-ecam-generic` と `virtio_pci` はカーネル組み込み
- コード: `vmm_research/tools/vmm`（2026-11-17 時点）

## 手順

```sh
cd vmm_research/tools/vmm
head -c 67108864 /dev/urandom > disk.img && md5 -q disk.img
swift build && codesign -s - -f --entitlements vmm.entitlements .build/debug/vmm
./run.sh --disk disk.img --trace-mmio-stats
```

ゲスト側（`rdinit=/bin/sh` の initramfs は busybox のアプレットが入っておらず、`/dev` も `console` だけなので、すべて `busybox` 経由で行い、デバイスノードは手で作る）:

```sh
B=busybox; $B mount -t proc proc /proc; $B mount -t sysfs sysfs /sys; modprobe virtio_blk
D=$($B cat /sys/block/vda/dev); $B mknod /dev/vda b ${D%:*} ${D#*:}
$B md5sum /dev/vda
printf INTERSECT-WRITE-OK | $B dd of=/dev/vda bs=512 count=1 conv=sync,notrunc; $B sync
echo 3 > /proc/sys/vm/drop_caches; $B dd if=/dev/vda bs=16 count=1
```

## 結果

- **成功**。
  - PCI の列挙: `[1af4:1100]` のホストブリッジと `[1af4:1042]` の virtio-blk が見え、BAR 0 が `0x10000000-0x10003fff` に割り当てられた。
  - INTx: `/proc/interrupts` に `GICv3 36 Level virtio0` が出た（スロット 1・ピン A → SPI 4）。
  - ディスク: `[vda] 131072 512-byte logical blocks (64.0 MiB)`。
- **md5 が一致**した。ゲストで読んだ `/dev/vda` とホストのファイルは、どちらも `e2e33ed15ba503dadd6f180e9b73d965`。
- **書き込みが届いた**。ゲストで書いてページキャッシュを捨ててから読み戻すと `INTERSECT-WRITE-` が返り、VM 停止後のホストのファイルの先頭も `INTERSECT-WRITE-OK` になっていた。

| 項目 | 値 |
| :--- | :--- |
| コード量（V2 で追加・変更） | GuestMemory 90、PCI 492、VirtQueue 212、VirtioPCI 544、VirtioBlock 318、main.swift 1,302（V1 は 1,061）。テスト 2,255 行 |
| ユニットテスト | 108 件すべて成功 |
| 委託 | DeepSeek V4.1 Flash に 5 部品を並列委託し、差し戻しは 1 回 |
| exit の内訳（約 50 秒） | データアボート 40,494 / HVC 7 / システムレジスタ 2 / VTIMER 0 / WFI 0 |

差し戻しの中身: virtio-pci の担当が途中で詰まり、コンパイルできないまま終わった。テストのうち 2 件は virtio の仕様と食い違っていたので、次の 2 点をはっきり書いて再委託し、1 回で直った。

- `queue_size` はドライバが書き換えられる（仕様 4.1.4.3。Linux も書き込む）
- 範囲外の `queue_select` は丸めずに保持し、`queue_size` を 0 と読ませる

### WFI とアイドル時の CPU 使用率（V1 からの宿題）

**結論: HVF が WFI をカーネル内で処理していて、アイドル中の vCPU はホスト上で実際に止まっている。UART をポーリングしているという仮説は棄却。**

- WFI/WFE の exit は 0 回のままだった。
- それでもシェルで待っている間、ホストの CPU 使用率は 0.1% だった。
- データアボートの回数は待ち時間を延ばしても変わらなかった（起動から 6〜50 秒のどの時点でも同じ値）。
- アクセスの上位は PL011 の FR（`0x9000018`）の読みと DR（`0x9000000`）の書きで、起動時の出力に集中している。V1 の「3 万回」も同じ理由。

## 結論

- 仮説は採用。自作 VMM で PCIe と virtio-blk が動き、ディスクを読み書きできた。
- Windows に必要な PCI の土台ができた。V3 で載せる NVMe や XHCI はこの上に足せる。

## 次の一手 / 未検証事項

- `--disk-readonly` を実際に起動して確かめていない。`VIRTIO_BLK_F_RO` の提示と、書き込みが IOERR になることはユニットテストでしか見ていない。
- 読み出しの速さを測っていない。I/O は vCPU スレッド上で同期的に処理している。
- V3 の候補: edk2（UEFI）を起動して PCI の列挙をファームウェアに任せる。MSI を使うための、HVF の MSI 領域の調査。
