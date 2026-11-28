# Windows の無人インストール

## 決定（2026-11-28、ユーザー）

- **範囲**
  - 答えファイルによる無人インストール。ユーザーが ISO を指定すると、クリックなしでデスクトップまで進む。
  - 初回ログオンで、ドライバーとツールを自動で入れる。
  - ISO の自動入手は今回はしない。
- **アカウント**: 作成画面でユーザー名とパスワード（空でもよい）を入れる。ユーザー名の初期値は Mac のユーザー名。
- **言語・地域・キーボード・エディション**: 作成画面で選ぶ。初期値は Mac の設定に合わせる。

## 設計

- **答えメディア**: 読み取り専用の ISO（`autounattend.xml`、GuestTools、初回ログオンのスクリプト）を `hdiutil makehybrid` で作り、2 台目の USB CD-ROM として付ける。
  - Windows Setup は、リムーバブルメディアのルートにある `autounattend.xml` を windowsPE パスで見つける。
  - USB CD-ROM は Setup で読めることを確認済み（v4f-udf / v4f-install5）。読み書きできるディスクは usbstor のコード 10 の前例があるので使わない。
- **xHCI のポート**: 4 から 8 に増やす。現在はキーボード・タブレット・ISO・NCM で 4 本がすべて埋まっている。
- **パスワード**: vm.json と Keychain には保存しない。
  - インストールを開始するときにだけ答えメディアを VM バンドルに作り、セッションが終わったら消す。
  - 初回ログオンのスクリプトが `C:\Windows\Panther` の答えファイルの写しを消す。
- **エディションと言語**: ISO の `sources/install.wim`（または `.esd`）の XML から、エディション名・番号・言語を読む。
  - 読むときは `hdiutil attach -readonly` を使う。
  - 選べるのは、その ISO にあるものだけにする。
  - 答えファイルでは `/IMAGE/INDEX` で指定する。Windows 11 では表示名で指定すると失敗することがあるため。
- **GuestTools**: virtio-win 0.1.302 から w11/ARM64 の viogpudo・vioser・viofs を取り出し、WinFsp 2.2 の MSI とクリップボードのスクリプトと一緒にする。
  - アプリの Resources に同梱する。
  - ライセンス: virtio-win は BSD-3、WinFsp は GPLv3 と FLOSS の例外。本体の GPL-3.0 と両立する。
  - ゲストの中では `install.cmd` が、何度実行しても同じ結果になるように入れる。

## 段階

| 段階 | 内容 |
| :--- | :--- |
| W1 | Secant: xHCI を 8 ポートにし、答えメディア用の 2 台目の CD-ROM を付ける。アプリから Secant の machine までの経路（helper と CLI を含む）に答えメディアを通す |
| W2 | GuestTools の束を作るスクリプトと、ゲスト用の `install.cmd`。make-app.sh で同梱する |
| W3 | 答えファイルの生成（新しい target `IntersectUnattend`）。言語・キーボード（JIS）・タイムゾーンの対応表も持つ |
| W4 | ISO の中身を調べる処理（WIM の XML からエディションと言語を読む）と、答えメディアの ISO を作る処理 |
| W5 | アプリ: 作成画面に「Windows を自動でインストール」を足す（ISO・エディション・言語・ユーザー名・パスワード）。作成と同時に起動し、終わったら答えメディアを消す |
| W6 | 実機での確認。24H2 以降の新しい Setup で oobeSystem が無視されないか、Microsoft アカウントの画面を飛ばせるか、JIS キーボードが効くかを見て直す |

## W5 の記録

- **完了（W5）**。作りかた: `LibraryModel.createAndInstall`、設定の初期値は `WindowsInstallDefaults`、作成画面の入力状態は `WindowsInstallForm`（どちらも `Sources/IntersectAppModel/WindowsInstall.swift`）。
- 偏差: `IntersectApp` にも `IntersectUnattend` を依存に足した（画面がオプションの型を使うため）。
- 偏差: 答えメディアを作れなかった場合は、作ったばかりの VM を完全に消して戻す。
- 偏差: 作成画面の中身は `ScrollView` で囲まない（ImageRenderer で描けないため）。シートは内容に合わせて伸びる。
- 未確認: `--render-previews` の `create-windows-install` は、ボタンが枠の外に切れ、一部の入力欄が描けない。画面の見た目は W6 の実機確認で見る。

## 未確認（W6 で確かめる）

- 24H2 / 25H2 の新しい Setup（ConX）で、oobeSystem の設定が無視されるという報告がある。
- ARM64 ISO の中のエディション名と番号。
- 空のパスワードの書き方。
- LayeredDriver の値。

## CD の起動でキーを押さずに済ませる（2026-11-29）

