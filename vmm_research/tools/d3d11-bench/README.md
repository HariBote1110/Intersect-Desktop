# d3d11bench（E0 用 D3D11 ベンチマーク）

Windows 上の Direct3D 11 の描画性能を測る小さな研究用ツールです。
WARP（ソフトウェアラスタライザ）と準仮想 3D GPU ドライバの比較に使います。

- x64 の PE バイナリです。Windows ARM64 ゲストの x64 エミュレーション上で動かす前提です。
- 本ディレクトリは macOS 上で mingw-w64 によりクロスコンパイルするだけで、ここでは実行していません。
- 研究用の使い捨てコードです。

## 計測内容

シーンは次の順で実行します。各シーンは 2 秒のウォームアップ（計測しない）の後、`--seconds` 秒だけ計測します。

| シーン | 内容 |
| :--- | :--- |
| `present` | 画面クリアと `Present` のみ（スワップチェーンの下限コスト） |
| `tris` | 小さな三角形 20,000 個を `DrawInstanced` 1 回で描画。頂点シェーダが `SV_InstanceID` から 200 x 100 の格子上に配置し、定数バッファの回転角で毎フレーム回転。単色ピクセルシェーダ |
| `fill` | 全画面の四角形 16 枚（6 頂点 x 16 インスタンス）をアルファブレンド付きで描画。ピクセルシェーダは 64 回の sin/cos ループ（フィルレート・ALU 律速） |

各シーンで記録する値は次のとおりです。

- `frames`: 計測中に描画したフレーム数
- `fps`: フレーム数を計測時間で割った値
- `median_ms` / `p95_ms`: 1 フレームの所要時間（`QueryPerformanceCounter` 差分、`Present` を含む）の中央値と 95 パーセンタイル
- `cpu_ratio`: 計測区間のプロセス CPU 時間（ユーザー + カーネル）を壁時計時間で割った値。マルチスレッドの WARP では 1 を超えることがあります

計測の終わりには `Flush` と `D3D11_QUERY_EVENT` を使って GPU の完了を待ってから時計を止めます。

## オプション

```
d3d11bench.exe [--warp] [--out PATH] [--seconds N] [--width W] [--height H]
```

| オプション | 既定値 | 内容 |
| :--- | :--- | :--- |
| `--warp` | なし（ハードウェア） | `D3D_DRIVER_TYPE_WARP` で作成する |
| `--out PATH` | `%PUBLIC%\e0\result-YYYYMMDD-HHMMSS[-warp].txt` | 結果ファイルのパス。フォルダは既定パスの場合に作成する |
| `--seconds N` | 10 | シーンごとの計測秒数（0 より大きく 3600 以下） |
| `--width W` / `--height H` | 1280 / 720 | ウィンドウのクライアント領域サイズ（64〜8192） |

デバイスは機能レベル 11_1、11_0、10_1、10_0 の順で作成し、得られたレベルを記録します。
ハードウェアでの作成に失敗した場合は HRESULT を結果ファイルに書いて終了コード 2 で終了します。WARP へは自動で切り替えません。

## 出力形式

結果は UTF-8 のプレーンテキストで、`key=value` の行が並びます。同じ内容を標準出力にも出します。
各シーンの後にファイルへフラッシュするので、途中でクラッシュしても途中までの結果が残ります。

主な行は次のとおりです。

```
run_started=2026-11-29T12:00:00
run_mode=hardware
process_arch=x86_64
native_machine=0xaa64
os_version=10.0.26100
adapter=(アダプタ名、UTF-8)
vendor_id=0x....
device_id=0x....
dedicated_video_memory_mb=...
shared_system_memory_mb=...
feature_level=11_1
swap_effect=flip_discard
scene.present.frames=...
scene.present.seconds=...
scene.present.fps=...
scene.present.median_ms=...
scene.present.p95_ms=...
scene.present.cpu_ratio=...
(tris, fill も同じ形式)
status=ok
```

- `native_machine` は `IsWow64Process2` で取得し、取得できない場合は `unavailable` と出します。`0xaa64` が ARM64 です。
- フリップモデルのスワップチェーン作成に失敗した場合は `DISCARD` にフォールバックし、`swap_effect=discard` と `swap_flip_hresult=` を記録します。
- シェーダのコンパイルに失敗した場合は、`shader_error_begin` と `shader_error_end` で囲んだ位置にコンパイラのログを書いて終了コード 3 で終了します。
- 異常終了時の `status` は次のとおりです（`hresult` 行を伴います）。`device_create_failed`（2）、`swapchain_failed`（4）、`render_failed`（5、`device_removed_reason` を併記）、`aborted`（6、ウィンドウを閉じた場合）。

終了コード: 0 は正常終了、1 は引数またはファイルの誤り、2 はデバイス作成失敗、3 はシェーダ失敗、4 はスワップチェーン失敗、5 は描画実行時の失敗、6 は中断。

## ビルド

macOS（Homebrew の mingw-w64 14.0.0）で次を実行します。成果物は `d3d11bench.exe` です（`.gitignore` で除外）。

```
bash vmm_research/tools/d3d11-bench/build.sh
```

中身は次のコマンドです。

```
x86_64-w64-mingw32-gcc -std=gnu11 -O2 -Wall -municode -mconsole -static -static-libgcc \
    -o d3d11bench.exe d3d11bench.c -ld3d11 -ldxgi -ld3dcompiler_47 -ldxguid
```

- D3DCompile は `libd3dcompiler_47.a` にリンクします（`D3DCOMPILER_47.dll` の import）。`libd3dcompiler.a` も存在しますが、こちらは使いません。
- IID の定義は `libdxguid.a` にあるため `-ldxguid` を付けています（`-luuid` では解決しません）。
- `-static -static-libgcc` により mingw の DLL は不要です。インポートは `d3d11.dll`、`D3DCOMPILER_47.dll`、`KERNEL32`、`USER32` と UCRT の API セットのみです。`dxgi.dll` はインポートしません（ファクトリは `IDXGIAdapter::GetParent` で得るため）。

## 注意

- ゲスト上で実行するには `D3DCOMPILER_47.dll` が必要です。Windows 10 以降には標準で入っています。
- `present` の 1 フレーム時間は、`Present` がバッファ待ちでブロックした時間を含みます。vsync は無効（`Present(0, 0)`）です。
- 結果の解釈は、同じホストで WARP と準仮想 GPU を交互に実行して比較する前提です。
