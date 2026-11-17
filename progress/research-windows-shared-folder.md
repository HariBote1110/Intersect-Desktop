# 調査: Windows ゲストの共有フォルダ方式（PLAN §10 の未決定事項）

2026-11-17。GLM 5.3（Logfare）の調査報告を元に Claude がまとめた。報告の原文は残していない。UNVERIFIED と書いたものは一次資料で確かめていない。

## Decision（案。実機確認の後に確定）

- **Phase A（QEMU）: SMB**。macOS 標準のファイル共有（システム設定 → 一般 → 共有 → ファイル共有）を使う。ゲストからは slirp のホスト側アドレス `\\10.0.2.2\<共有名>` に `net use` で繋ぐ
  - 理由: 新しいホスト側のバイナリが要らない（Apple の smbd）。ゲスト側のドライバも要らない（Windows 標準の SMB クライアント）。署名の問題が無い。大文字小文字を区別しない・変更通知（SMB2 CHANGE_NOTIFY）が効く、という Windows が期待する性質を持つ
  - ネットワーク（virtio-net + NAT）だけに依存するので、自作 VMM に移ってもそのまま使える（追加のデバイスが要らない）
  - アプリの役目: ファイル共有の有効化と、パスワード付きアカウント（共有専用アカウントを推奨）の案内、ゲスト側の `net use` コマンドの生成。ホストのパスワードは VM 定義に保存しない
- **後で（自作 VMM）: VMM 内蔵の virtio-fs デバイス**（vhost-user ではなく、プロセス内で FUSE 要求を処理する。VZ や libkrun と同じ形）
  - ゲスト側は既に揃っている: virtio-win の `viofs.sys` / `virtiofs.exe` の Win11 ARM64 版と、WinFsp の ARM64 版（署名済み）。こちらが作るのはホスト側だけ
  - **食い違いは解消（2026-11-17 の事実確認）**: 「ARM64 には viofs を出していない」は 2025-04（0.1.266 の頃）の発言。2025-10（RHEL-120923、mm312）に ARM64 版のビルドが有効になり、最新の 0.1.302（2026-08）の作成手順（win11_arm64.ddf）に viofs が載っている。issue #1337 が開いたままなのは ARM64 用インストーラ（WiX5 への移行待ち）と ARM64 の試験が無いため。ISO の中に実物があるかの直接確認は未（UNVERIFIED）。署名は WHQL ではなく Microsoft の attestation 署名
  - 仕様は公開（virtio-fs のデバイス仕様と FUSE プロトコル）。DAX は最初は省く
  - 採用前に確かめること: virtio-win の issue #1708（ARM64 版 `virtiofs.exe` が O_DIRECTORY に x86 の値を使う）が直っているか、ホスト側の変更をゲストに通知できるか。大文字小文字を区別しない `-i` を既定にする

## Alternatives considered

| 方式 | 判断 | 理由 |
| :--- | :--- | :--- |
| QEMU + virtio-fs | 不可 | macOS で動く virtio-fs のホスト側が無い。QEMU の vhost-user は Linux 以外ではビルド時に無効化され、Rust の virtiofsd は Linux 専用。vhost-user を POSIX に広げるパッチは未マージ（2026-10 に再提出） |
| QEMU `smb=`（slirp が smbd を起動） | 見送り | Homebrew の samba（`samba-dot-org-smbd`）が今も入るか不確か（UNVERIFIED） |
| 9p（virtio-9p） | 不可 | macOS ホスト側は QEMU 7.0 から動くが、Windows に使える 9p クライアントが無い |
| WebDAV（自前のサーバ） | 見送り | 遅い・変更通知が無い・ゲストで管理者権限の設定変更（WebClient、BasicAuthLevel）が要る |
| SPICE WebDAV | 不可 | Homebrew の QEMU に SPICE サーバが入っていない |
| 自前のエージェント（virtio-serial + WinFsp） | 予備 | 動くが、ファイルプロトコル・サービス・インストーラの保守が重い。virtio-fs が高くつきすぎた場合の予備 |

## Constraints / Gotchas

- SMB でログインするには macOS のアカウントにパスワードが要る
- Windows 11 24H2 は SMB 署名が既定で必須。Apple の SMB2/3 サーバは署名に対応している
- slirp は ping を通さないので、Windows は「インターネットなし」と表示しがち。SMB（TCP）には影響しない
- **棄却済み: 「macOS 26 の Virtualization.framework が Windows 11 ARM64 ゲストに対応した」**（調査報告が UNVERIFIED として挙げた）。macOS 26.6 SDK（Xcode 26.5）の Virtualization.framework の公開ヘッダには、Windows・TPM に関する API が一つも無い（2026-11-17 に Claude が確認）。`research-windows-arm-guest.md` の結論（公開 API の VZ では Windows 11 ARM は起動しない）は変わらない