- 症状: Windows の ISO を起動すると、BdsDxe が `UEFI Intersect Intersect USB CD-ROM` の起動に失敗し、`Time out` になる。ISO の El Torito イメージ（efisys.bin）の `\EFI\BOOT\BOOTAA64.EFI` は cdboot.efi で、「Press any key to boot from CD or DVD」と表示して EFI_TIMEOUT を返す。
- 決定: edk2 に `patches/0005-BmBoot-prefer-whole-media-filesystem-on-CD.patch` を足す。`BmExpandMediaDevicePath` で、MEDIA_CDROM_DP を持たない SimpleFileSystem（ISO の UDF 木の `\efi\boot\bootaa64.efi`。キー入力なしで Setup に進む）を先に列挙し、El Torito のものを後にする。各グループの中の順序は保つ。FS が 1 つの機器は従来どおり（候補 2 つ以上のときだけ並べ替える）。
- 理由: 起動の失敗は再試行されないため、先頭の候補がキー待ちになると Setup に進めない。
- ビルド: `build-edk2.sh` が `patches/*.patch` を順に当てるので、スクリプトは変えていない。BUILD-INFO の `defines: SECURE_BOOT_ENABLE=TRUE TPM2_ENABLE=TRUE` は維持。イメージは 3,145,728 バイト、sha256 は 677324b1...68e2ec1。
- 検証: パッチは `git apply --check` で元ソースに当たることを確認し、edk2 のビルドは `-Werror` を含めて通った。`swift test` は 2244 テスト、234 スイートが通った。
- 未確認: キーを押さない起動テスト（Setup が最初の画面からキー入力なしで進むか、再起動で最初からやり直すか、BdsDxe のログ）はまだ行っていない。

### 起動テストの結果（2026-11-29、失敗）

- 条件: 0005 を入れた fw.fd（sha256 677324b1...68e2ec1）、新しい vars.fd（0xFF の 786,432 バイト）、tpm-state なし、disk.img は 64 GiB の疎ファイル、answer.iso（ja-JP、index 2、空パスワード）。キー入力は一度も送っていない。
- 結果: 15 分間（02:27〜02:44）、Setup は始まらなかった。再起動による最初からのやり直しは起きていない。毎分の画面は同じ（「Press any key to boot from CD or DVD」→「Press any key to enter the Boot Manager Menu」）。
- BdsDxe の行:
  - `failed to start Boot0002 "UEFI Intersect Intersect USB CD-ROM " ... USB(0x2,0x0): Time out`
  - `failed to load Boot0003 "... CD-ROM  2" ... USB(0x3,0x0): Not Found`
  - `failed to load Boot0004 "UEFI Intersect NVMe disk.img 1" ...: Not Found`
  - `No bootable option or device was found.`
- 解釈: 最初に試された候補が El Torito の cdboot.efi のままだった。0005 の並べ替えは、この起動では効いていない。全体メディアの SimpleFileSystem（UDF の `\efi\boot\bootaa64.efi`）が候補の中に無かったか、先頭に来なかったと考えられる。原因は未確認。
- 後片付け: VM は SIGINT で停止（約 2 秒）。disk.img・answer.iso・ctl.fifo は削除。scratch に残した shot-m01〜m15.png は OCR（tesseract）で読んだ。

### 原因と 0006（2026-11-29、2 回目）

