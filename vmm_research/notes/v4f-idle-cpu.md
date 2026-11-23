# V4f 結果: 暇なときのホストの CPU は、ゲストのネットワークの取得（NCM の受信）の負荷だった

## 目的 / 仮説
- 目的: Windows 11 arm64 のデスクトップが、暇なときにホストの 1.3〜2.3 コアを使う原因を探す（H6 の v4f-perf.md の続き）。目標は release でアイドル 30 % 未満。
- 仮説 A: WFI が trap されず、vCPU が眠らない（EC 0x01 の exit が 0）。
- 仮説 B: ゲストが MMIO をポーリングしている（毎秒約 2,000 の data abort の正体）。
- 仮説 C: ゲストが暇ではなく、ネットワークで何かを受けている。
- 棄却の条件: A は、WFI の exit が 0 でも vCPU が眠っていれば支持されない。B は、data abort の宛先がデバイスのレジスタの繰り返しでなければ支持されない。C は、ネットワークを外して CPU が下がれば支持される。

## 環境
- ホスト: Apple Silicon の Mac、macOS 26（Darwin 25.6.0）
- VMM: 6b6321e（作業ツリーは detached の worktree）。計測用の一時的な trace（VMM_TRACE_IDLE、VMM_TRACE_XHCI、NCM の計数）を入れた release ビルドで測った。trace は残していない（patch は作業ツリーの外）。
- ゲスト: Windows 11 arm64 26300、4 vCPU、4096 MiB、NVMe、USB 入力、USB NCM（`--usb-net`）、ramfb 1024×768。ファームウェアは edk2 の QEMU_EFI。
- ディスク: win-desktop-base-nvme.img と win-desktop-1024-vars.fd を `cp -c` で複製。原本は書き換えていない。
- 起動: `.build/release/vmm --firmware … --vars <複製> --memory-mib 4096 --cpus 4 --nvme <複製> --usb-input [--usb-net] --control-fifo …`。release は `swift build -c release` のあと `codesign -s - -f --entitlements vmm.entitlements`。空のパスワードで約 27 秒でデスクトップに着く。

## 手順
1. trace を入れて release を起動し、毎秒の数字（vCPU ごとの hv_vcpu_run の時間、exit の種類と EC、data abort の IPA の上位 5）を取る。
2. ホストの CPU は、ps の CPU 時間の差から取る（`ps -o %cpu` は寿命の平均なので使わない）。
3. xHCI の BAR のアクセスを VMM_TRACE_XHCI で記録し、data abort の宛先を名前付けする。
4. NCM の受信と送信の計数（NTB の数とバイト数）と、NTB の中身（ペイロードのダンプを解析して IP / TCP の宛先・シーケンス番号）を見る。
5. 比較のため、`--usb-net` を外した release を同じ手順で起動する。
6. ゲストの中では PowerShell の読み取りだけを行った（Get-Process、Get-NetTCPConnection、Get-Counter）。

## 結果

### 1. 毎秒の内訳（release、--usb-net あり、起動から約 260 秒）
| 項目 | 値 |
| --- | --- |
| vCPU ごとの hv_vcpu_run の中の時間 | 82〜98 % |
| exit | ほぼ全部が EXCEPTION（EC 0x24、data abort） |
| EC 0x01（WFI）・VTIMER_ACTIVATED | 0 |
| data abort の上位（毎秒） | 0x3effe00c（xHCI+0x200c）約 1,600〜8,000、0x3effd038（xHCI+0x1038）約 1,200〜6,300、残りは 0x10005xxx（xHCI の初期の位置）の数十〜数百 |

- xHCI の BAR は、起動直後に 0x10000000 へ置かれたあと、Windows が 0x3effc000..0x3f000000 へ割り当て直した。以後の上位の宛先はこの範囲。
- 0x200c は doorbell（DBOFF = 0x2000、doorbell 3 = スロット 3）。書き込みの値は DCI 5（bulk IN）が約 64,000、DCI 2（bulk OUT）が約 39,000（約 2.5 分）。DCI 2 と 5 を持つのは USB NCM だけなので、スロット 3 は NCM と判断した（推定）。
- 0x1038 は Interrupter 0 の ERDP（RTSOFF = 0x1000、0x1000 + 0x20 + 0x18）。約 64,000 回の書き込みで、doorbell とほぼ一対一。NTB 1 個ごとに「doorbell → 転送完了 → ERDP の更新」が回っている。

