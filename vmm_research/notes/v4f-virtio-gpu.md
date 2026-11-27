# V4f 結果: virtio-gpu を作り、Windows の viogpudo を動かしたが、画面の更新が止まる

## 目的
ramfb の 1024×768 の上限を越えるため、virtio-gpu（2D）を作り、Windows 11 arm64 に virtio-win の viogpudo を入れて大きな解像度にする。

## 環境
- Secant Engine main（c0490d1〜ae653db）、Windows 11 arm64 26300、4 vCPU、4096 MiB、NVMe、USB 入力
- virtio-win 0.1.302（viogpudo\w11\ARM64）

## 作ったもの（main に取り込み済み）
- `--virtio-gpu [WxH]`: PCI slot 4、class 0x038000、subsystem 0x1100（0x0010 だと edk2 が束縛しない）。
- TRANSFER_TO_HOST_2D は QEMU と同じ意味（offset が矩形の起点、行ごとに stride）。
- ramfb は常に公開し、GPU の走査出力に転送が届いてから撮影と窓を GPU に切り替える（`hasScanoutContent`）。
- virtio-pci に MSI-X（BAR0 32 KiB、0x4000 表、0x5000 PBA）。MSI-X が無いと viogpudo は初期化に失敗し、Windows が IRQL_NOT_LESS_OR_EQUAL で止まった。
- 4 GiB 以上のメモリで virtio の queue アドレスの上位 32 ビットを捨てていた不具合を修正（virtio-blk にも効く）。

## 結果
- edk2: 1920×1080 で描画できる。
- Windows: viogpudo は bugcheck なしで入り、DRIVER_OK まで進み、GPU の走査出力（1024×768）で描かれる。
- ただし、最初の 8〜18 秒のあと、OS からの present が約 60 秒に 1 回（時計の更新と思われる）しか来なくなる。
  - 入力は届いている（停止中に盲目で `shutdown /s /t 0` を打つと 17 秒後に電源が切れた）。
  - 新しい窓が開くと present がまとめて来るが、マウスの移動、文字入力、カレットの点滅では来ない。
  - カーソルの queue は有効化されるが、一度も使われない。

## 棄却した仮説（VMM 側）
| 仮説 | 根拠 |
| --- | --- |
| 割り込みの喪失、キューの滞留 | 全 notify で avail と used が一致し、完了ごとに MSI が出て GIC が受理（H12） |
| fence | Windows の要求は flags=0 のみ（H12） |
| 同期完了（notify の書き込み中に MSI） | 別スレッドで 0/1/16 ms 遅らせても同じ 60 s の周期（H13） |
| NO_INTERRUPT による抑止 | 抑止されたのは edk2 の段階だけ。Windows の段階の完了 246 件はすべて MSI を送った（H13b/c） |
| 記述子の枯渇 | head は 20/22 を再利用、リングは埋まらない（H13c） |
| 入力が届かない | 盲目の shutdown が効いた（H13d） |
| ゲストの spin、IPI の詰まり | 停止中は全 vCPU が WFI で眠り、GIC に保留なし（H12b） |

## 結論
- VMM 側の欠陥は、測った範囲では見つからない。
- （訂正 2026-11-27）RHEL-114593 は画面が固まる報告ではなく、win11 aarch64 で解像度を変えられないという報告だった。同じ症状の公開報告は見つかっていない。原因は下の「2026-11-27 追記」を参照。
- 当面、Windows は ramfb（1024×768）で使う。`--virtio-gpu` は残すが、既定では付けない。

## 次の一手 / 未検証
- 新しい virtio-win（0.1.302 より後）が出たら試す。
- ramfb で 1024×768 を越えるには、QemuRamfbDxe のモードの一覧を増やした edk2 を作る必要がある（ArmVirtQemu の自前ビルド）。

## 2026-11-27 追記: 原因は Windows が画面を 2 枚にしていたこと（仮説を支持）

