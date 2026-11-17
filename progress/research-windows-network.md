# 調査: Windows 11 ARM64 ゲストのネットワーク（QEMU と自作 VMM）

2026-11-17。GLM 5.3（Logfare）の調査報告を元に Claude がまとめた。UNVERIFIED は一次資料で確かめていないもの。

## Decision（案）

- **QEMU（Phase A）**: `-netdev user`（slirp）+ `virtio-net-pci`。ゲストのドライバ netkvm.sys（ARM64 版あり、Red Hat 署名）は、virtio-win の ISO を 2 枚目のドライブとして付け、Setup の「ドライバーの読み込み」で入れる。Setup で入れたドライバはインストール後の OS に残るので、OOBE からネットワークが使える。作業量は数日
- **自作 VMM**:
  1. 第 1 段（Windows 標準のドライバだけで OOBE から使う）: **xHCI（V4d）の上の USB CDC-NCM デバイス** + ホスト側は **libslirp**（BSD-3、プロセス内のユーザー空間 NAT）。Linux の `cdc_ncm` で先に検証できる
  2. 第 2 段（性能）: 既存の virtio-pci + MSI-X の上に **virtio-net**。netkvm は Setup 後にセットアップ補助が入れる
  - **着手の前提**: Windows 11 ARM64 のイメージ（install.wim と boot.wim）に `UsbNcm.sys` / `usbncm.inf` があること。無ければ第 1 段は「インストールメディアに netkvm を入れる」に変わる
  - **確認済み（2026-11-17、ユーザー提供の Windows 11 ARM64 ja-jp ビルド 26300 の ISO を 7-Zip で一覧）**: install.wim には `usbncm.inf` と `usbncmum.inf` が DriverStore に入っている（10.0.26100.9444）。boot.wim（WinPE とセットアップ）には無い。つまりセットアップ中は NCM でネットワークに出られないが、インストール後の OOBE からは使える。boot.wim には USBXHCI・USBSTOR・cdrom・stornvme・hidusb・kbdhid・mouhid がある（V4d の USB CD-ROM と HID、V4c の NVMe でセットアップが動く前提を満たす）
- 見送り: e1000e（ARM64 の標準ドライバにほぼ確実に無い）、RNDIS（廃止に向かっている）、CDC-ECM（Windows に標準ドライバが無い）、netvsc（VMBus が要る）

## ホスト側の選択肢（macOS）

| 方式 | 権限 | ライセンス | 備考 |
| :--- | :--- | :--- | :--- |
| vmnet.framework | `com.apple.vm.networking`（制限付き entitlement）か root | Apple | LAN に直接出る唯一の道。既定にはせず、後で特権ヘルパーとして |
| QEMU の slirp | 不要 | GPL-2（子プロセスとして使う分には問題なし） | Phase A はこれ |
| libslirp | 不要 | BSD-3（UNVERIFIED、採用時にヘッダで確認） | 自作 VMM の第一候補 |
| gvisor-tap-vsock | 不要 | Apache-2.0 | 別プロセスの予備。GPL-2 とは非互換 |

## 確かめること（UNVERIFIED。上から優先）

1. Windows 11 ARM64 の install.wim / boot.wim のドライバストアに `usbncm.inf`、RNDIS（`netrndis*.inf` / `usb8023*.inf`）、e1000 系（`e1g*.inf` / `e1d*.inf`）があるか。ユーザーから ISO を受け取ったら、wimlib か 7-Zip で一覧を取る（ダウンロード・インストールはユーザーの許可を得てから）
2. virtio-win ISO（0.1.285 以降）の ARM64 ディレクトリにどのドライバがあるか（netkvm・viostor・vioscsi・viorng・vioserial・balloon・viofs・viogpudo）。署名が WHQL か attestation か
3. `OOBE\BYPASSNRO` が今のビルド（25H2）で使えるか
4. libslirp のライセンス

## Constraints / Gotchas

- Windows 11 の OOBE はネットワークを求める。BYPASSNRO は 25H2 で使えなくなったという報告がある（UNVERIFIED）
- slirp は ICMP echo を通さない（Windows が「インターネットなし」と出しがち）
- viofs の ARM64 版の有無の食い違いは解消（`research-windows-shared-folder.md`）: 0.1.302 の作成手順に載っている。virtio-win 0.1.302 の ARM64 版には NetKVM・viostor・vioscsi・Balloon・viorng・vioserial・viofs・viogpudo・vioinput・viomem・viosock・pvpanic がある（作成手順と第三者の再配布からの推定。ISO の直接確認は未）。qemupciserial は無い。署名はどれも attestation 署名（WHQL ではない）。ARM64 用のインストーラ（guest tools）はまだ無いので、ドライバは INF から個別に入れる
