# V3 結果: 自作 VMM で edk2（UEFI）が起動し、EFI 経由で Linux が立ち上がった（第 2 判断点の材料）

## 目的 / 仮説

既製の edk2 ArmVirtQemu（Alpine `aavmf-0.0.202605-r0`）を自作 VMM で起動する。仕組みは `v3-design.md` のとおり（フラッシュ 2 bank・CFI・PL031・DTB を RAM 先頭に置く・PC=0）。UEFI の画面まで進み、変数が残り、virtio-blk 上の ESP から Linux を EFI スタブで起動できるかを確かめる。

## 環境

- ホスト: Apple Silicon Mac、macOS 26.6.2、Xcode 26.5、Swift 6.3.2
- ファームウェア: `external/aavmf-0.0.202605/`。Alpine の公式ミラーから取得した `aavmf-0.0.202605-r0.apk`（2,329,691 バイト）で、SHA-256 は以下のとおり。
  - apk: `1b02ca32f3b5b5bc51da39ce2308b5ff6c1d5a79e646215437fc25d8d157a805`
  - `QEMU_EFI.fd`（3 MiB）: `2c2a77fc…4e31`
  - `QEMU_VARS.fd`（768 KiB）: `8b634c1e…130a`
- ゲスト: Alpine 3.24.4 netboot の `vmlinuz-virt`（EFI zboot の PE）と `initramfs-virt`

## 手順

1. ESP を作る。
   - macOS で `hdiutil create -srcfolder <dir> -fs "MS-DOS FAT32" -layout GPTSPUD -size 128m -format UDTO` を実行し、GPT + FAT32 のイメージを作る。
   - 中に置くもの:
     - `EFI/BOOT/BOOTAA64.EFI`（`tools/vmm/efi/chain.efi`）
     - `EFI/BOOT/kernel.efi`（`vmlinuz-virt`）
     - `initramfs-virt`
2. `tools/vmm/efi/build-chain.sh` でチェーンローダを作る。必要なのは Apple clang と rust-lld（COFF リンカ）。
3. `tools/vmm/run-firmware.sh <vars.fd> --disk <esp.img>` で起動する。`vars.fd` が無ければ、0xFF で埋めた 768 KiB のファイルを作る。

チェーンローダについて: このファームウェアのビルドには **UEFI Shell が入っていない**（FV の中にあるのは BootManagerMenuApp と UiApp だけ）。設計で想定していた「Shell から `initrd=` を付けてカーネルを起動する」ができないので、統合担当（DeepSeek）が 283 行のテスト用ローダを C で書いた。ローダは `\EFI\BOOT\kernel.efi` を `initrd=\initramfs-virt console=ttyAMA0 rdinit=/bin/sh` の引数付きで `LoadImage` / `StartImage` する。

## 結果

| 検証 | 結果 |
| :--- | :--- |
| UEFI の画面 | 成功。PL011 に BdsDxe の出力と Boot Manager のメニュー（"Please select boot device"）が出た |
| 変数の永続化 | 成功。初回は消去 2 回と書き込み 532,096 バイト（ファームウェアが変数領域を整形）、2 回目は書き込み 512 バイトだけで消去は無い |
| BDS による自動起動（カーネルを直接） | 想定どおり失敗。コマンドラインが空で initramfs が載らず、`VFS: Unable to mount root fs` で panic する |
| チェーンローダ経由の Linux 起動 | 成功。BDS が `Boot0002 "UEFI Misc Device"`（virtio-blk）を自動起動し、Linux が `Run /bin/sh` まで進んで `echo INTERSECT-V3-OK` が返った。Claude 側でも新しい変数ファイルから再現した |
| RTC | PL031 経由の EFI `GetTime` が動いた（`rtc-efi: setting system clock to 2026-11-17T04:57:05 UTC`） |
| SYSTEM_RESET | EFI アプリから `ResetSystem` を呼ぶと、PSCI SYSTEM_RESET を受けて VMM が終了コード 0 で終わる |
| 想定外の MMIO / CFI コマンド | 0 件 |
| ユニットテスト | 160 件すべて成功 |

