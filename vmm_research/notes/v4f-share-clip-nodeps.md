# V4f 結果: 共有フォルダー・クリップボード・自前のファームウェア・自作の NAT（外部依存なし）

2026-11-24。Windows 11 arm64 を「まともに使える」状態に近づけるため、共有フォルダーとクリップボードを足した。あわせて、利用者の Mac に Homebrew のソフトがあることを前提にしないよう、ファームウェアを自前でビルドして同梱し、libslirp を Swift の自作 NAT に置き換えた。

## 環境
- Secant Engine main（8a1b0f2〜9418fea）、Windows 11 arm64 26300、4 vCPU、4096 MiB、NVMe、USB 入力
- ゲスト側: virtio-win 0.1.302（viofs・vioser の ARM64 版）、WinFsp 2.2.26323（GitHub の公式リリース、SHA-256 は公式の値と一致）

## 共有フォルダー（virtio-fs、`--share <dir>`、`--share-readonly`）
- VMM の中で FUSE を処理する（VirtioFS.swift、PCI スロット 5）。共有の外には出られない: 経路はすべて共有の根の fd からの `*at()` で、`O_NOFOLLOW_ANY` / `AT_SYMLINK_NOFOLLOW_ANY` を使い、名前の検査をする（テストあり）。
- Windows の viofs は LOOKUP で「.」と「..」を本当の項目として引く。拒否すると `dir` が「パラメーターが間違っています」になる。ノードの経路から解決し、根の「..」は根に留まる。作成・削除・名前の変更では引き続き拒否。
- OPEN のフラグは arm64 と x86 で値が違うビットがある（O_DIRECTORY など。virtio-win issue #1708 の話）。O_ACCMODE・O_CREAT・O_EXCL・O_TRUNC・O_APPEND だけを見る。Windows が送ってきた OPEN のフラグは全部 0 だった。
- Windows 側の手順: WinFsp を `msiexec /qn`、`pnputil /add-driver viofs.inf /install`、virtiofs.exe を置いて `sc create VirtioFsSvc … start= auto depend= "WinFsp.Launcher/VirtioFsDrv"`。Z:（ラベル share）に出る。
- 結果: 読み書き・mkdir・ren・del がホストに反映。再起動後も Z: が自動で戻る。50 MB の読み込み 約 175 MB/s（1 回、キャッシュの影響の可能性）。

## クリップボード（virtio-console、`--clipboard`）
- 名前付きポート `org.secant.clipboard` が 1 つの virtio-console（PCI スロット 6、MULTIPORT）。ホストからキューを処理する口 `VirtioPCIDevice.serviceQueueFromHost(index:)` を足した。
- 行の形式は `T <base64 の UTF-8>\n`。ホストは NSPasteboard を 0.5 秒ごとに見る。`VMM_CLIPBOARD_PASTEBOARD` で別のペーストボード（試験用）。
- ゲストは自作の PowerShell エージェント（vmm_research/tools/guest/secant-clipboard.ps1）。ログオン時のタスクで起動。
- **通常の権限では `\\.\Global\…` を開けない（エラー 5）** ので、タスクは `/rl highest`（管理者で UAC なしに動く）。権限の要る部分だけをサービスにする形が、より良い。
- Windows のドライバーは PORT_OPEN を一度も送ってこなかった。送受信は動くので実害はない。
- 結果: 両方向とも 1 回ずつ届き、往復の繰り返しはない。再起動後も動く。

