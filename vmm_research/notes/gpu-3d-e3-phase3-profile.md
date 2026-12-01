# E3 フェーズ 3：1 フレームの時間の内訳（計測のみ、製品コードは変えない）

## 目的 / 仮説
- 目的: 3D の経路で 1 フレームの時間がどこに消えているかを、ホストの計測で切り分ける。目標は QEMU の 120〜130 %（present ≥ 3,060、tris ≥ 2,030、fill ≥ 93 fps）。最適化の前に、ホストの GPU・Metal・VMM の各スレッドの占有を測る。
- 仮説 A（fill）: fill（12.3 ms/フレーム）は GPU（Metal 実行）で律速している。
- 仮説 B（present・tris）: GPU は余っていて、ホストの CPU（Metal の送信、フェンスの往復、VMM の GPU スレッド）が律速している。
- 棄却の条件: fill の GPU 占有が 50 % 未満なら A を棄却。present の GPU 占有が 50 % を超えるなら B を棄却。

## 環境
- ホスト: Apple M4、macOS 26.6.2。計測中の負荷平均は 10〜15（`uptime`、3 回のブートの間に確認）。他のジョブ（別作業者のビルドと API 取得）が同じ Mac で動いていた。
- 版: 凍結バイナリ `results/secant-p3/secant-40fc340`（40fc340 の release）。ただし `.build` のコピーは hypervisor の entitlement が無く、`hv_vm_create` が 0xfae94007 で失敗した。そこでこの複製だけを `Packaging/secant.entitlements` で ad-hoc 署名し直した（コードは同じ。署名前の SHA-1 は ce6c7a4…、署名後は f7cf373…）。
- ゲスト: win-e0（Windows 11 arm64 26300、viogpu3d）。`--cpus 4 --memory-mib 8192`、`--virtio-gpu 1920x1080 --virtio-gpu-3d --gpu-boot-framebuffer`。
- ベンチ: e3p2-1.iso の d3d11bench（hw のみ、1280×720、各場面 2 s の慣らしの後 10 s、fill 16 枚、5 回）。結果の書き出し先はゲストの `C:\e0\out\e3p2-1`（ディスクイメージ内）。共有フォルダーには書かない。

## 手順
1. 計測の仕組み（`vmm_research/tools/gpu-profile/`、コミットする）
   - `p3-boot.sh <tag>`: 凍結バイナリで起動し、監視 `p3_watch.py` を付ける。終了後にディスクイメージを読み取り専用で開き、`C:\e0\out\e3p2-1` を取り出す。正常終了の時だけ efi-vars の退避を消す。
   - `p3_watch.py`: 監視の本体。VMM のログに出る `exported blob_id=… 1280x720 (ctx C)` の行（`virgl_render_server[PID]`）を、各ベンチ実行の開始（T）とみなす。swapchain の書き出しは、2〜5 回目の実行開始から約 1 s 後に出た（ホストとゲストの時計はほぼ同じとみなした。1 回目は初期化のため約 6 s 後）。場面の計測区間は T+1.5〜11.5（present）、T+13.5〜23.5（tris）、T+25.5〜35.5（fill）と見積もった（実行ファイルの end_tick から逆算）。
     - 2 回目の実行: `sample` で secant と描画サーバー（render）を present（T+4、6 s）、tris（T+16）、fill（T+28）に取る（boot2）。
     - 3〜4 回目: `xctrace record --template "Metal System Trace" --attach <render pid> --time-limit 8s` を present（boot3 の 2 回目）、tris（boot3 の 3 回目）、fill（boot2 の 4 回目）に掛ける。
     - 5 回目: `sample` を boot3 で再度取る（再現の確認）。
     - CPU の時系列（top の瞬間値、ps の累積）を 3〜4 s おきに記録する。
   - `analyze_sample.py`: `sample` の呼び出し木から、スレッドごとの「能動」占有（葉が待ち（psynch・kevent・poll・recvmsg・workq の待ち等）でない割合、hv_trap は vCPU の guest 実行として別に数える）を出す。
   - `analyze_gpu_intervals.py`: `xctrace export` の `metal-gpu-intervals` を読み、プロセスごとに GPU の占有（区間の和集合）を出す。
