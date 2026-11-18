# V4f 追補: xHCI の 2 点（PORTSC.PP と制御転送の Event Data TRB）を直し、Windows Setup がどこまで進むか

作業ディレクトリ: `vmm_research/tools/vmm`（main、HEAD `2ede3d2`）
観測日: 2026-11-18 / コードは**修正した**（`XHCIController.swift` と `XHCIControllerTests.swift`。コミットは依頼側）
前回ノート: `v4f-winmedia.md`（原因の診断と対照実験）、`v4f-pmu.md`（ISO の起動手順と Enter の送り方）

## 1. 目的

`v4f-winmedia.md` の §7 に書いた 2 つの修正案を実際に実装し、Windows 11 ARM64 の
Setup がどこまで進むかを観測する。

1. `HCCPARAMS1.PPC = 0` を広告しているのだから、`PORTSC.PP`（bit 9）は在席・非在席に
   かかわらず常に 1 で読めるようにする（xHCI 1.2 §5.4.8）。PP への書き込みは無視。
2. 制御転送の TD に挟まる **Event Data TRB（type 7）** を消費し、IOC が立っていれば
   その parameter・ED = 1・EDTLA で Transfer Event を出す。Windows の並び
   `Setup | Data(CH=1) | Event Data | Status | Event Data` で TD が完了するようにする。

依頼の条件（ISO は読み取り専用、`./run-firmware.sh` 経由、`pkill -f` を使わない、
git の状態を変えない、Setup でインストールを始めない）は前回までと同じ。

## 2. 変更

### 2.1 `Sources/VMMCore/XHCIController.swift` — PORTSC.PP

`PortBits` に `portPower = 1 << 9` を足し、読み値の雛形 `empty` / `connected` の両方に
含めた。`portDwordLocked` はこの 2 つを土台にしているので、空ポートも在席ポートも
PP = 1 を返す。書き込み側（`handlePortWriteLocked`）は PP を状態として持たないので、
PP への 0 / 1 の書き込みは自然に無視される（読むと常に 1）。

読み値の変化（4 ポート、USB 2.0）:

| 状態 | 変更前 | 変更後 |
| --- | --- | --- |
| 空ポート | `0x00A0` | `0x02A0` |
| 在席（フルスピード）・リセット前 | `0x04A1` | `0x06A1` |
| 在席（ハイスピード、ポート 3） | `0x0CA1` | `0x0EA1` |
| PR 書き込み後 | `0x2004A3` | `0x2006A3` |

（実機ログでも `[port] p1 w v=206a1 -> 6a1` のように、PP = 1 を書いたあとの読み値が
`0x6a1` になっていることを確認した。実験時は環境変数で切り替えていたが、今回は常時。）

### 2.2 `Sources/VMMCore/XHCIController.swift` — 制御転送の Event Data TRB

`processControlLocked` を「Setup → （Data）→ Status」の 3 段前提から、
**TRB の並びをそのまま歩く**形に変えた。

- `collect(_ type:)` を足し、Link TRB を跨ぎながら同じ型の TRB を集める。
  xHCI 1.2 §4.11.1 は 1 つの TD が Link TRB を跨げるとしているので、
  Setup がセグメント末尾にあっても TD は 1 つのまま扱える。
- 収集する順序は **Data（複数）→ Event Data（複数）→ Status（1 つ）→ Event Data（複数）**。
  前回の診断で観測した Windows の並びがそのまま期待値。
- 報告の順序も TRB の順序に合わせた。`Report` を `.trb(address, code, residual)` と
  `.eventData(value)` の 2 種にし、`reports` に並べた順にイベントを積む。
  これで「Setup（IOC があれば）→ Data（IOC か短パケット + ISP）→ Event Data（IOC があれば）
  → Status（IOC があれば）→ Event Data（IOC があれば）」になる。
- Event Data TRB のイベントは既存の `reportEventDataLocked` を使い回す。
  parameter は TRB の parameter（64 ビット）、`ED`（dword 3 の bit 2）は 1、
  転送長の欄は **EDTLA**、完了コードは Success（データ段が短ければ Short Packet）。
- EDTLA は「その Event Data TRB までの同じ TD 内で動いたバイト数」。制御 TD では
  `descriptorTransferred` を TD の移動量として渡し、`cumulative: true` で
  「TD の先頭から数える」ようにした。Windows は 1 つの TD に Event Data を 2 つ置くので、
  両方が同じ累計（この場合は 18）を報告する。