## ファームウェアの自前ビルド（`vmm_research/firmware/SECANT_EFI.fd`）
- `vmm_research/tools/firmware/build-edk2.sh` が edk2-stable202608 の ArmVirtQemu を作る（RELEASE、CLANGDWARF、SECURE_BOOT_ENABLE、TPM2 なし、約 1 分 40 秒）。開発者だけ Homebrew の acpica（iasl）と lld（llvm）が要る。Apple clang のまま通る。
- 入っているライセンス: edk2（BSD-2-Clause-Patent）、OpenSSL（Apache-2.0）、libfdt（BSD-2-Clause）。`firmware/LICENSES.md` と `licenses/`。
- パッチ 2 本: fw_cfg の `opt/org.secant/ramfb-resolution`（`--display-size WxH`）があるとき、QemuRamfbDxe はその 1 モードだけを見せる。PlatformDxe は PlatformConfig でそれを上書きしない。
- **モードを増やすと副作用がある（棄却済み）:** 一覧に 7 モードを足すと edk2 の既定が 1280×800 に変わった。なので一覧は元の 3 つのまま。
- **Windows の解像度は Windows 自身の表示設定が決める:** 元の Alpine のファームウェアでも、この base イメージの Windows は 800×600 を枠いっぱいに拡大していた（Screen.Bounds 800×600）。ファームウェアが 1 モードしか見せなくても同じ。`--display-size 1920x1080` で起動し、設定 → ディスプレイで 1920×1080 を選ぶと、全画面がくっきりし、再起動後も残る。

- **起動ロゴ（UEFI と BGRT）:** `vmm_research/tools/firmware/logo/make-logo.py` が黒背景に「Intersect」（太字、大文字の高さ 64 px）と「Secant Engine」（通常、22 px、#B0B0B0）の `Logo.bmp` を作る。383×134、8bit グレー・非圧縮 BMP で、stock の Logo.bmp と同じ形式（BaseBmpSupportLib の 8bit 経路）。描画は Helvetica（太字と通常）で、同じ入力から同じバイト列になる。`build-edk2.sh` はパッチ適用後の work tree の `MdeModulePkg/Logo/Logo.bmp` を差し替え、`BUILD-INFO.txt` に `logo:` の sha256 を残す。ロゴが無いときは stock のまま進み、その旨をログと記録に出す。LogoDxe の中に新しい画素が入ることは確認済み。Windows の起動画面（BGRT）での見え方は、VM を起動していないため未確認。

## 自作の NAT（SecantNAT、libslirp の置き換え）
- Swift のみ、依存なし。ARP・DHCP・ping・UDP・DNS の中継（/etc/resolv.conf の最初の IPv4）・TCP（ゲストからの接続だけ。再送・窓・終了）。テストは 59 件。
- 専用のスレッド 1 本が poll でソケットを回す。NAT からの指示はいったん列に積み、NAT の呼び出しの外で処理する（コールバックの中で処理すると、同じ状態への入り直しで Swift の排他チェックが落ちた）。
- `otool -L` に libslirp・glib・intl・pcre は無い。

| 項目 | SecantNAT | libslirp |
| :--- | :--- | :--- |
| アドレス | 10.0.2.15 / GW 10.0.2.2 / DNS 10.0.2.3 | 同じ |
| ping 1.1.1.1 | 平均 5 ms | 平均 6 ms |
| nslookup・HTTPS・Edge | 通る | 通る |
| 25 MB の取得（3 回） | 40.2 / 48.5 / 30.3 MB/s | 8.1 / 11.0 / 18.7 MB/s |

- CPU は両方とも、起動直後は高い（ゲストの更新の取得、v4f-idle-cpu.md と同じ）。差は見えなかった。
- 100 MB の取得はサーバーが 403 を返した（サーバー側の上限とみられる、未確認）。

## Logfare のモデルの評価（この作業で）
- Qwen 3.8 Flash Next: OpenCode（ストリーム）では応答が切れて使えない。ストリームなしで 1 ファイルずつなら、仕様どおりのコードが 1 回でビルドを通る。テストの誤りが多い（記録用の配列をコピーで返す、16 進の誤り）。実装の不具合 1 件（TCP の窓の記録漏れ）。大きな出力は 503 が続く。
- GPT-6 Luna: OpenCode のエージェントとして動き、コードの作業は速く正確（libslirp の差し替え、再送タイマーの不具合の発見、再入の修正）。ただし Logfare 経由では画像を渡せず、VM の画面を読む作業で止まる。

## 次の一手 / 未検証
- クリップボードのエージェントを、権限の要る部分だけのサービスにする（`/rl highest` をやめる）。
- 配布: virtio-win・WinFsp・エージェントを Windows に入れる手順をアプリにまとめる。
- NAT: ホストからゲストへの転送（ポートの転送）、IPv6 は無い。