### 仮説
viogpudo を入れても、Windows は起動時の画面（ramfb、GOP の framebuffer）に標準の表示ドライバー（BasicDisplay）を動かしたままにする。その結果、画面が 2 枚になる。デスクトップの主画面は BasicDisplay の側で、virtio-gpu は拡張された 2 枚目になる。Secant の窓と `--screenshot` は、virtio-gpu に内容が届くとそちらを映すので、ほとんど変化のない 2 枚目を見ていた。

### 手順（Haiku が実施。scratchpad の h19-results/gp1-*, gp2-*）
- h19-s-prep の複製、`--virtio-gpu`、virtio-win 0.1.302 の viogpudo（oem2.inf、PCI\VEN_1AF4&DEV_1050）。
- 画面の一覧は `[System.Windows.Forms.Screen]::AllScreens`。更新の有無は、1.5 s ごとの SIGUSR1 の画面保存（virtio-gpu の走査出力。main.swift:1313）を shasum で比べた。ゲストの中では、1 s ごとに 1 行を出す `cmd /k` を表示しておく。
- BasicDisplay は PnP の Display ノードではなくサービスとして動いている（`pnputil /enum-devices /class Display` は virtio の 1 件のみ）。`sc stop` はできない（1052）ので、`sc config BasicDisplay start= disabled` のあと再起動した。

### 結果（gp2、どちらも再起動の後、同じ操作）
| 条件 | 画面 | 40 枚中、前と変わった数（/39） | 最後の画面 |
|---|---|---|---|
| BasicDisplay あり | 2 枚（DISPLAY1 主画面 0,0、DISPLAY2 1024,0、各 1024×768） | 23 | cmd の窓は黒い箱で、文字が出ていない |
| BasicDisplay を無効 | 1 枚（DISPLAY1 主画面） | 39 | cmd の窓に「tick 57」まで出ている |

- 各条件 1 回ずつ。画面の数の違いは BasicDisplay を止めたことの結果であり、別の変数ではない。
- 結論: **仮説は支持**。VMM 側の欠陥ではない。BasicDisplay が 2 枚目の画面を作らなければ、virtio-gpu には普通に present が届く。

### 次の一手
- 正攻法: UTM（utmapp/UTM#6332）は、起動時の framebuffer を virtio-gpu の PCI BAR の中に置いて同様の問題を直した。framebuffer が virtio-gpu の BAR の中にあれば、Windows はそれを virtio-gpu と同じ装置の起動画面とみなす。そのため viogpudo が読み込まれると BasicDisplay から引き継ぐと考えられる（推測。Windows の POST device の引き継ぎの仕組みによる）。Secant では、自前の edk2 の ramfb ドライバーと VMM の両方を変える必要がある。
- 簡易策: ゲストで BasicDisplay を無効にする。ただし、viogpudo が動かないときに画面が出なくなるおそれがある。
- 未計測: virtio-gpu の経路の更新の速さ（fps）。今回は 1.5 s 間隔の有無しか見ていない。

## 2026-11-27 追記 2: 起動画面を virtio-gpu の BAR0 に置き、画面が 1 枚になった

### 作ったもの（main には未取り込み）
- VMM（ブランチ gpu-bootfb、disp-path の上）: `--gpu-boot-framebuffer`（`--virtio-gpu` と併用）。
  - virtio-gpu の BAR0 を 16 MiB の起動画面（32 bit、prefetchable）にし、ホストのメモリーを `hv_vm_map` で直接貼る。virtio のレジスターと MSI-X は BAR2 に移す。
  - このモードでは `etc/ramfb` を出さず、`opt/org.secant/gpu-fb`（ramfb と同じ 28 バイトの形式）を出す。
- edk2（ブランチ edk2-gpufb、パッチ 0003）: VirtioGpuDxe は `opt/org.secant/gpu-fb` があるときだけ、BAR0 を直接書ける画面にした GOP（BGRX）を作る。Blt は FrameBufferBltLib で行う。
  - 最初の版は、BAR0 が Device メモリーのまま `dc zva` を実行し、アライメント例外（ESR 0x96000061、FAR = BAR0+0x80）で止まった。BAR0 の GCD 属性を EFI_MEMORY_WC（ArmVirt では Normal Non-cacheable）にして直した。