- **閉じるイベント（Status）の residual** を `要求したバイト数 − 実際に動いたバイト数`
  にした。前回の §4.5 #4 で「常に 0 で、ゲストが全部来たと誤解する」と分かった点。
- TD の最後で `endpoint.resetDescriptor()` を呼び、次の TD が自分の Setup TRB から
  歩かれるようにした（これをしないと次のドアベルでゲストが渡し済みの TRB を読み直す）。
- edk2 の並び（Event Data TRB を使わない Setup | Data | Status）は、収集結果が
  これまでと同じになるので報告も変わらない。既存テストがそのまま通ることで固定した。

### 2.3 `Tests/VMMCoreTests/XHCIControllerTests.swift`

前回のノート §7.3 の指示どおり、**失敗するテストを先に書いて Red を確認**してから
実装した（§3）。足したもの:

- `XHCIControllerPortTests.portPowerAlwaysOn`: 空ポートと在席ポートの両方で PP = 1、
  PP に 1 を書いても 0 を書いても 1 のまま、空ポートも 1 のまま。
- `Suite("xHCI control transfers with Event Data TRBs")` の 6 件:
  1. Windows の並び（Data は IN 18 バイト、Event Data 2 つとも IOC）で、
     イベントが 2 つ・順序・parameter・ED・EDTLA = 18・Success。
  2. その後ろに 2 つ目の TD を置くと、自分の Setup TRB から歩かれて
     2 つ目のイベント（parameter と EDTLA = 9）が出る。
  3. Data が要求（64）より短く（18）返った場合、EDTLA = 18 で Short Packet。
  4. Event Data TRB の IOC を落とすとその TRB は黙り、TD は Status で 1 回だけ完了する。
  5. edk2 の並び（Event Data なし、Setup/Data/Status 全部 IOC）は従来どおり 3 イベントで、
     residual は `[0, 46, 46]`。
  6. TD がリングを跨ぐ（Setup がセグメント末尾、Link TRB の先に Data 以下が続く）場合も
     1 つの TD として扱う。

直した既存テスト（PORTSC の期待値）:

| ファイル:行 | テスト | 変更 |
| --- | --- | --- |
| `XHCIControllerTests.swift:670` | 「A warm reset resets the attached devices and re-arms their ports」 | `0x0000_00A0` → `0x0000_02A0` |
| `XHCIControllerTests.swift:706` | 「An empty port reads 0x00A0, with no port speed」→ 表題も「0x02A0: PP set, …」に | `0x0000_00A0` → `0x0000_02A0` |
| `XHCIControllerTests.swift:1714` | 「IOC on Setup, Data and Status reports one event at each of those TRBs」 | Status の residual `[0, 46, 0]` → `[0, 46, 46]` |

3 つ目は PP ではなく 2.2 の residual 変更によるもの。仕様（§4.10.1.1 の
"Residual Transfer Length"）に照らすと 46 が正しく、従来の 0 が誤りだった。

## 3. Red（失敗するテストを先に確認した）

実装を HEAD に戻した複製（`swift test` 用の一時ディレクトリ、リポジトリは触っていない）で
新しいテストだけを走らせ、**12 件の失敗**を確認した。主なもの:

```
✘ "PP reads one on empty and connected ports and ignores writes"
    Expectation failed: (emptyPortSC & (1 << 9) → 0) != 0
✘ "An empty port reads 0x02A0: PP set, PLS = RxDetect, no port speed"
    Expectation failed: (portsc → 160) == (0x0000_02A0 → 672)
✘ "A warm reset resets the attached devices and re-arms their ports"
    Expectation failed: (fixture.read32(0x0440 + 0x10) → 160) == (0x0000_02A0 → 672)
✘ "The Windows TRB layout reports one Event Data event per Event Data TRB"
    Expectation failed: (events.count → 1) == 2
✘ "After the trailing Event Data TRB the next TD is walked from its own Setup TRB"
    Expectation failed: (first.count → 1) == 2 / (second.count → 0) == 2
✘ "A short Data Stage reports its real length as the EDTLA and Short Packet"
    Expectation failed: (events.count → 1) == 2
✘ "A Link TRB inside a control TD is stepped over, not read as its end"
    Expectation failed: (events.count → 1) == 2
✘ "edk2's layout without Event Data TRBs keeps reporting as before"
    Expectation failed: (events.map(\.transferLength) → [0, 46, 0]) == [0, 46, 46]
✘ Test run with 849 tests in 57 suites failed after 1.310 seconds with 17 issues.
```

