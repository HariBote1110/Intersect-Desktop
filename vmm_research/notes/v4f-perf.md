# V4f 結果: Windows 11 デスクトップの性能の下見（debug と release）

## 目的
Windows 11 arm64 のデスクトップが「まともに使える」速さか、起動・暇なときのホスト CPU・ゲスト内の測定・体感で下見する。

## 環境
- ホスト: Apple Silicon の Mac、macOS 26（Darwin 25.6.0）
- VMM: Secant Engine f84c9bc（debug は run-firmware.sh、release は `swift build -c release` を codesign して直接起動）
- ゲスト: Windows 11 arm64 26300、4 vCPU、4096 MiB、NVMe、USB 入力、USB NCM、ramfb 1024×768
- ディスク: win-desktop-base-nvme.img を `cp -c` で複製

## 結果
| 項目 | debug | release |
| --- | --- | --- |
| TianoCore のロゴ | 約 6 s | 約 4 s |
| Windows 起動の回転 | 約 17 s | 約 11 s |
| サインイン画面 | 約 24 s | 約 16 s |
| デスクトップとタスクバー | 約 27 s | 約 26 s |
| 暇なときのホスト CPU（瞬時値の中央値） | 127.5 % | 233.5 % |
| exit（停止時の累計） | data aborts 2,015,591 / 1128.6 s、wfi/wfe 0、vtimer 0 | data aborts 2,009,538 / 863.2 s、wfi/wfe 0、vtimer 0 |
| PowerShell の繰り返し 300 万回 | 8.81 s | 5.76 s |
| 512 MiB の書き込み | 2.18 s（約 235 MiB/s） | 1.48 s（約 346 MiB/s） |
| スタートメニュー（クリック） | 1 s 以内 | 1 s 以内 |
| エクスプローラー（Win+E）の中身 | 約 3〜4 s | 約 2〜2.5 s |
| shutdown から VMM 終了 | 8.0 s | 6.0 s |

- 秒数は撮影の間隔のため ±1〜3 s。
- WinSAT は管理者なしで走るが、スコアは全部 0（RDTSC/QPC の警告）。
- 外への curl（speedtest.tele2.net）は両方とも接続失敗。以前の example.com への HTTP 200 とは別の宛先。原因は未確認。
- 単独の `key win` ではスタートが開かない。win+r と win+e は効く。

## 結論
- 起動と操作の体感は使える範囲。
- **一番の問題は暇なときの CPU。** 4 vCPU が 1.3〜2.3 コアを回し続ける。wfi/wfe と vtimer の exit が全期間で 0 で、vCPU が一度も眠っていない。data abort は毎秒約 2,000。
- release の方が暇な CPU が高い。

## 追記（H9）
- 暇なときの CPU の高さは、ゲストが USB NCM 越しに約 2.3 GB を取得していた負荷だった（v4f-idle-cpu.md）。取得の後は release で約 7 %、`--usb-net` なしで約 0.7 %。WFI は HVF の中で眠るため exit に出ない。上の「一番の問題」は VMM の欠陥ではない。

## 次の一手
- 暇なときの CPU の原因を調べる（WFI の exit が来ない理由、毎秒 2,000 の data abort の宛先）。
- 単独の Win キー、外への接続の失敗は小さい課題として残す。
