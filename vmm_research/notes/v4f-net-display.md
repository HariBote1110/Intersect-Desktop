# V4f: Windows のネットワーク（USB NCM + libslirp）が通った。画面は 1024×768 まで（作業 H1・H4・H5）

## 目的
デスクトップに着いた Windows 11 arm64（v4f-desktop.md）で、次の 2 つを直す。
- ネットワーク: UsbNcm のコード 10
- 画面: 800×600 に固定されている

## 環境
- VMM: main。0f67311 の `--usb-net` に、下の修正を足したもの。
- ホスト側: Homebrew の libslirp 4.9.7（BSD-3）。glib 2.90.1 も入れた（ユーザーの許可あり）。
- 作業者: Haiku 5.5

## ネットワーク（H4）
- 調べ方: USB の制御転送を、環境変数で一時的に追跡した（コミットしていない）。
- 見つかった誤り（直した順）:
  1. **GET_DESCRIPTOR(STRING 0) が STALL していた**（ea60061 → 64b046f）。
     - LANGID の表は wIndex 0 で返すものなのに、言語の検査を先にしていた。
  2. **データインターフェイスの bInterfaceProtocol が 00h だった**（41b378e → e20070f）。
     - NCM 1.0 の NTB は 01h で、Linux の f_ncm も 01h を使う（記憶による。規格の本文では未確認）。
     - 直すと、Windows が GET_NTB_PARAMETERS と iMACAddress を求めるようになり、バルク転送が流れた。
  3. **libslirp が最初の UDP のフローで SIGSEGV を起こした**（d1c6de0 → 8293288）。
     - 設定の版が 4 だと、libslirp は `register_poll_fd` を NULL の検査なしに呼ぶ。
     - 版を 6 にし、`register_poll_socket` / `unregister_poll_socket` を置いた。ヘッダーで、版 6 の欄であることを確かめた。
- 前の作業（H1、f9f3123 → ad09578）でも 1 つ直していた。受信の知らせが xHCI のロックの中から再入して固まる問題で、知らせを非同期にした。
- Windows での結果（原本の新しいクローン、`--usb-net`）:

| 項目 | 結果 |
| --- | --- |
| 問題のあるデバイス | なし（UsbNcm Host Device は Up） |
| `ipconfig` | 10.0.2.15/24、ゲートウェイ 10.0.2.2、DNS 10.0.2.3（DHCP） |
| `ping 10.0.2.2` | 2/2、<1 ms |
| `nslookup example.com` | 名前が引けた |
| `curl -I http://example.com` | HTTP/1.1 200 OK |

- 気になる点（未調査）:
  - Get-NetAdapter の LinkSpeed が 0 bps と出る。
  - 最初の起動で、タスクバーにネットワークの警告アイコンが出た。
  - ログの `USB CDC-NCM on port N (full speed)` の表示が、実際の速度と合っていない。

## 画面（H5）
- edk2 の設定画面（EFI Firmware Setup → Device Manager → OVMF Platform Configuration → Preferred Resolution）で 1024×768 を選ぶと、Windows が 1024×768 で出た。
- 設定は vars の `PlatformConfig` 変数に入る。中身は 8 バイトで、u32 の幅と高さ（GUID 7235C51C-0C80-4CAB-87AC-3B084A6304B1）。
- 選べる解像度は 640×480・800×600・1024×768 の 3 つだけ。変数を 1920×1080 に書き換えても、800×600 に戻った。ファームウェアの ramfb のドライバーが持つ一覧の上限と読む（UNVERIFIED）。
- PowerShell の Screen.PrimaryScreen は、800×600 と返した（画像の大きさとは食い違う。未調査）。

## 結論
- **Windows のネットワークは、自作の VMM の上で、Windows に最初から入っているドライバーだけで動く。**
- 画面は 1024×768 まで。それより大きくするには、次のどちらかが要る。どちらもダウンロードが要る。
  - edk2 を作り直し、ramfb のモードを足す
  - virtio-gpu と、Windows 側の viogpudo

## 次の一手
- 大きい画面（上の 2 案。ダウンロードの許可が要る）
- 共有フォルダ・クリップボード・性能