- 原因: `MdeModulePkg/Universal/Disk/UdfDxe/FileSystemOperations.c` の `InternalFindFile` が `StrCmp` で大文字・小文字を区別して名前を比べる。BDS は `\EFI\BOOT\BOOTAA64.EFI` を探すが、Windows の ISO の UDF 木は `efi/boot/bootaa64.efi` を小文字で持つ。そのため UDF の子から候補が出ず、0005 の並べ替えの対象が無かった。
- 修正: `patches/0006-UdfDxe-case-insensitive-file-name-match.patch`。照合を `UdfFileNameEqual`（ASCII の大文字・小文字を区別しない静的関数）に置き換えた。`BaseLib` に `StriCmp` は無い（`AsciiStriCmp` は CHAR8 用）ので、`CharToUpper` で 1 文字ずつ比べる。`.` `..` `\` の比較は変えていない。
- ビルド: 0005 と 0006 を含めて再ビルド。BUILD-INFO の defines は `SECURE_BOOT_ENABLE=TRUE TPM2_ENABLE=TRUE`。イメージ 3,145,728 バイト、sha256 は 7e1a82a9...71b0e479a。`swift test` は 2244 テスト、234 スイートが通った。
- 2 回目の起動テスト（キーなし、15 分、02:48〜03:05）: 最初の候補は El Torito の cdboot.efi ではなくなり、「Press any key to boot from CD or DVD」は出なくなった。ただし Boot0002 は `Invalid Parameter` で失敗し、Setup は始まらなかった。BdsDxe の行:
  - `failed to start Boot0002 "UEFI Intersect Intersect USB CD-ROM " from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x2,0x0): Invalid Parameter`
  - `failed to load Boot0003 "UEFI Intersect Intersect USB CD-ROM  2" from PciRoot(0x0)/Pci(0x3,0x0)/USB(0x3,0x0): Not Found`
  - `failed to load Boot0004 "UEFI Intersect NVMe disk.img 1" from PciRoot(0x0)/Pci(0x2,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00): Not Found`
  - `No bootable option or device was found.`
- 未確認: `Invalid Parameter` の原因（UDF の bootaa64.efi の読み込み・開始、または別の経路）。次に調べること: どの候補を開始したかを BDS のログで出す。

### 方針の転換（2026-11-29、3 回目）と結果

- 却下（取り消し済み: c14599b、c44f38e）
  - 旧 0005（El Torito より全体メディアの FS を先に試す）: 0006 を入れるまで UDF の候補が出ず、cdboot.efi のキー待ちになってタイムアウトした。
  - 旧 0006（UdfDxe の大文字・小文字を区別しない照合）: 候補は出るようになったが、UDF の子から Windows の bootmgfw（bootaa64.efi）を直接開始すると `Invalid Parameter` で失敗した。bootmgfw の前にあるデバイスパスのメディアノードを Windows のブートマネージャが受け付けない。Windows は cdboot（El Torito のイメージ）から開始される前提。
- 新しい 0005（`patches/0005-BmBoot-skip-cd-key-prompt-on-blank-machine.patch`）: BmBoot.c の `EfiBootManagerBoot` で、`gBS->LoadImage` の直前に `BmUseNoPromptCdLoader` を呼ぶ。次の条件がそろったときだけ、読み込むバッファを差し替える。
  - FullPath に MEDIA_CDROM_DP（El Torito）があり、最後が `\EFI\BOOT\BOOTAA64.EFI`。
  - 非リムーバブルのメディアに SimpleFileSystem が無い（OS が入っていない）。
  - 同じ親のブロックデバイスの下で、CDROM ノードを持たない SimpleFileSystem（UDF の子）に `\efi\microsoft\boot\cdboot_noprompt.efi` がある。
  - FullPath は変えない。イメージは従来どおり El Torito から来る。Setup がディスクにファイルシステムを作ると、条件が外れ、キー待ちは従来どおり戻ってタイムアウトする。失敗時は元のバッファのまま。
  - Secure Boot: LoadImage はバッファを検証する。cdboot_noprompt.efi は cdboot.efi と同じく署名されている。
- ビルド: 0005 のみで再ビルド。BUILD-INFO の defines は `SECURE_BOOT_ENABLE=TRUE TPM2_ENABLE=TRUE`。イメージ 3,145,728 バイト、sha256 は 6defbbcb...33f350。`swift test` は 2244 テスト、234 スイートが通った。
- 起動テスト（キーなし、03:10〜03:32）: 新しい vars.fd（0xFF）、disk.img（64 GiB 疎）、tpm-state なし、answer.iso。
  - 1 分（03:11）: Setup の進行表示（「Windows 11」と 26%）。キーを押さずに Setup が始まった。
  - 2 分（03:12）: 53%。
  - 1 回目の warm reset は 2〜3 分の間（ファイルのコピー後の再起動）。
  - 3 分（03:13）: 「Intersect」「DESKTOP」の表示。
  - 2 回目の warm reset は 3〜4 分の間。4 分（03:14）は暗い画面。
  - 3 回目の warm reset は 5〜6 分の間。
  - 6〜7 分（03:17〜03:18）: タスクバーとスタートメニュー（Edge、Outlook、Store、XBOX、Solitaire）が見える。デスクトップに到達。
  - 11〜20 分: 暗い画面が続く（平均輝度 37.1 で一定）。TPM のやり取りは 16 分あたりで止まった。reset は合計 3 回のまま。
  - 20 分（03:32）で停止（SIGINT、自分の PID）。disk.img、answer.iso、ctl.fifo を削除。
- BdsDxe の行: 失敗の行は出なかった。ログに `Press any key` の文字は無い（コンソールのキー待ちは画面にしか出ないため、ログでは確認できない）。
- 注意: 画面の内容は tesseract の OCR で読んだ（画像は目視していない）。Setup の最初の画面が reset の後に出たかどうかは、OCR では確定できない。再起動による Setup の最初からのやり直しは、3 回の reset のどれでも見えていない。ただし確認は完全ではない。
- 未確認: reset の後に cdboot のキー待ちが出たかどうか（ログには出ない）。Setup が完全に終わるまでの時間。