| 項目 | 値 |
| :--- | :--- |
| V3 の追加コード | CFIFlash・PL031・DeviceTree の変更とそれぞれのテスト、main.swift +440 行（合計 1,683 行） |
| 委託 | GLM 5.3 に調査 4 回（初回はコンテキスト上限、続く 3 本は 503 の後に再試行して成功）。DeepSeek V4.1 Flash に 3 部品を並列で、統合を 1 回。差し戻しは 0 回 |
| exit の内訳（約 50 秒、UEFI から Linux のシェルまで） | データアボート 329,498 / HVC 9 / システムレジスタ 2 |

### 分かったこと

- edk2 側の要件は GLM の調査どおりだった。DTB を RAM 先頭に置く、レジスタは見ない、fw_cfg は無くてよい、変数領域は 0xFF のままでもファームウェアが整形する、virtio-blk はポーリングで動く。
- Linux には UEFI が DT を渡す（ACPI は無い）。PCI の BAR はファームウェアが割り当て、Linux はそれを引き継ぐ。
- データアボートは V2 の約 8 倍。UEFI の段階での変数フラッシュの読み出し（全アクセスを捕まえている）と PL011 が多いと見ているが、アドレス別の内訳はまだ取っていない。

## 結論

- 仮説は採用。V3 の到達目標（UEFI 起動）を満たした。Shell の代わりに Boot Manager の画面とチェーンローダを使っている。
- **第 2 判断点**: Windows 11 ARM の Setup の最初の画面（V4）までに足りないものは次のとおり。
  1. **ACPI テーブル**（Windows は DT を読まない）。edk2 は fw_cfg の `etc/table-loader` から ACPI を入れるので、fw_cfg（MMIO、DMA 付き）と ACPI テーブルの生成（MADT、GTDT、FADT、DSDT、MCFG、SPCR など）が要る。V3 で一番大きい追加になる
  2. **画面**: ramfb（これも fw_cfg 経由）か virtio-gpu。Setup は画面が無いと進めない
  3. **入力**: XHCI と USB キーボード・タブレット。USB スタックの模倣が要る
  4. **ディスク**: NVMe（Windows は標準で持っている）。virtio-blk は viostor が要る
  5. **TPM**: swtpm とつなぐか `BypassTPMCheck`
  6. **MSI / MSI-X**: Windows は INTx でも動くが、NVMe や XHCI は MSI-X が前提になりやすい
- 見立て: 1〜4 だけでも V1〜V3 を合わせたより大きく、とくに XHCI と ACPI は重い。V1〜V3 は委託の差し戻しがほぼ無く進んだので、続けることはできる。ただ本線（QEMU）と並べる価値をどこに置くかを決めてから進めたい。

### 起動時間とデータアボートの内訳（2026-11-17 追加計測）

| 計測 | 値 |
| :--- | :--- |
| VMM 開始 → BDS がブート項目を読み込む | 5.32 秒 / 6.09 秒（2 回。edk2 の既定の待ち時間 `PcdPlatformBootTimeOut` = 3 秒を含む） |
| VMM 開始 → Linux の `Run /bin/sh` | 5.59 秒 / 6.36 秒 |
| 25 秒間のデータアボート | 95,918 回。宛先は 65,845 か所 |

- 上位は PL011 の FR 読み（14,006）と DR 書き（13,555）。
- 宛先が 6.6 万か所に散っているのは、変数フラッシュ（bank 1）を 4 バイトずつ順に読んでいるためと見ている。768 KiB ÷ 4 ≒ 19.7 万で、読み出しは数回に分かれている。
- 読み取りモードの bank 1 を RAM として写せば、この分のデータアボートは消える見込み。

## 次の一手 / 未検証事項

- 変数フラッシュを読み取りモードのとき RAM として写し、データアボートを減らす（性能の宿題）
- UEFI Shell を含むビルド（自前で edk2 をビルドする等）を使うかどうか
- `--disk-readonly`（V2 からの持ち越し）
