# E3 結果: Secant の virtio-gpu 3D 経路で d3d11bench を測り、E0（UTM）と比べる

## 目的
- E0（[gpu-3d-e0-utm.md](gpu-3d-e0-utm.md)）と同じ 3 つの場面（present・tris・fill）を、Secant の 3D 経路（viogpu3d、GPU）と Secant の WARP で測る。
- E0 の UTM の数字（健全な起動）と並べて、Secant の GPU 経路の位置を見る。
- 測るだけで、ソースは変えていない。

## 環境
- ホスト: Apple M4、macOS 26.6.2。
- VMM: `.build/release/secant`（0cb8a40 以降、09:31 のビルド）。4 vCPU、8192 MiB。
- ゲスト: win-e0（Windows 11 arm64 26300）。ドライバーは viogpu3d（E2A で入れたもの）。
- ベンチ: `vmm_research/tools/d3d11-bench/d3d11bench.exe`（md5 79ae0e15…、C 系列の E0 と同じバイナリ）。
- 計測の設定: 1280×720、各場面 2 s の慣らしの後 10 s、fill は 16 枚、`--timeline` を付ける（E0 と同じ）。

## 手順
- 計画（CD）: `vmm_research/external/e0-downloads/e3bench.iso`（ボリューム E3BENCH、中身は `e0auto/loop.cmd` と `e0auto/d3d11bench.exe`。hdiutil makehybrid）。
  - 計画の中身: hw を 5 回、続けて WARP を 3 回（各 10 s の計測、`--timeline`）。終わったら `DONE.txt` を書き、ゲストが `shutdown /s /t 15` で自分で電源を切る。
  - 結果の出力先は `C:\e0\out\e3bench\`（E0OUT.TAG のディスクが無いので auto.cmd の既定先）。
- 起動コマンド（run30 と同じ引数。`--usb-cdrom` だけ `e3bench.iso`、`SECANT_VIRTIO_TRACE=0`、`SECANT_GPU3D_TRACE` は無し）:

```
SECANT_VIRTIO_TRACE=0 caffeinate -dimsu .build/release/secant \
  --firmware vmm_research/firmware/SECANT_EFI.fd --vars vmm_research/external/images/win-e0/efi-vars.fd \
  --nvme vmm_research/external/images/win-e0/disk.img --cpus 4 --memory-mib 8192 --usb-input --usb-net \
  --usb-cdrom vmm_research/external/e0-downloads/e3bench.iso --virtio-gpu 1920x1080 --virtio-gpu-3d \
  --gpu-boot-framebuffer --display-size 1920x1080 --control-fifo vmm_research/external/images/win-e0/ctl.fifo \
  --screenshot vmm_research/external/images/win-e0/shot.png --share vmm_research/external/e0-downloads/share \
  --gpu-deps /Users/yuki/GitHub/Intersect-Desktop/vmm_research/external/gpu-deps/prefix