2. ブートの回数: 3 回（boot1-nosample、boot2、boot3）。予算 4 回のうち 3 回を使った。
   - boot1 は監視が働かなかった。最初の監視は共有フォルダーを見ていたが、ベンチの結果はディスク内にしか書かれない。ベンチ自体は正常に 5 回走り、結果は取り出した（`results/secant-p3/boot1-nosample/`）。サンプルは取れていない。
3. 結果は `vmm_research/external/e0-downloads/results/secant-p3/` に置いた（git 管理外）。`.trace` は書き出し後に削除し、書き出した XML は残した。

## 結果

### 1. 場面ごとの fps（ブート別、各 5 回）
「（s）」は sample を付けた回、「（x）」は xctrace を付けた回。付けていない回が素の値。

| ブート | 場面 | 1 回目 | 2 回目 | 3 回目 | 4 回目 | 5 回目 |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| boot1-nosample | present | 204 | 198 | 755 | 797 | 1,985 |
| boot1-nosample | tris | 125 | 501 | 1,271 | 1,289 | 1,465 |
| boot1-nosample | fill | 58.0 | 54.4 | 74.0 | 72.4 | 73.9 |
| boot2 | present | 1,967 | 1,796（s） | 1,982 | 2,054 | 1,279 |
| boot2 | tris | 1,499 | 1,367（s） | 1,474 | 921 | 1,241 |
| boot2 | fill | 73.2 | 73.5（s） | 72.3 | 52.5（x） | 67.4 |
| boot3 | present | 1,948 | 1,520（x） | 1,888 | 1,635 | 2,053（s） |
| boot3 | tris | 1,515 | 1,171（x） | 1,142 | 1,360 | 1,465（s） |
| boot3 | fill | 74.2 | 70.9 | 56.4 | 69.7 | 72.7（s） |

- 比較の基準（e3p2-1、静かだった時の値、`gpu-3d-e3-phase2.md`）: present 2,709、tris 1,739、fill 81.2。QEMU（UTM、DXMT）は 2,550 / 1,690 / 77.5。
- 今回の値は基準より present で約 25 %、tris で約 15 %、fill で約 10 % 低い。3 ブートとも負荷平均が 10 以上で、ブートの最初の数回が特に遅い（boot1 の 1〜2 回目は present 200 fps 台）。以下の内訳はこの負荷の下での比（同じブートの中の割合）で読むこと。
- 計測の回（s・x）は、無印の回より 10〜30 % 遅い。sample や xctrace が遅くしている。
- VMM ログの fence 統計（ブート単位、1 回目〜5 回目の合計）:

| ブート | フェンス数 | 中央値 | p90 | 最大 | 安全網のタイムアウト | 取りこぼし |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| boot1-nosample | 198,471 | 288 µs | 1,152 µs | 139 ms | 4（要求待ちなし 0） | 0 |
| boot2 | 311,750 | 256 µs | 576 µs | 61.6 ms | 0 | 0 |
| boot3 | 312,683 | 256 µs | 512 µs | 130.6 ms | 2（要求待ちなし 0） | 2 |

- boot3 の取りこぼし 2 件: 1 件は「poll の前に読めた」（遅れた起床、失われていない）、1 件は「沈黙（読めなかった）」。前回の研究（e3miss、0 件）では出なかった。原因は未確認（次の一手を参照）。

### 2. fill の GPU 時間（xctrace、描画サーバーのプロセス単位）

| 対象 | 窓 (ms) | 描画の GPU 占有 (ms) | 占有 % | 全プロセス占有 % | 書き出したフレーム数 | GPU 時間/フレーム (ms) | 内訳 (ms) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| fill（boot2 の 4 回目） | 4,342 | 3,229 | 74.4 | 79.6 | 258 | 12.5 | Fragment 3,226、Vertex 3 |
| present（boot3 の 2 回目） | 9,224 | 1,066 | 11.6 | 21.1 | 11,346 | 0.094 | Vertex 847、Fragment 219 |
| tris（boot3 の 3 回目） | 8,816 | 3,029 | 34.4 | 42.5 | 7,054 | 0.43 | Fragment 1,980、Vertex 1,049 |