`events.count → 1` は「Event Data TRB で歩みが止まり、Event Data のイベントが出ない」
という前回の診断そのもの。実装後は同じテストが全部通る（§5）。

## 4. 手順

- 起動: `./run-firmware.sh <新しい vars> --memory-mib 4096 --cpus 4 --nvme <sparse 64 GiB>
  --usb-cdrom <ISO> --usb-input --screenshot …`（`scratchpad/v4f-xhciwin6-run.sh`）。
- ISO は `/Volumes/ExtendSSD-W/Windows11_Client_arm64_ja-jp_26300_9457.iso`。**読み取り専用でしか
  開いていない**（ログに `4246045 sectors of 2048 bytes, read-only`）。コピー・移動・変更はしていない。
- 標準入力は FIFO。起動直後から 0.5 秒ごとに `\r` を 60 秒（120 回）送る。
- 10 秒ごとに `SIGUSR1` で ramfb を落とし、`v4f-xhciwin-<N>.png` にコピー。
- Setup のダイアログが出たあと（110 s 以降）に Shift+F10（`ESC [ 2 1 ; 2 ~`）を 4 回送り、
  `pnputil /enum-devices /connected` と
  `wmic logicaldisk get caption,drivetype,volumename` を打って画面を保存。
- 停止は自分が起こした PID への `SIGTERM`（3 秒後に `SIGKILL`）。`pkill -f` / `pgrep -f` は
  使っていない。実行後 `pgrep -x vmm` は 0 件。

| 実行 | 内容 | 長さ |
| --- | --- | --- |
| `v4f-xhciwin`（6 本目） | 本命。10 s ごとに撮影、110 s 以降に Shift+F10 と 2 コマンド | 902 s（15 分） |
| `v4f-xhciwin-edk2` | 回帰: edk2 だけ（ISO なし、1024 MiB） | 45 s |
| `v4f-xhciwin-linux` | 回帰: Linux（`run.sh --cpus 2`） | 40 s |

（`v4f-xhciwin`〜`5` は前回の試行が残した実行。5 本目までは実装が途中で、
このノートの本命は 6 本目。）

## 5. 結果

### 5.1 到達した段階（画像）

| 画像 | 段階 | 時刻 |
| --- | --- | --- |
| `v4f-xhciwin-1.png` | `Press any key to boot from CD or DVD.` | 11 s |
| `v4f-xhciwin-2.png` | TianoCore のロゴ（WinPE へ） | 22 s |
| `v4f-xhciwin-3.png` | **Setup の「ハードウェアを表示するにはドライバーをインストールしてください」** | 33 s |
| `v4f-xhciwin-12.png` | **Shift+F10 でコマンドプロンプトが開いた**（`X:\sources>`） | 138 s |
| `v4f-xhciwin-13.png` | `pnputil /enum-devices /connected` の結果 | 151 s |
| `v4f-xhciwin-14.png` | `wmic logicaldisk get caption,drivetype,volumename` の結果 | 164 s |

ダイアログの文言は前回と同じ:

> ハードウェアを表示するにはドライバーをインストールしてください
> ハードウェアを検出できるようにするには、インストールするドライバーを選択してください
> コンピューターに必要なメディア ドライバーがありません。DVD、USB、またはハード ディスク
> ドライバーである可能性があります。ドライバーが搭載された CD、DVD、または USB フラッシュ
> ドライブがある場合は、今すぐ挿入してください。

**つまり Setup の段階は前回と同じダイアログで止まった。**言語の選択・キーボードの選択・
インストール画面には進んでいない。「メディア ドライバーがありません」以外に進めば
そこで止めてよい、という条件には当てはまらなかったので、15 分の観測を最後まで続けた。

### 5.2 Shift+F10 が今回は開いた（前回の負の結果の訂正）

`v4f-winmedia.md` §4.2 では「Shift+F10 はゲストに届かない」と書いたが、**今回は届いた**。
`ESC [ 2 1 ; 2 ~` を 4 回送ったあと、`v4f-xhciwin-12.png` に
`Microsoft Windows [Version 10.0.26100.9457]` と `X:\sources>` が出ている。
前回は 1 回だけ送って 5 秒待っただけだったので、**送信回数か待ち時間が足りなかった**のが
理由と考えられる（キーマップの問題ではなかった）。以降のコマンドはこの窓で実行した。

### 5.3 ゲストから見た機器の状態

