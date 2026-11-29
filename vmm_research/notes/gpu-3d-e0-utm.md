# E0 結果: UTM で viogpu-wddm の 3D 経路の天井を測る

## 目的 / 仮説
- [gpu-3d-feasibility.md](gpu-3d-feasibility.md) の E0。Secant に手を入れる前に、既存の部品（viogpu-wddm v0.6 ＋ UTM の virglrenderer の Neptune ＋ Metal の D3D 実装）が Windows 11 arm64 で D3D11 を GPU で描けるか、いまの Secant（WARP）と比べてどれだけ速いかを測る。
- 仮説: 3D の経路では、ALU と塗りの重い場面で WARP より桁で速い。描画の命令が少ない場面（present だけ）は、API 転送の往復のぶん WARP より遅いかもしれない。

## 環境
- ホスト: Apple M4、macOS 26.6.2。Rosetta 導入済み。
- ゲスト: Windows 11 arm64 26300。ディスクは win-ux の APFS クローン（`vmm_research/external/images/win-e0/disk.img`、64 GiB の raw）。経緯の記録は同じフォルダーの README.txt。
- ドライバー: viogpu-wddm v0.6 の `viogpu3d-arm64x-signed.zip`（sha256 723131a1…425f）。**Microsoft の署名（WHCP）付きで、testsigning なしで入った**（oem3.inf、100.6.101.58000）。testsigning はオフのまま。
- Secant: main（a420736 時点）、4 vCPU、8192 MiB、ramfb（viogpu3d を入れた後は `--virtio-gpu` を付けると起動ロゴで止まるため外した）。
- UTM 5.0.9（132）、QEMU、HVF、4 コア、8192 MiB、ネットワークなし。表示は `virtio-gpu-gl-pci`。Renderer と DirectX Driver は既定のまま。起動ログでは `NPT_BACKEND=d3dmetal`（Rosetta があるので **DXMT ではなく D3DMetal** が選ばれた）、ANGLE Metal。
- QEMU の表示デバイスの引数（UTM の生成）: `-device virtio-gpu-gl-pci,hostmem=8G,blob=true,venus=true,neptune=true`。
- ベンチ: `vmm_research/tools/d3d11-bench/d3d11bench.exe`（a420736、x64、Windows on Arm ではエミュレーションで動く）。1280×720 の窓、Present(0,0)、各場面は 2 s の慣らしのあと 10 s。
  - present: 画面を消して Present するだけ
  - tris: 20,000 個の小さな三角形を 1 回の DrawInstanced で
  - fill: 全画面の四角 16 枚、アルファ合成、画素ごとに 64 回の sin/cos のループ

## 手順
- 段階 B（Secant）: ISO（`e0d.iso`）で exe とスクリプトを入れ、`run-bench.cmd` が既定のアダプター（hw）と `--warp` を続けて走らせる。ログオンの 1 分後に動くタスク E0Bench も登録した。
- 段階 C（UTM）: UTM のバンドルの中に `cp -c` でディスクのクローンを置き（UTM は App Sandbox のため）、config.plist を直接編集して NVMe につないだ。E0Bench の自動実行で 1 回目、手で 2 回目を走らせ、Notepad に出た all.txt を画面から読んだ。
- 作業は Haiku。値はすべて結果のファイルの文字から写した。

## 結果
Secant（3D なし。hw も Microsoft Basic Render Driver になる）

| 実行 | present fps（中央値 ms） | tris fps（中央値 ms） | fill fps（中央値 ms） |
|---|---|---|---|
| hw 1 | 389.9（0.12） | 90.5（2.99） | 0.64（1518） |
| hw 2 | 253.1（0.11） | 68.8（3.77） | 0.67（1408） |
| warp 1 | 2227.3（0.14） | 164.2（2.97） | 0.58（1495） |
| warp 2 | 2582.2（0.12） | 156.9（2.59） | 0.71（1396） |

UTM（hw は **Red Hat VirtIO GPU 3D controller、vendor 0x1af4、device 0x1050、feature level 11_1**）

| 実行 | present fps（中央値 ms） | tris fps（中央値 ms） | fill fps（中央値 ms） |
|---|---|---|---|
| hw 1 | 279.0（2.48） | 231.0（3.07） | **48.5（17.5）** |
| hw 2 | 29.2（3.41） | 2.8（7.58） | 2.1（38.0、p95 528） |
| warp 1 | 491.9（0.56） | 61.6（9.65） | 失敗（E_FAIL 0x80004005） |
| warp 2 | 1153.6（0.47） | 80.8（10.33） | 失敗（同じ） |

- cpu_ratio（プロセスの CPU 時間 ÷ 経過時間）: UTM の hw 1 は 0.05〜0.22。Secant の WARP の fill は 3.5〜3.8（4 vCPU をほぼ使い切る）。
- UTM の hw 2 は、ゲストが数分応答しなくなった時期と重なる。入力の遅れや取りこぼしも多く、ゲストの中から pnputil を読めなかった。「外部ディスプレイを使えない」という通知が 1 回出た。
- QEMU の render server のログに `failed to load D3D11On12CreateDevice: symbol not found` が出た。hw 1 への影響は見えなかった。