- 切り分け: 新しいファームウェアを新しいモードなしで使っても、古いファームウェアを新しいモードで使っても、起動した（gp4a、gp4b）。

### 結果（gp6、h19-s-prep の複製、viogpudo 0.1.302）
| 段階 | 画面 | 備考 |
|---|---|---|
| viogpudo の前 | 1 枚（640×480、主画面） | 撮影は真っ黒（下記） |
| viogpudo を入れて再起動した後 | 1 枚（1024×768、主画面） | 表示アダプターは VirtIO GPU DOD の 1 件。BasicDisplay のサービスは RUNNING のまま |
| 1 s ごとに 1 行を出す窓（40 枚） | 39 回中 39 回変化 | 最後の画面に「tick 53」まで出ている |

- **2 枚目の画面はできなかった。** UTM の方法（起動画面を装置の BAR に置く）は Secant でも効いた。

### 残っている問題: viogpudo の前の画面が黒い
- DEBUG 版（gp7）で、黒でない画素を数えた（4 画素おきの標本）: 6 s では 410 / 49152、12 s 以降は 0 で、デスクトップの段階も 0。
- Windows の BasicDisplay は 640×480 と報告している。起動画面を使えず、画面なしで動いている可能性がある（未確認）。
- data abort の回数は、普段の起動と同じくらいだった。
- 次の一手: BAR0 の貼り付けと剥がし、gpu-fb の設定、表示の切り替えをログに出して、Windows が BAR0 を動かしたり、読み書きを止めたりしていないかを見る。

## 2026-11-27 追記 3: viogpudo の前も後も画面が出るようになった（解決）

### 直したこと
- edk2 0003（コミット 286ccd8）: 線形の GOP が `GopMode.FrameBufferBase` / `FrameBufferSize` を設定していなかった（QemuRamfb.c:434-435 では設定している）。値が 0 だと、Windows の起動時の表示と Basic Display は「直接描ける画面がない」とみなし、画面なし（640×480）で動く。ファームウェアの文字は Blt で描くので見えていた。設定したら直った。
- 試して戻したこと: PCI のクラスを 0x030000（VGA）にすると、edk2 の Virtio10Dxe が virtio-vga を QemuVideoDxe に任せるために断り（Virtio10.c:1037-1041）、GOP が作られなかった。ArmVirt には QemuVideoDxe が無い。クラスは 0x038000 のままにした（VMM の 66cb21b / 952f63b で取り消し）。
- VMM（gpu-bootfb 9f6cbdf）: ホストが `hv_vm_map` を断ったときに「貼った」という記録が残り、貼り直さない不具合を直した。BAR0 の貼り付けと剥がし、gpu-fb の受け付け、表示の取り込み元の切り替えをログに出すようにした。

### 結果（gp11 / gp12、h19-s-prep の複製）
| 時点 | 黒でない画素（4 画素おきの標本、gp11） |
|---|---|
| 6 s（ファームウェア） | 410 / 49152 |
| 12 s | 0 |
| 20 s | 15326 |
| 30〜60 s（デスクトップ） | 約 44800（91 %） |

| 段階（gp12） | 画面 | 表示アダプター | 撮影 |
|---|---|---|---|
| viogpudo の前 | 1 枚（Windows は 800×600 と報告） | Display クラスの装置なし（BasicDisplay が動く） | デスクトップ、タスクバー、アイコンが見える |
| viogpudo を入れて再起動した後 | 1 枚（1024×768） | VirtIO GPU DOD の 1 件 | 1 s ごとの窓が 39 回中 39 回変化 |