```

- 日時: 起動 09:41:35 頃（JST）、計測の開始 09:42:19、計画の終了 09:48:54、ゲストの電源オフ後に VMM が停止（PSCI SYSTEM_OFF、stopped after 483.17 s、09:49:13）。
- 退避: `efi-vars-before-bench.fd`（cp -c）。ホストの空き容量は 29 GiB（作業前）。
- 結果の回収: 停止後、`hdiutil attach -readonly -nomount disk.img` で GPT を見て、NTFS のパーティション（disk6s3）を `diskutil mountDisk readOnly` で読み取り専用に mount。`e0\out\e3bench\` と `auto.log` を `vmm_research/external/e0-downloads/results/secant-e3/` にコピー。読み終わって unmount と detach（"disk6" ejected）。
- 逸脱（理由）: E0OUT の FAT32 の 2 台目のディスクは付けなかった。Secant の `--nvme` は 1 つだけで（`--disk` は virtio-blk で、Windows 11 arm64 に標準のドライバーが無い）、2 台目の書き込みできるディスクの経路が無いため。代わりに、ゲストの既定の出力先（NTFS の C:\e0\out）に書かせ、停止後にホストから読み取り専用で読んだ。

## 結果

### 3D（Secant、GPU）と WARP の比較（各場面、fps と 1 フレームの中央値 ms）

adapter は hw の 5 回とも `Red Hat VirtIO GPU 3D controller`（vendor 0x1af4、device 0x1050、feature level 11_1）。WARP の 3 回は `Microsoft Basic Render Driver`。全 8 回の status は ok。

| 実行 | present fps（ms） | tris fps（ms） | fill fps（ms） |
|---|---|---|---|
| hw 1 | 770.9（1.34） | 758.3（1.34） | 75.70（13.08） |
| hw 2 | 772.1（1.34） | 741.8（1.35） | 75.82（13.05） |
| hw 3 | 771.9（1.34） | 760.0（1.34） | 76.05（13.01） |
| hw 4 | 777.9（1.34） | 746.1（1.34） | 75.97（13.05） |
| hw 5 | 779.4（1.34） | 761.7（1.34） | 75.91（13.07） |
| **hw 中央値（5 回）** | **771.9**（範囲 770.9〜779.4） | **758.3**（範囲 741.8〜761.7） | **75.91**（範囲 75.70〜76.05） |
| warp 1 | 9253.3（0.100） | 399.0（2.44） | 0.74（1339） |
| warp 2 | 9306.8（0.099） | 404.0（2.45） | 0.77（1276） |
| warp 3 | 9657.1（0.097） | 402.3（2.45） | 0.77（1281） |
| **warp 中央値（3 回）** | **9306.8**（範囲 9253〜9657） | **402.3**（範囲 399〜404） | **0.77**（範囲 0.74〜0.77） |

- hw の 5 回は互いに 1〜3 % 以内。劣化は無し（E0 の UTM の 2 回目のような崩れは起きなかった）。fill は 10 秒の中で 75〜78 fps で揺れず、tris と present も時間で落ちない（timeline の各秒の値は一定）。
- CPU（ゲストのプロセス内の計測、cpu_ratio）: hw は present 0.05〜0.07、tris 0.05〜0.06、fill 0.01 程度。WARP は present 1.9、tris 2.0、fill 3.8〜3.9（4 vCPU の内 4 近くを使う）。

### E0（UTM）との比較（健全な起動の数字。E0 の note の C0・C1 と C3-boot1 から）

| 経路 | present fps | tris fps | fill fps |
|---|---|---|---|
| Secant GPU（本件、hw 中央値） | 771.9 | 758.3 | 75.91 |
| UTM GPU（健全な起動、C0〜C2 の範囲） | 2,100〜2,650 | 1,610〜1,750 | 75.5〜78.5 |
| Secant WARP（本件、中央値） | 9,306.8 | 402.3 | 0.77 |
| UTM WARP（健全な起動、C3-boot1 の範囲） | 8,361〜9,038 | 361〜400 | 約 0.72 |
| Secant WARP（E0 当時、2 回） | 2,227 / 2,582 | 164 / 157 | 0.58 / 0.71 |

比（本件の値を基準）:
- 3D（Secant）は UTM の GPU に対し、present が約 0.34 倍（UTM の中央付近 約 2,300 fps を分母にした概算）、tris が約 0.45 倍、fill は約 1.0 倍（ほぼ同じ）。
- 3D（Secant）と WARP（Secant）の比: present は WARP が約 12 倍速い（GPU 経路の 1 フレームの往復が重い）、tris は GPU が約 1.9 倍、fill は GPU が約 99 倍。

### ホスト側の CPU とメモリー（ps を 15 秒間隔で、run 中に記録）
- secant: 31 サンプル、平均 108 %、最大 398 %（4 vCPU を使い切る場面がある）。RSS の最大 10.7 GB（ゲストの 8 GiB に VMM の分が乗る）。
- virgl_render_server（worker が多数。プロセスごと）: 1 プロセスの最大 15.9 %、平均は小さい。合計は本数に依る。
- 記録の元: `scratchpad/host-ps-run31.csv`（スクラッチパッド内、リポジトリには置かない）。

### 画面（shot を 3 枚保存。画像は開いていない）
- `vmm_research/external/images/win-e0/shot-bench-2min.png`（09:42:05、SIGUSR1、md5 0c8ce7f7…）
- `vmm_research/external/images/win-e0/shot-bench-5min.png`（09:46:18、SIGUSR1、md5 71893fbc…）
- `vmm_research/external/images/win-e0/shot-bench-final.png`（停止時に VMM が書いた shot.png の複写、md5 8ee33c39…）
- 画像の中身の確認は未了（ルールに従い、画像検査は sub-agent に頼む）。

## 結論
- **GPU は Secant で使われた。** hw の 5 回とも adapter は Red Hat VirtIO GPU 3D controller で、3D の描画は完了し、status は ok。fill（ALU・塗りが重い場面）は 75.9 fps で、UTM の GPU の健全な起動（約 77 fps）とほぼ同じ。
- **present と tris は UTM より低い。** present は UTM の約 1/3、tris は約 0.45 倍。描画命令が少ない場面ほど、Secant の 3D 経路の往復（ゲストとホストの間の API 転送）が効いていると読む（推定。ホストの trace での確認は未了）。
- **安定。** 5 回の hw は 1〜3 % の幅で、E0 の UTM の 2 回目のような崩れは無し。WARP も 3 回とも安定。
- **WARP の基準が変わった。** E0 当時の Secant の WARP（present 2,200〜2,600、tris 157〜164）より、今回の Secant の WARP は present が約 3.6 倍、tris が約 2.5 倍速い。fill は 0.77 で E0 と同程度。これが vCPU の速さ・ビルドの差・起動の状態のどれかは切り分けていない（推定。E0 の Secant 側の条件は本件と完全には同じでない）。今回の WARP の present と tris は UTM の健全な WARP（C3-boot1）に近い。

## 次の一手
- present と tris の差（GPU 経路の 1 フレームの往復）の内訳を、SECANT_GPU3D_TRACE（ホスト側）で SUBMIT_3D と fence の間隔として見る。
- 同じ計画を WARP だけ、もう一度 E0 の Secant 条件（同じ build）で走らせ、WARP の基準を揃える。
- 2 台目の書き込みディスクの経路（virtio-blk のドライバー、または VirtioFS の viofs ドライバー）を用意すれば、E0OUT 方式（停止前に結果を読める）に戻せる。現状は停止後にしか結果が読めない。
- 画像 3 枚の中身の確認（sub-agent）。

## 未検証事項
- 画面の中身（デスクトップか、計測の窓か）は未確認。
- 劣化した起動（E0 の UTM の 2 回目）が Secant で起きるかは、今回の 1 回では分からない。
- Secant の WARP の基準の変化の原因は未切り分け。
