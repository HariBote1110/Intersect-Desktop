# Intersect ブランドアセット

承認済みのロゴ（2 つの 45 度回転した角丸正方形、ストロークのみ、水平方向に減光するグラデーション）から作った正式版の素材です。

## ファイル

| ファイル | 内容 |
| :--- | :--- |
| `intersect-mark-white.svg` | マークの原本（白、暗い背景向け）。 |
| `intersect-mark-dark.svg` | マークの原本（#1D1D1F、明るい背景向け）。グラデーションの色だけが違う。 |
| `intersect-app-icon.svg` | アプリアイコンの原本（1024 × 1024、macOS のグリッドに合わせた配置）。 |
| `render.swift` | 上の SVG と同じ形を Core Graphics で描き、PNG を書き出す描画スクリプト。 |
| `../Intersect.icns` | アプリアイコン。`scripts/make-app.sh` が `Contents/Resources` にコピーし、`Info.plist` の `CFBundleIconFile` が参照する。 |

## 形状の数値

- 角丸正方形: 一辺 80、角丸半径 11、回転 45 度。中心は x = −30 と x = +30（y = 0）。
- ストローク: 幅 10、塗りなし。2 つの図形はそれぞれ別にストロークする（SVG の 2 要素と同じ合成）。
- 光沢（各四角の局所グラデーション）: 各四角の回転後の座標系で x = −96 → +96 のグラデーションを使う（SVG では `translate(±30 0) rotate(45)` を付けた `<rect>` に、ユーザー座標の同じグラデーションを置く）。斜めの帯になり、金属的な光沢に見える。色はインク色。停止点（位置 → 不透明度）は 0 → 0.45、0.3 → 0.7、0.5 → 1、0.7 → 0.7、1 → 0.45。
- 全体のフェード: 2 つの四角を合成した結果を、マークの座標で x = −96 → +96 の水平グラデーションでマスクする。停止点は 0 → 0.18、0.2 → 0.5、0.4 → 1、0.6 → 1、0.8 → 0.5、1 → 0.18。マスクのグラデーションは全バリエーションで常に白（マスクは輝度×不透明度で効くため、暗い版でも #1D1D1F はマスクに使わない）。
- 合成: 結果の不透明度 = 光沢（2 つの四角の上に合成）× 全体のフェード。`render.swift` では透明レイヤーの中で描き、最後の全体フェードを `destinationIn` で掛ける。
- 実測の墨の範囲（角丸とストロークを含む）: 約 ±87 × ±57 単位。角を丸めた分、角を尖らせた場合の ±91.6 × ±61.6 より小さい。
- アプリアイコン: 220 単位の枠に、角丸半径 50 のタイルとマークを等倍で中央に置いた比率。1024 キャンバスでは、タイルを 824 角（オフセット 100、半径 185）、マークを 824 / 220 倍して中央（512, 512）に置く。タイルの色は #2A2C30。

## 再生成の方法

リポジトリのルートで実行します（Xcode のコマンドラインツールが必要）。

```sh
# マークの PNG（透明背景、白、512 px 幅）
swift Packaging/Branding/render.swift mark out/mark-white.png 512 360 2.4 white none

# アプリアイコンの各サイズ（.iconset を作ってから icns にまとめる）
mkdir -p out/Intersect.iconset
for spec in 16:icon_16x16 32:icon_16x16@2x 32:icon_32x32 64:icon_32x32@2x \
            128:icon_128x128 256:icon_128x128@2x 256:icon_256x256 512:icon_256x256@2x \
            512:icon_512x512 1024:icon_512x512@2x; do
  swift Packaging/Branding/render.swift icon "out/Intersect.iconset/${spec#*:}.png" "${spec%%:*}"
done
iconutil -c icns out/Intersect.iconset -o Packaging/Intersect.icns
```

起動ロゴ（ファームウェア）は `vmm_research/tools/firmware/logo/make-logo.py` が、この `render.swift` で描いたマークから作ります。

## 注意

- 描画は Core Graphics で行い、NSImage の SVG 読み込みは使わない（グラデーションを確実に再現するため）。同じ入力から同じバイト列の PNG が得られることを確認済み。
- SVG 原本と `render.swift` の数値は同じに保つこと。どちらかを変えたら、もう一方も直す。