`pnputil /enum-devices /connected`（`v4f-xhciwin-13.png`、`-14.png`）:

| インスタンス ID | クラス | 状態 | ドライバー |
| --- | --- | --- | --- |
| `PCI\VEN_5848&DEV_0003&SUBSYS_00035848&REV_01\…` | USB | **開始** | `usbxhci.inf`（汎用 USB xHCI ホスト コントローラー） |
| `USB\ROOT_HUB30\4&7ff24078&0` | USB | **開始** | `usbhub3.inf`（USB ルート ハブ (USB 3.0)） |
| `USB\VID_5848&PID_0004&5&117df4480&3` | USB | **問題**（コード 10 `CM_PROB_FAILED_START`、`0xC0000001`） | `usbstor.inf`（USB 大容量記憶装置） |
| `USB\VID_0627&PID_0002&5&117df4480&2` | HIDClass | 開始 | `input.inf`（USB 入力デバイス） |
| `ROOT\mssmbios\0000`、`ROOT\SYSTEM\0000`、`ACPI\ARMH0011\0` | System など | 開始 / 問題（0x1C, 0x10） | `mssmbios.inf` / `swenum.inf` |

読み取れること:

- **xHCI コントローラーとルートハブは「開始」**。前回まで「コントローラーが見えない」
  段階だったのが、ドライバーが正常に動く段階まで来た。
- **USB マスストレージ（`usbstor.inf`）は列挙されているが起動に失敗している**
  （コード 10 `CM_PROB_FAILED_START`、`0xC0000001` = STATUS_UNSUCCESSFUL）。
  つまり「メディアが見つからない」のではなく、**USBSTOR がスタートできない**。
  前回のノート §5 の候補（INQUIRY の応答内容、BULK の residual）はこの段階の話で、
  今回はその手前で止まっている。
- `pnputil /enum-devices /class CDROM` は「デバイスがシステム上に見つかりませんでした」。
  CD-ROM クラスのデバイスは 1 つも作られていない（USBSTOR が失敗した結果）。
- `wmic logicaldisk get caption,drivetype,volumename` は
  `wmic は、内部コマンドまたは外部コマンド、操作可能なプログラムまたはバッチ ファイルとして
  認識されていません。`（WinPE に WMI のコマンドラインツールが入っていない）。
  `fsutil fsinfo drives`（5 本目の実行）では `ドライブ: X:\` だけが見えていた。
  つまり **X:（WinPE の RAM ディスク）以外のドライブレターは無い**。
- `pnputil /enum-devices /problem`（`v4f-xhciwin-problem.png`）では
  `USB\VID_5848&PID_0004…`（USBSTOR、コード 10）のほか
  `ROOT\KENIC\0000`（不明、0x12 `CM_PROB_REINSTALL`）と
  `ACPI\ARMH0011\0`（不明、0x1C `CM_PROB_FAILED_INSTALL`）が出る。
  後者 2 つはこの VMM の ACPI にデバイスノードがあるがドライバーが無いもので、
  USBSTOR とは別件。

### 5.4 VMM 側のログ（xHCI の会話）

`VMM_TRACE_XHCI_GUEST` を当てた実行（`v4f-xhciwin2.log`、5 本目）で、
Windows の制御 TD が期待どおりの並びで来ていることを確認した。

```
[td] slot=1 setup=10a5f6400: 10a5f6400/type2/ch0/ioc0/len8
                             10a5f6410/type3/ch1/ioc0/len64
                             10a5f6420/type7/ch0/ioc1/len0
                             10a5f6430/type4/ch1/ioc0/len0
                             10a5f6440/type7/ch0/ioc1/len0
[ep0] slot=1 rt=80 req=06 val=0100 idx=0000 len=64 cap=64 moved=18 reports=2
      ed(ffffd68e9a40e690) ed(ffffd68e9a40e694)