### 2. NCM の受信（ネットワークあり）
| 時刻（起動からの秒） | 受信の速さ |
| --- | --- |
| 30〜355 s | 約 4〜56 MB/s（平均はおおむね 4〜10 MB/s）。最大 55.8 MB/s |
| 355 s 以後 | ほぼ 0（ゲストの Get-Counter でも 59.6 B/s） |
- 合計の受信は約 2.3 GB。
- ペイロードは、リモートの HTTP（80）と HTTPS（443）から 1494 バイトの TCP セグメント。同じ接続のシーケンス番号は 1440 バイトずつ連続し、重複（再送）は無かった（dump の解析）。
- ゲストの計数（約 270 秒時点）: processor time 82.5 %、DPC 4.3 %、interrupt 2.7 %、受信 12.5 MB/s。プロセスの CPU の合計は 40 秒ほどで、大半はどのプロセスにも計上されない。
- 39 本の確立済み TCP 接続は svchost（PID 9792）が持っていた。上位のプロセスを特定しただけで、どのサービスかは未確認。

### 3. ネットワークを外した比較（release、起動から 214〜264 秒）
| 条件 | 中央値（ps %cpu） | 中央値（CPU 時間の差） | hv_vcpu_run の中の時間 |
| --- | --- | --- | --- |
| --usb-net なし | 0.2 % | 0.7 % | 0.0 %（その秒に返ってきた呼び出しが無い） |

### 4. release のアイドル（主な比較、各 6〜12 点、10 秒間隔）
| 条件 | 測定の時刻（起動から） | 中央値（CPU 時間の差） | 備考 |
| --- | --- | --- | --- |
| --usb-net あり、ダウンロード中 | 210〜260 s | 244 % | rel5（ps 基準は 202 %） |
| --usb-net あり、ダウンロード中 | 200〜260 s | 81 % | rel1（同じ VMM の別の起動） |
| --usb-net あり、ダウンロード終了後 | 647〜757 s（12 点） | 7.0 %（ps 基準 8.5 %） | rel7、同じ VMM |
| --usb-net なし | 214〜264 s（6 点） | 0.7 % | 比較用 |
- H6 の数字（release 233 %、debug 127 %）は、ダウンロードの最中の時刻を測ったものに当たる。debug は今回は測っていない。

### 5. exit の要約（VMM の停止時、全期間）
| 実行 | 時間 | data aborts | hvc | sysreg | vtimer | wfi/wfe |
| --- | --- | --- | --- | --- | --- | --- |
| H6 release | 863.2 s | 2,009,538 | — | — | 0 | 0 |
| rel7（今回） | 775.8 s | 1,934,900 | 32 | 7 | 0 | 0 |

### 6. ゲストの確認（release、rel7）
- 時計: ゲストの Get-Date は 13:29:54.036 → 13:30:27.333（33.3 秒）。ホストの時計では 33 秒。タイマー割り込みは届いている。
- Explorer: win+e で開き、中身が描画された。OneDrive の案内が出たが、応じていない。

## 結論
- **棄却: 仮説 A（WFI が trap されず眠らない）。** 眠っている。ネットワークを外した実行では、アイドルの間に vCPU の exit が 0 で、hv_vcpu_run の中の時間も 0 だった。trace は返ってきた呼び出しの時間だけを足すので、0 % は呼び出しが戻らなかったこと、つまり vCPU のスレッドが HVF の中で止まっていることを示す。WFI の exit が VMM に届かないのは、HVF が WFI を内部で処理しているためと読む（UNVERIFIED: HVF の仕様は未確認、観測と整合する）。vtimer の exit が 0 なのも、ゲストの使うタイマーが HVF から GIC へ直接届くためと読む（UNVERIFIED）。
- **棄却: 仮説 B（MMIO のポーリング）。** 毎秒の data abort は、xHCI の doorbell と ERDP の更新で、USB NCM の受信のための NTB 1 個ごとの処理。ポーリングではない。
- **支持: 仮説 C（ネットワーク）。** 暇なときの CPU は、ゲストが約 2.3 GB を HTTP/HTTPS で取得している間の負荷。取得が終わると、同じ VMM でアイドルは約 7 % になる。ネットワークを外すと 0.7 %。
- したがって VMM の欠陥は見つからなかった。コードは変えていない。目標の「アイドル 30 % 未満」は、ダウンロードの後には満たす（7 %）。ダウンロードの最中は満たせない。取得そのものはゲストの仕事で、VMM が減らせる部分（exit の数は毎秒約 2,000、1 回の VMM の処理はわずか）では説明できない。
- 未確認: ダウンロードの中身と、それを始めた Windows のサービス（Windows Update、配信の最適化、ストアのどれか）。svchost（PID 9792）の特定まではしていない。

## 次の一手 / 未検証事項
- ダウンロードの発生源を、ゲストの中で特定する（サービスの一覧、Windows Update のログ）。ゲストの設定は変えない方針で、読むだけにする。
- 取得の量を VMM 側で減らすことは、ネットワークの挙動を変えるので、やるなら別の課題にする。
- debug ビルドのアイドルは未測定（H6 の 127 % が取得の最中の値と読める）。
- HVF が WFI を内部で処理する仕様は、公式文書で確かめていない。
