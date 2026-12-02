# Intersect Desktop

## Third-party software / サードパーティ

**English.** Intersect Desktop includes third-party software, each under its own licence. The
Licences screen in the app shows every component's licence text, usage and source offer. The same
texts and `manifest.json` live in `Packaging/Licenses/`; the app bundle copies them to
`Contents/Resources/Licenses`. `scripts/collect-licences.sh --check` verifies them against the
sources, and `scripts/make-app.sh` runs that check before packaging.

WinFsp notice (required by the WinFsp FLOSS exception):

> WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos. The WinFsp installer is
> distributed unmodified under the WinFsp FLOSS exception to the GPLv3.
> Repository: https://github.com/winfsp/winfsp

**日本語。** Intersect Desktop には、それぞれ独自のライセンスを持つサードパーティ製ソフトウェアが含まれています。
アプリ内の Licences 画面に、各部品のライセンス本文、用途、ソースの入手方法を表示します。同じ本文と
`manifest.json` は `Packaging/Licenses/` にあり、アプリのバンドルには `Contents/Resources/Licenses` としてコピーされます。
`scripts/collect-licences.sh --check` は本文を元のソースと照合し、`scripts/make-app.sh` は梱包の前にこの確認を実行します。

WinFsp の表示（WinFsp FLOSS 例外で必要な表示）:

> WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos。WinFsp インストーラーは、GPLv3 の WinFsp FLOSS 例外に基づき、改変せずに配布しています。
> リポジトリ: https://github.com/winfsp/winfsp