- 「全プロセス」は同じ窓で GPU を使った全部（WindowServer、WebKit.GPU、desktop の compositor を含む）。fill の窓では WindowServer が約 24 %（描画と重なる分）、WebKit.GPU が約 14 % 使っていた（ホストの GPU を取り合っている）。
- xctrace の付いた回は fps が 20〜50 % 下がる。窓の中の「占有 %」はその下がった速さのもの。素の速さでの推定は、フレームあたりの GPU 時間 × 素の fps: fill 74〜91 %（12.5 ms × 73 fps ≈ 91 %、窓の実測 74 %）、tris 約 65 %（0.43 ms × 1,500 fps）、present 約 19 %（0.094 ms × 2,000 fps）。
- fill の GPU の仕事は、ほぼ全部が Fragment（描画の 99.9 %）。label はアドレスだけで、シェーダ名は取れていない。

### 3. 描画サーバーとホストの CPU（sample、5 s の窓、1 コアに対する %）

| スレッド | present | tris | fill |
| :--- | ---: | ---: | ---: |
| 描画サーバー: Metal の CommandQueueDispatch（iokit_user_client_trap、GPU への送信） | 19.4（boot2: 17.3） | 1.8（2.3） | 1.7（0.8） |
| 描画サーバー: npt-ring（イベントの腕を付けるたびの dup・pipe・fcntl・close） | 5.6（4.4） | 4.2（3.9） | 0.9（0.8） |
| 描画サーバー: dxmt-encode | 2.4（2.4） | 1.6（1.5） | 0.7（0.3） |
| 描画サーバー: dxmt-finish | 1.4（1.4） | 1.1（1.3） | 0.3 未満 |
| secant: secant.virtio-gpu.3d（GPU スレッド） | 4.0（4.0） | 3.7（4.0） | 2.4（2.6） |
| secant: vCPU の guest 実行（hv_trap、4 vCPU の合計、3 vCPU 以上の和） | 約 36〜49 | 約 25〜38 | 約 10〜12 |

- 括弧内は boot2 の 2 回目（present・tris・fill）。boot3 の 5 回目（同じ場面）と合う。
- GPU スレッドの中で、`VirtioGPU.readBlobScanout(_:area:)`（`setScanoutBlob` ← `execute3D`）が `_platform_memmove` 60 と `__bzero` 21（5 s の窓で 4,369 サンプル中、約 1.9 %）。SET_SCANOUT_BLOB はフレームごとに 1 回来る（e3p2-1 の計数: SET_SCANOUT_BLOB 11,969 回、RESOURCE_FLUSH 12,010 回）。
- GPU スレッドの `proxy_context_submit_fence`（sendto）は約 0.5 %。
- 描画サーバーの npt-ring の内訳: `npt_event_arm` → `event_fd_dup_wait_fd` → `dxn_event_dup_fd`（pipe、fcntl）と `npt_event_release` → `dxn_event_close`。present では 1 フレームごとに pipe と close が回っている（約 4〜6 % of one core）。
- 制御 FIFO のスレッドが `Control.shouldExit.getter` で 3.5 %（tris、boot2）。GPU の経路の外で、今回の上限には関係しない。

### 4. フレーム単位の時間（ゲスト側、中央値）
- present 0.41 ms（boot2 の 1 回目、fps 1,967 と整合）、tris 0.56 ms、fill 13.4 ms。
- フェンスの作成から完了まで: 中央値 256 µs、present 1 フレーム（約 0.4〜0.5 ms）の半分以上。待ち方（フレームごとに待つか）は未確認。
- notify から GPU スレッドが拾うまでの時間、SUBMIT_3D の CPU 時間、割り込みからゲストまでの時間は、このブートでは直接計っていない（カウンターが無い）。sample の占有から、SUBMIT_3D の GPU スレッド側は 1 フレームあたり約 20 µs（4 % ÷ 2,000 fps）と見積もれる。推定である。

## 結論
1. **fill は GPU 律速（仮説 A を支持）。** 描画の GPU 占有は 74 %（窓の実測）、全プロセスで 80 %。GPU 時間の 99.9 % が Fragment。フレームあたり GPU 時間は 10〜12.5 ms で、フレーム時間 13.4 ms の大半を占める。目標 93 fps はフレーム 10.75 ms 以下で、GPU の仕事を約 20〜25 % 減らす必要がある。VMM の側（送信・フェンス・GPU スレッド）に、その減り方を生むものは見つからなかった。描画は DXMT（Metal）が翻訳したシェーダの実行そのもので、Secant の VMM の外にある。QEMU（UTM）の 77.5 fps と比べると、静かな時の Secant（81.2 fps）はすでに同等。**fill 93 fps は VMM 側の手では届かない見込み**。
2. **present は GPU が余っている（仮説 B を支持）。** 描画の GPU 占有は 11.6 %（全体 21 %）。ホストの CPU が律速: Metal の GPU への送信（iokit trap）が描画サーバーの CPU の約 17〜19 % を占め、イベントの腕の pipe・close が 4〜6 %、フェンスの往復が中央値 256 µs。目標 3,060 fps はフレーム 327 µs 以下で、今のフレーム（約 0.37〜0.5 ms）より 20〜35 % 短い。
3. **tris は GPU が天井に近い（仮説 B は部分的）。** 描画の GPU 占有は traced で 34 %、素の速さの推定で約 65 %。フレームあたり GPU 時間 0.43 ms（Fragment 0.28、Vertex 0.15）。目標 2,030 fps はフレーム 0.49 ms 以下で、GPU 時間が 0.43 ms なら占有 87 %。ホストの CPU は余っているので、tris の目標は GPU 側の仕事を減らすか、フレームの重なりを増やすかの問題。