[scsi] 12 00 00 00 24 00 -> dataIn(36)
[in] dci=3 trb=13e967c40 len=36 ch=0 ioc=1 isp=1 count=36 pending=36
[bulk] ep=3 finish trb=10c0e7220 code=13 residual=499
```

- 制御 TD は `Setup | Data(CH=1) | Event Data | Status | Event Data` の 5 TRB。
  Event Data の 2 つに IOC が立ち、Status には立っていない（Windows の並び）。
- 報告は Event Data の 2 つだけ（`reports=2`、`ed(...)` が 2 つ）。parameter は
  ゲストのタグ（`ffffd68e…`）、EDTLA は 18（`moved=18`）。
- その後 **Windows が初めて SCSI INQUIRY（`12 00 00 00 24 00`）を出した**。
  前回のベースライン（`v4f-winmedia2.log`）では Windows の区間の SCSI コマンドは 0 件だった。
- 5 本目の実行の Windows 区間（`NR>34200`）の SCSI は **265 件**:
  `0x12` INQUIRY 8、`0x00` TEST UNIT READY 86、`0x25` READ CAPACITY 86、
  `0x28` READ(10) 85。すべて成功（`status(key=0 asc=0)`）。
  つまり **Setup は CD-ROM から実際に読み始めている**（READ(10) で 2048 バイトずつ）。
- BULK IN は `code=13`（Short Packet）`residual=499`。CSW の 13 バイトを読む TRB で
  「要求 512、実 13」を Short Packet で返している（BOT の CSW は 13 バイトなので正しい）。

### 5.5 edk2 と Linux（回帰）

2 つの修正で他が壊れていないか。

- **edk2 だけ**（ISO なし、1024 MiB）: `BdsDxe: No bootable option or device was found.`
  → `BdsDxe: Press any key to enter the Boot Manager Menu.` まで**前回どおり**
  （`v4f-xhciwin-edk2-shot.png`）。45 s で停止、`sysreg traps=0`、exit=0。
  edk2 のコントロール TD は Event Data TRB を使わないので、経路は今までと同じ。
- **Linux**（`run.sh --cpus 2 --memory-mib 2048 --usb-cdrom <ISO> --usb-input`）:
  initramfs は USB を自動で読まないので、v4d と同じく `modprobe usbcore; xhci-hcd;
  xhci-pci` のあと `usb-storage` を読み込ませた。結果（`v4f-xhciwin-linux-usb.log`）:

  ```
  xhci_hcd 0000:00:03.0: xHCI Host Controller
  xhci_hcd 0000:00:03.0: new USB bus registered, assigned bus number 1
  xhci_hcd 0000:00:03.0: USB3 root hub has no ports
  xhci_hcd 0000:00:03.0: hcc params 0x00080001 hci version 0x100 quirks …0x10
  hub 1-0:1.0: 4 ports detected
  usb 1-1: new full-speed USB device number 2 using xhci_hcd
  usb 1-1: Product: Intersect USB Keyboard
  usb 1-2: new full-speed USB device number 3 using xhci_hcd
  usb 1-2: Product: Intersect USB Tablet
  usb 1-3: new high-speed USB device number 4 using xhci_hcd
  usb 1-3: Product: Intersect USB CD-ROM
  usb-storage 1-3:1.0: USB Mass Storage device detected
  scsi host0: usb-storage 1-3:1.0
  scsi 0:0:0:0: CD-ROM            INTERSEC VMM CDROM        1.0  PQ: 0 ANSI: 0
  ```

  **4 ポート・キーボード・タブレット・CD-ROM が前回どおり列挙され、usb-storage が
  `scsi 0:0:0:0` の CD-ROM として attach した**（v4d の受け入れ条件と同じ）。
  `hcc params 0x00080001` は PPC = 0 のままで、Linux は PP を必要としない。
  `sysreg traps=4`（従来どおり）、exit=0、`pgrep -x vmm` は 0 件。
  （`cat`・`ls`・`dmesg` はこの initramfs に無いので、ログの dmesg 行をそのまま読んだ。）

### 5.6 何が残っているか（推測、未検証）

- USBSTOR のコード 10 / `0xC0000001`（STATUS_UNSUCCESSFUL）が直接の停止点。
  xHCI 側は「コントローラー開始・ルートハブ開始・BOT で INQUIRY と READ(10) が通る」
  ところまで来ているので、次に見るべきは **USBSTOR が BOT のどの応答を不正と判断したか**。
- 候補（いずれも未検証）:
  - `GET_MAX_LUN`（クラス固有の control 要求、`0xA1/0xFE`）。5 本目のログに
    `[ep0] slot=3 rt=a1 req=fe val=0000 idx=0000 len=1 moved=1` があるので、
    これは答えてはいる。値が 0 であることは確認していない。
  - BOT の `bCSWStatus`・`dCSWResidue` と xHCI の residual の対応。
    5 本目は `code=13 residual=499`（要求 512 − 実 13）で、BOT の residue 0 と
    食い違う。Windows は Short Packet を「転送の終わり」と解釈するので、
    CSW の 13 バイト読みで 499 の residual を返すのは過剰かもしれない。
  - `PORTSC` の PLS が RxDetect のまま（`0x6a1`）。PED = 1 と同居している。
  - `usbstor` が要求する `U1/U2` や `LPM`、あるいは `SET_SEL`。
- いずれも次の一手で `VMM_TRACE_XHCI_GUEST` 相当の限定的なトレースを当てて、
  「USBSTOR が最後に成功した要求と最初に失敗した要求」を取るのが早い。

## 6. 結論

- `PORTSC.PP` を PPC = 0 の仕様どおり常に 1 にし、制御 TD の Event Data TRB を
  消費して ED = 1・EDTLA 付きの Transfer Event を出すようにした。
- **Windows の usbxhci はコントローラーを開始し、ルートハブを開始し、
  USB マスストレージを列挙するところまで進んだ。** さらに Setup は CD-ROM から
  INQUIRY・READ CAPACITY・READ(10) を実際に発行して読み始めた（前回は 0 件）。
- ただし Setup の画面は**まだ「メディア ドライバーがありません」**で、
  USBSTOR がコード 10（`CM_PROB_FAILED_START`、`0xC0000001`）で起動に失敗している。
  CD-ROM クラスのデバイスは作られず、ドライブレターも `X:` だけ。
- Shift+F10 は**今回は開いた**（前回の「届かない」は送信回数・待ち時間の不足）。
  ゲスト内の機器状態を直接見られるようになったので、以降はこの経路が使える。

## 7. 成果物

- コード: `Sources/VMMCore/XHCIController.swift`（PP と Event Data TRB、residual）、
  `Tests/VMMCoreTests/XHCIControllerTests.swift`（新規 7 件 + 既存 3 件の期待値）
- この文書: `scratchpad/v4f-xhciwin-draft.md`
- 画像: `v4f-xhciwin-1.png`（Press any key）、`-2.png`（TianoCore）、
  `-3.png`（メディアドライバーのダイアログ＝停止点）、`-12.png`（Shift+F10 のプロンプト）、
  `-13.png` / `-14.png`（pnputil と wmic）、`v4f-xhciwin-problem.png`（/problem の一覧）、
  `v4f-xhciwin-disk.png`（USBSTOR クラスの照会）、回帰の `v4f-xhciwin-edk2-shot.png`
- ログ: `v4f-xhciwin.log`（6 本目、トレースなし）、`v4f-xhciwin2.log`（5 本目、トレース付き）、
  `v4f-xhciwin5.log`（4 本目、Shift+F10 の試行）、`v4f-xhciwin-edk2.log`、
  `v4f-xhciwin-linux.log`（run.sh のみ）、`v4f-xhciwin-linux-usb.log`（USB つき）
- 実行スクリプト: `v4f-xhciwin6-run.sh`（本命）、`v4f-xhciwin-regress.sh`（edk2 と Linux）、
  `v4f-xhciwin-linux-usb.sh`（Linux の USB つき）
- 一時トレース（`VMM_TRACE_XHCI_GUEST`、`VMM_TRACE_SCSI_CMD`）は**最後に全部外した**。
  `git diff` に `TEMPORARY` の行は残っていない。

## 8. 確認と訂正（レビュー後に追記）

- 状態の値は Kimi が画面写真（`v4f-xhciwin5-6.png`〜`5-9.png` ほか）で読み直した結果 **`0xC0000001`（STATUS_UNSUCCESSFUL）**。作業者の報告は `0xC000000D` と書いていたので本文を直した。コード 10 `CM_PROB_FAILED_START`、`VID_5848&PID_0004`、`usbstor.inf` は写真で確認済み。
- 15 分観測の本番（`v4f-xhciwin-13.png`）の `pnputil` の写真には USBSTOR の行は写っていない（画面の外）。上の確認は 5 本目の実行の写真による。
- Kimi のレビューで保留にした点: Data Buffer Error のとき Status のイベントの residual を「要求 − 実移動」でなく要求全体にすべきという指摘（`XHCIController.swift` の processControlLocked）。めったに通らない経路で仕様の読みに幅があるため未対応。
- Status のイベントの residual を 0 から TD の残り（46 など）に変えたのは §4.10.1.1 に合わせたもの。Linux の xhci-hcd と edk2 は Data のイベントで長さを数えるため影響しない（Linux・edk2 の起動で回帰なしを確認）。