## 結論
- **仮説を支持（hw 1 について）。** 既存の部品の組み合わせで、Windows 11 arm64 の D3D11 が実際に GPU で描かれた。testsigning は要らなかった。
  - fill（ALU と塗りが重い場面。ゲームに近い）: 48.5 fps で、Secant の WARP（0.6〜0.7 fps）の **約 70 倍**。
  - tris: 231 fps で、WARP の 1.4〜1.5 倍。
  - present だけの場面は WARP より遅い（279 対 2200〜2600 fps、1 フレームの中央値 2.5 ms 対 0.12 ms）。API 転送の往復の重さが見えていると読む（推定）。描画の命令が多いゲームで、これが CPU 側の天井になりうる。
- **ただし安定しない。** 2 回目は 1/10〜1/100 に落ち、ゲストも止まりかけた。v0.6 の実験的な段階の問題か、UTM の設定（メモリー 8 GiB に hostmem 8G など）の問題かは切り分けていない。
- UTM での WARP は、Secant での WARP より遅かった（present 490〜1150 対 2200〜2600、tris 62〜81 対 157〜164）。1 回ずつの比較で、UTM 側は 3D の経路と同時に動いていたので、CPU の経路で Secant が速いとはまだ言えない（未検証）。
- E0 の答え: **組み合わせの道は動く。** Secant が同じことをするための VMM の仕様は、UTM の引数がそのまま示している: blob、venus、neptune、hostmem（UTM は 8 GiB）。
- Parallels との比較はできていない（このホストの Parallels の VM「Windows 11 ES」は invalid）。

## 次の一手 / 未検証事項
- **安定性の切り分け**: UTM で 3 回以上、ゲストの他の窓を閉じて続けて走らせる。hostmem を減らす、メモリーを増やすなどを 1 つずつ。止まったときの QEMU と render server のログを取る。
- **DXMT と D3DMetal の比較**: UTM の DirectX Driver を DXMT にして同じベンチを走らせる。Secant は arm64 のプロセスなので、D3DMetal を使うなら x86_64 の render server を Rosetta で動かす形になる（UTM がどうしているかを読む）。
- **warp の fill の E_FAIL**: UTM でだけ起きる。ベンチの不具合か、viogpu3d が入った環境での WARP の問題かは不明。
- **E1**（ホストのライブラリのビルド）に進む前に、UTM.app に同梱の `virglrenderer.1.framework`・`dxmt-native.framework`・`d3dmetal-native.framework` を Secant から dlopen して使えるか（ライセンスと署名）を見る。自前のビルドより早く E2・E3 に進める可能性がある。
- Secant で `--virtio-gpu` を付けると、viogpu3d の入ったゲストが起動ロゴで止まる。3D の機能ビットが無いデバイスで viogpu3d が問題コード 43 になったあとの止まり。E2 で機能ビットと capset を出せば変わるはず（未確認）。

## 2026-11-30 追記: 安定性の切り分け（UTM、人の手を入れない自動実行）

### 仮説
E0 の 2 回目の崩れ（present 279 → 29 fps、ゲストの応答が止まる）は、viogpu-wddm の 3D の経路が続けて使うと壊れるためだ、と仮定した。対立する仮説は 2 つ。(a) E0 の作業者がしていた操作（30 秒ごとの画面の取得、キー入力）が邪魔をしていた。(b) hw と WARP を交互に走らせたことが効いていた。

### 手順
- ゲストに、ログオンの 30 秒後に CD の `e0auto\loop.cmd` を走らせるタスク E0Auto を入れた。計画が無ければ何もしない。loop.cmd はベンチを 5 回続けて走らせ、終わるとゲストが自分で電源を切る。キー入力は一切しない。
- 結果は 2 台目の FAT32 のディスク（256 MiB、ラベル E0OUT、UTM の NVMe）に書かせ、ホストでそのまま読んだ。macOS は NTFS を読めないため。結果の原本は `vmm_research/external/e0-downloads/results/<条件>-boot<k>/`（gitignore の外には出していない）。
- ベンチは f15be31（`--timeline` で 1 秒ごとの fps を出す）。ホストでは 5 秒ごとに QEMU と描画のプロセスの CPU とメモリーを記録した。
- 条件はどれも 2 回ずつ起動した。C0 と C2・C3 は DirectX Driver を既定のまま（D3DMetal）にした。
  - C0: E0 と同じ設定
  - C1: DirectX Driver を DXMT にする
  - C2: C0 に、30 秒ごとの `capture screen` を足す
  - C3: C0 で、hw と WARP を交互に走らせる
- 作業は Haiku。値は結果のファイルから写した。C0-boot1 の run3 と C1-boot2 の run5 は、ファイルを自分で読み直して照合した。