### 残っていること（未着手）
- viogpudo の前に Windows が報告する解像度（800×600）が、GOP（1024×768）と合っていない。表示はできている。
- 再起動の途中は、直前のデスクトップの絵が残る。Windows のロゴは見えなかった。
- ログの `BAR 0 at 0x0, decoding off` が、Windows の PCI の数え上げの間に何十回も出る。量を減らしたい。
- main への取り込み: disp-path（表示経路の高速化、実際の窓では未確認）→ gpu-bootfb → edk2-gpufb（0003 は fw_cfg のファイルがあるときだけ効く）。既定の SECANT_EFI.fd の作り直しは別に決める。

## 窓で使ったときのカーソルのずれと残像（11-27）

### カーソルのずれ
- 症状: 1080p の窓で、Windows のカーソルが Mac 側の位置より右にずれる（端ほど大きい）。
- 原因: h19-s-prep には viogpudo が入っておらず、Display クラスの装置がない。Windows はデスクトップを **800×600** として扱い、それを 1920×1080 の GOP に縦横比を保って描いていた（左右に 240 px の黒帯）。USB タブレットの 0..32767 は 800×600 のデスクトップに対応し、ホストは 1920×1080 全体に対応させるので、ずれる。ホスト側の計算は正しかった（棄却済み: ホストの換算の誤り）。
- 確かめ方: `serve/d.ps1` を 8766 番で配り、Run から取らせる（Run ダイアログは約 259 文字まで）。FIFO の `move 100 100` は GPU モードでは 1024×768 を基準に換算されるので、800×600 なら (78, 78) と出る。実測も (78, 78)。
- 対処: s-prep の複製 h19-s-user に viogpudo 0.1.302 を pnputil で入れた（最初は 1024×768）。ChangeDisplaySettingsEx で 1920×1080 に変更すると、再起動後も保たれた。`move 100 100` の期待値 (187, 140) に対し、実測も (187, 140)。モードの一覧は 640×480 / 1024×768 / 1920×1080。
- 注意: UAC は Enter から 10〜12 秒後に出る。既定のフォーカスは「いいえ」。

### 残像
- 原因: 5777ded で画像を手で作った子の CALayer に移した結果、`contents` を差し替えるたびに暗黙の 0.25 秒のクロスフェードがかかっていた。
- 対処（gpu-bootfb の d72430a〜455d3e9）: `DisplayImageLayer.make()` で actions を NSNull にした。代入も setDisableActions で囲んだ。`LatestFrameSlot` で、メインキューに積むフレームを最新の 1 枚にまとめた。ユーザーが窓で確かめ、残像は消えた。

### スクロール（11-27）
- 高解像度ホイール: タブレットのレポート記述子に Resolution Multiplier（Physical Max 120）を、縦（GD Wheel）と横（AC Pan）に一つずつ足した（記述子は 140 バイト。入力レポートは 8 バイトのまま）。Windows は起動時に GET_REPORT(Feature)、続いて SET_REPORT(Feature) で 0x05 を書く。
- 落とし穴: Windows はこの 1 バイトを **IDT（Immediate Data）** の Data Stage TRB で送る。xHCI が IDT を見ずに parameter をアドレスとして読んでいたので、データ段が空になっていた。Normal TRB の OUT にも同じ誤りがあった。直した後は `[v2] usb tablet: resolution multiplier wheel=120 pan=120` が出る。
- 送る量: 12 pt で 1 ノッチ（120 単位）。倍率が有効なときは慣性スクロールも通す。
- 反発: 縦のジェスチャーに横の量が 25〜60% 混ざっていた（例: 縦 -1460 単位に対し横 +420 単位）。ホストからは逆向きの量を送っていなかった。動き始めの 4 pt で向きを決めて縦または横に固定する（2 倍の比で判定）と、反発は消えた（ユーザーが確認）。
- 診断用の環境変数: `VMM_TRACE_SCROLL=1`（イベントごとの段階・量・送った単位・レール）、`VMM_TRACE_TABLET=1`（タブレットへの制御要求）。