### 持ち上げ候補（測定値つき、効果は推定）
| 順位 | 候補 | 根拠の数字 | 期待（推定） |
| :--- | :--- | :--- | :--- |
| 1 | present の Metal 送信の回数を減らす（フレームごとの command buffer の数を減らす、まとめて送る） | 描画の CommandQueueDispatch（iokit trap）19.4 % of a core（present） | 半分減れば present +10〜15 % |
| 2 | npt_event_arm の fd の dup・pipe・close をやめ、腕ごとに作り直さない | npt-ring 4〜6 %（present）、tris でも 4 % | +3〜5 % |
| 3 | フェンスの往復（中央値 256 µs）の待ち方を確かめる。待ちを減らすか、次のフレームを先に出す | 256 µs は present の 1 フレームの半分以上 | 大きい可能性があるが未検証（ゲスト側の挙動を見る必要） |
| 4 | SET_SCANOUT_BLOB ごとの readBlobScanout（全画面の memmove と bzero）を、CAMetalLayer の経路では止める | GPU スレッドの約 1.9 %（present） | +2 % 程度 |
| 5 | 計測の環境を静かにする（負荷平均 10 以下、同時の API・ビルドを止める） | 負荷 10〜15 の下で present が 20〜30 % 低い | 速さの上積みではなく、比較の信頼性 |

- 目標への見通し: **present 3,060 は届く可能性がある**（候補 1〜3 が必要で、静かな環境の基準 2,709 からは +13 % が要る）。**tris 2,030 は GPU 側の仕事を減らさないと厳しい**（0.43 ms/フレームの GPU 時間が天井に近い）。**fill 93 は VMM 側では届かない見込み**（GPU 律速、シェーダ翻訳側の問題）。

## 未検証・注意
- SUBMIT_3D の CPU 時間、notify から GPU スレッドまでの時間、割り込みからゲストまでの時間は直接計っていない（推定と sample の占有のみ）。
- xctrace の付いた回は fps が下がる。GPU の占有は窓の中の実測で、素の速さへの換算は「フレームあたりの GPU 時間が変わらない」と仮定した。
- sample の占有は 1 ms の抽出の数で、5 s の窓の誤差は約 ±1 %。ベンチの場面との対応は ±1 s。
- シェーダ・エンコーダの名前は取れていない（xctrace のラベルがアドレスのみ）。
- 3 ブートとも負荷が高く、素の fps は e3p2-1 より低い。比は同じブートの中で読む。
- boot3 で取りこぼし（missed wake）が 2 件出た。前の研究の 0 件とは違う。片方は遅れた起床、片方は沈黙。原因は未確認。
- 凍結バイナリの署名の差（entitlement の欠落）は、起動に失敗した 1 回だけで気付いた。`.build` 側の署名は別途確認が要る。

## 次の一手
1. present の Metal 送信の回数（command buffer と encoder の数）を、描画サーバーのログか Metal のトレースで数える（候補 1 の前提）。
2. npt_event_arm の fd の作り直しを止める案をテストで固定してから試す（候補 2、TDD）。
3. フェンスの待ち方を、ゲストの D3D 呼び出しの側で確かめる（候補 3。ゲストの計測が要る）。
4. 取りこぼし（missed wake、沈黙の 1 件）を再現する。`MissedWakeLog` の計数を、present の負荷で数回の起動で回す。
5. 静かなホストで、present・tris・fill を各 5 回ずつ、同じ凍結バイナリで取り直す（基準の再測定）。
