# Text Select の色付き I-beam カーソル

## Decision
- Windows 既定の I-beam はモノクロ（AND/XOR）で、viogpudo の SetPointerShape が受け付けず、文字入力欄の上でソフトウェアカーソル（約 35 ms）に落ちる。32 bpp の .cur は受理される（「カスタム」の色付きスタイルで確認、約 0.5 ms）。
- Packaging/GuestTools/cursors/intersect-ibeam.cur は 32・48・64 px の BMP 形式（32 bpp）。白の I-beam に 1 px の不透明な黒の縁取り。ホットスポットは幹の中央。PNG 圧縮のエントリは使わない。
- 生成は scripts/make-ibeam-cursor.py（標準ライブラリのみ、出力は決定的）。テストが再生成してバイト一致を確認する。
- 適用は display/set-ibeam-cursor.ps1。IBeam が空または未設定のときだけ設定し、ユーザーの選択は上書きしない。現在ユーザー（HKCU）と Default プロファイル（新規ユーザー用）の両方に設定し、SPI_SETCURSORS で即時反映する。install.cmd の手順 1c。

## Alternatives considered
- 既定の I-beam を上書きせず、色付きのスタイルを別途選ばせる案は、導入後の手作業が要るため採らない。

## Constraints / Gotchas
- scripts/build-guest-tools.sh は install.cmd の heredoc と MANIFEST を生成するが、display/ と cursors/ を複写せず、hwcursor の手順も反映していない。そのまま実行すると、これらの導入物が消える。