### 結果（hw、5 回の幅。fps）
| 起動 | present | tris | fill | 様子 |
|---|---|---|---|---|
| C0-boot1 | 1992〜2178 | 1623〜1701 | 76.6〜78.3 | 正常 |
| C0-boot2 | 2098〜2116 | 1626〜1693 | 76.9〜78.3 | 正常 |
| C1-boot1（DXMT） | 2558〜2646 | 1647〜1735 | 77.9〜78.5 | 正常 |
| C1-boot2（DXMT） | 2441〜2645 | 1612〜1754 | 75.5〜78.4 | 正常 |
| C2-boot1（画面の取得あり） | 2110〜2205 | 1621〜1711 | 77.0〜79.2 | 正常 |
| C2-boot2（画面の取得あり） | 342〜673 | 268〜539 | 49.6〜57.7 | **最初の回から劣化** |
| C3-boot1（WARP と交互） | 1977〜2062 | 1246〜1607 | 75.0〜77.0 | 正常 |
| C3-boot2（WARP と交互） | 199〜472 | 211〜401 | 51.2〜62.5 | **最初の回から劣化** |

- 40 回の hw はすべて status=ok。device removed、TDR（イベント 4101）、dxgkrnl のエラーは 1 件も無い。8 回の起動はすべて、ゲストが自分で電源を切った（止まりは 0）。デバイスの状態は前後とも「開始」（oem3.inf）。
- 画面の取得 1 回の所要時間は中央値 0.38 s、最大 0.54 s。
- WARP（GPU を使わず、ゲストの CPU だけで描く）も、劣化した起動では遅かった。
  - C3-boot1: present 8,361〜9,038 fps、tris 361〜400 fps、fill 約 0.72 fps
  - C3-boot2: present 560〜1,419 fps、tris 69〜123 fps。fill は 5 回のうち 4 回で `gpu_sync_timeout`（完了待ちが 30 秒を超えた）
  - E0 の UTM の WARP の値（present 490〜1,150、tris 62〜81）も、劣化した側の値に近い。
- DXMT は D3DMetal より present が約 2 割速い（約 2,550 対 2,100 fps）。tris と fill は同じ程度。
- QEMU のプロセスの RSS は、どの起動でも走っている間に大きく減った（例: C3-boot2 は 4.2 GB から 0.38 GB、C3-boot1 は 4.3 GB から 2.4 GB）。ホストの空きメモリーは 46〜66 % で、メモリーの逼迫は出ていない。

### 結論
- **最初の仮説は棄却。** viogpu-wddm の 3D の経路は、続けて使っても壊れなかった（40 回中 40 回が ok、劣化も起動の途中からは始まらない）。
- **対立する仮説 (a)・(b) も棄却。** 画面の取得も、WARP との交互も、それだけでは劣化を起こさない。どちらも、同じ条件の 1 回目は正常だった。
- **正体は「起動ごとに VM 全体が遅くなる」現象。** 劣化は起動の最初の回から終わりまで続き、GPU を使わない WARP も同じ割合で遅くなる。だから GPU の経路ではなく、ゲストの CPU（vCPU の実行）が遅くなっていると読む。今回の 8 回の起動のうち 2 回で起き、E0 もこれだったと読む（推定）。
- 原因は特定していない。候補は 3 つ: ホストが QEMU の vCPU のスレッドを効率コアに寄せた／QoS を下げた、ゲストのメモリーがホストで圧縮・追い出された（RSS の大きな減少）、ゲストの中の起動直後の処理（更新・索引付けなど）。どれも未検証。これは UTM（QEMU）側の話で、Secant の 3D の作業を止める理由にはならない。
- 健全な起動での 3D の天井（UTM、M4）は、**present 約 2,100〜2,600 fps、tris 約 1,700 fps、fill 約 77 fps**。E0 の 1 回目（279 / 231 / 48.5 fps）も劣化した起動だったことになる。Secant の WARP との差は、fill で約 110〜130 倍、tris で約 10 倍。present は Secant の WARP（2,200〜2,600 fps）と並ぶ。

### Secant への示唆（未検証）
- 健全な UTM の WARP（tris 約 390 fps、present 約 8,600 fps）は、Secant の WARP（tris 約 160 fps、present 約 2,400 fps）の 2.4〜3.6 倍だった。Secant の画面は ramfb で、UTM は virtio-gpu-gl なので、提示の経路が違う。それでも tris は CPU で三角形を描く場面なので、Secant の vCPU の実行が遅い疑いがある。3D とは別の課題として、同じ条件（同じ画面の経路、同じ vCPU 数）でそろえて測る価値がある。

### 次の一手
- Secant の E2（機能ビット・capset・共有メモリー）に進む。VMM に要るものは UTM の引数（`blob=true,venus=true,neptune=true,hostmem=8G`）と、上の 3D の天井の数字が目標になる。
- UTM の「VM 全体が遅い起動」の原因を詰めるなら、劣化した起動の最中に `taskinfo`／`powermetrics` で、vCPU のスレッドがどの種類のコアで走っているかと QoS を見る。Secant の比較の相手として UTM を使うときは、WARP の present を最初に測り、劣化した起動を捨てる。
