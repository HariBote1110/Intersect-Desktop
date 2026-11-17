# V4d 統合: `--usb-cdrom` / `--usb-input` を `main.swift` に組み込み、Linux と edk2 で確かめる

2026-11-18。`Sources/VMMCore/` 側（xHCI・HID・BOT・SCSI）は別の作業者が担当したため、こちらは **`Sources/vmm/main.swift` と新規の `Sources/VMMCore/USBKeymap.swift` だけ**を触った。xHCI 本体に残っている不具合は、書き換えずに「報告」として §6 に並べる。

## 1. 目的

V4d の設計（`v4d-xhci.md`）で作られた xHCI コントローラと 3 つの USB デバイスを、VMM の起動経路に繋ぐ。

- `--usb-cdrom <iso>`: ISO を読み取り専用で開き、USB 経由の CD-ROM として見せる
- `--usb-input`: USB ブートキーボードと絶対座標タブレットを付け、端末の入力をキーボードにも流す
- xHCI は PCI スロット 3、MSI-X 1 本（GICv2m の INTID 80 番台）で割り込む

受け入れ条件は、Linux が `xhci_hcd` で 4 ポートを見つけ、キーボード・タブレット・CD-ROM が enumerate されること、edk2 が同じコントローラを使って USB から起動を試みること。

## 2. 環境

- macOS 26（Darwin 25.x）/ Apple Silicon、HVF
- Swift 6。`swift build` と `swift test`
- ゲスト A: Alpine ベースの initramfs（Linux 6.18.60-0-virt）、ディスクは virtio-blk の `/dev/vda`、ISO は 3,053,568 バイト（md5 `3bd4b6c3ec7327a6d4e32049a5931568`）
- ゲスト B: edk2（AAVMF 0.0.202605）+ Windows 11 ARM64 の ISO（8,695,900,160 バイト = 4,246,045 セクタ、読み取り専用）+ 64 GiB のスパース NVMe イメージ

## 3. 手順

```
./run-firmware.sh <新しい vars.fd> --memory-mib 2048 --cpus 2 \
    --disk /tmp/v4d-disk.img --usb-cdrom /tmp/v4d-small.iso --usb-input
```

A（Linux）は疑似端末の代わりに FIFO を標準入力に繋ぎ、`busybox modprobe usbcore; xhci-hcd; xhci-pci`、続いて `usb-storage` を読み込ませたあと `dmesg` と `/proc/scsi/scsi` を取る。B（edk2）は同じコマンドに `--nvme` と `--screenshot` を足し、80 秒で打ち切る（ディスクへの書き込みには進ませない）。

## 4. 結果

### 統合そのものは動いている

xHCI は意図したスロットと割り込みで立ち上がる。

```
[v2] usb: keyboard on port 1, absolute pointer tablet on port 2 (USB 2 high speed, HID)
[v2] usb-cdrom: .../Windows11_Client_arm64_ja-jp_26300_9457.iso 8492090 KiB (4246045 sectors of 2048 bytes, read-only), port 3
[v2] xhci: PCI slot 3, one 16384 byte BAR, MSI-X vector 1 (INTID 81), 4 USB 2 ports
```

NVMe が居ないときはベクタ 0（INTID 80）、居るときはベクタ 1（INTID 81）を xHCI に割り当てている。Linux 側でもコントローラは正しく見え、MSI-X の割り込みが実際に数えられている。

```
xhci_hcd 0000:00:03.0: xHCI Host Controller
xhci_hcd 0000:00:03.0: new USB bus registered, assigned bus number 1
hub 1-0:1.0: 4 ports detected
```

MSI-X が届いている証拠（`/proc/interrupts`、仕様修正を当てた調査ビルドでの取得）:

```
15:  10  0  GICv2m-PCI-MSIX-0000:00:03.0  0 Edge  xhci_hcd
```

つまり `main.swift` 側の仕事——スロット 3 へのアタッチ、MSI-X の設定、GICv2m への `hv_gic_send_msi`、データ到着時の `pollDevice`、端末入力のキーボードへの分配——は果たされている。**その先のデバイス列挙で止まる原因は、すべて `Sources/VMMCore/` 側にある。**

### 到達点

| 対象 | 現状（HEAD `d8e668e` そのまま） | 到達点 |
|---|---|---|
| xHCI の認識 | ○ | Linux が `0000:00:03.0` として認識、4 ポート検出 |
| MSI-X / INTID | ○ | `GICv2m-PCI-MSIX-0000:00:03.0` が割り込みを数える |
| キーボード | × | §6 の必須 6 点を当てると `idVendor=0627 idProduct=0001`、"Intersect USB Keyboard" まで到達 |
| タブレット | × | 同じく `idVendor=0627 idProduct=0002`、"Intersect USB Tablet" |
| CD-ROM | × | `idVendor=5848 idProduct=0004`、`scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM 1.0` まで到達 |
| `/dev/sr0` | × | ゲストの initramfs に `sr_mod` が入っておらず、こちら側では作れない（§8） |
| edk2 からの Windows | × | `BdsDxe: No bootable option or device was found.`（§7） |

### edk2（ゲスト B）

3 回とも同じ結果だった。

```
BdsDxe: failed to load Boot0002 "UEFI Intersect NVMe v4d-win-nvme.img 1" from PciRoot(0x0)/Pci(0x2,0x0)/NVMe(0x1,00-00-00-00-00-00-00-00): Not Found
BdsDxe: No bootable option or device was found.
BdsDxe: Press any key to enter the Boot Manager Menu.
```

スクリーンショット: `/tmp/v4d-bf.png`（800×600、正常な PNG）。edk2 の `XhciDxe` はスロット 1・2・3 に対して Enable Slot と Address Device を出すが、**制御転送を一度も発行しない**（§7）。

## 5. 原因の切り分け（すべて禁止ファイル側）

作業ツリーの `XHCIController.swift` は他の作業者が編集中だったため、**`git archive HEAD` で作ったきれいな複製**に `main.swift` と `USBKeymap.swift` だけを載せ、1 点ずつ直して Linux を走らせる方法で帰属を決めた。判定は `idVendor=0627`（キーボード・タブレット）、`idVendor=5848`（CD-ROM）、`scsi 0:0:0:0: CD-ROM`（SCSI 層）が出るかで行なった。行番号は 2026-11-18 06:40（`d8e668e`）時点。

### 判定表（leave-one-out）

8 点をすべて当てた構成を基準に、**1 点だけ抜いて**何が欠けるかを見た。これで「その 1 点が本当に必要か」が決まる。

| 抜いた項目 | 結果 |
|---|---|
| なし（8 点すべて） | `0627` / `5848` / `scsi 0:0:0:0: CD-ROM` すべて出る |
| (1) USBSTS のビット | **何も出ない**（キーボードから出ない） |
| (2) DCBAAP/CONFIG | **何も出ない** |
| (4) PED | `0627` と `5848` は出るが `scsi` は出ず、`disabled by hub` が出る |
| (5) LANGID | `0627` / `5848` / `scsi` すべて出る（`string descriptor 0 read error: -32` は残る） |
| (6) DCI 2 | `0627` と `5848` は出るが `scsi` は出ない |
| (7) Drop/Add の順 | `0627` と `5848` は出るが `scsi` は出ない |
| (8) `setDataReady` | `0627` / `5848` / `scsi` すべて出る |
| (9) DCI→端点番号 | `0627` と `5848` は出るが `scsi` は出ない |

したがって**必須は (1)(2)(4)(6)(7)(9) の 6 点**、(3) は修正済み、(5)(8) は「望ましいが現在の HEAD では必須ではない」。

## 6. 報告する不具合（修正はしていない）

#### (1) USBSTS のビット位置が 1 つずれている — `XHCIController.swift:66-67`【必須】

```swift
static let eventInterrupt: UInt32 = 1 << 2   // 正しくは bit 3
static let portChange:     UInt32 = 1 << 3   // 正しくは bit 4
```

症状: これを抜くと**1 台も列挙されない**（4 ポートは見えるが、その先に進まない）。ゲストは EINT を見ているつもりが別のビットを読み、割り込みの完了を取り違える。

提案: `eventInterrupt = 1 << 3`、`portChange = 1 << 4`。

#### (2) DCBAAP と CONFIG のオフセットが違う — `XHCIController.swift:45-46`【必須】

```swift
static let dcbaap: UInt64 = 0x20   // 正しくは 0x30
static let config: UInt64 = 0x28   // 正しくは 0x38
```

症状: これを抜くと**1 台も列挙されない**。Linux は 0x70 / 0x78 に書く（xHCI 1.2 表 5-18 のとおり）ので、モデルは書き込みを無視し、DCBAA が 0 のままになる。トレースでも `dcbaa=0` を観測した。

提案: `0x30` / `0x38` に直す。`v4d-xhci.md` は「Linux の `struct xhci_op_regs` に合わせた」と書いているが、その構造体は実際には DCBAAP=0x30 / CONFIG=0x38 なので、**設計書側の記述も誤り**（§9）。

#### (3) ドアベルの間隔が 32 バイトになっていた — 修正済み（`d8e668e`）

```swift
// 修正前
guard offset & 0x3 == 0, (offset - Region.doorbells) % 0x20 == 0 else { return }
let index = Int((offset - Region.doorbells) / 0x20)
// 修正後
guard offset & 0x3 == 0, relative < 0x100 else { return }
let index = Int(relative / 4)
```

仕様は 4 バイト／スロット（xHCI 1.2 §5.6）。修正前はスロット 1 のドアベル（`DBOFF + 4`）が捨てられていた。**既に直っている**が、帰属の記録として残す。他に `% 0x20` のガードが残っていないかは確認する価値がある。

#### (4) PED の無効化条件が逆 — `XHCIController.swift:837`【必須（CD-ROM のみ）】

```swift
if byteMask & 0x02 != 0 && value & PortBits.enabled == 0 && entry.enabled {
```

症状: PED は RW1S（1 を書くと無効化）なのに、0 を書いたときに無効化している。これを抜くと、キーボードとタブレットは列挙されるが CD-ROM が SCSI 層に届かず、`usb usb1-port1: disabled by hub (EMI?), re-enabling...` が繰り返し出る。

提案: `value & PortBits.enabled != 0` に直す。

#### (5) LANGID 要求をスタールさせている — `USBBOT.swift:157`【望ましい・現在は必須でない】

```swift
guard language == 0x0409 else { return nil }
```

症状: 文字列記述子 0 番（LANGID 表）は `wIndex = 0` で要求される。これを抜くと `usb 1-3: string descriptor 0 read error: -32` が出る。以前の構成では `-110` になり `can't set config #1, error -110` で止まっていたが、**現在の HEAD では、これがあっても CD-ROM は SCSI 層まで到達する**（leave-one-out で確認）。他の修正で副作用が変わったものと思われる。

提案: `index == 0` のときは `language` を検査しない。ログのノイズが消える。

#### (6) DCI 2 を制御転送に振り分けている — `XHCIController.swift:957`【必須（CD-ROM）】

```swift
if dci <= 2 {
    processControlLocked(...)
    return
}
```

症状: DCI 1 が EP0、DCI 2 は **EP1-OUT（バルク OUT）**。DCI 2 を制御転送として扱うと、CD-ROM の CBW（31 バイトのバルク OUT）が制御転送の Setup TRB として解釈され、`endpointOut` に届かない。これを抜くと `scsi` が出ない。

提案: `if dci == 1` にする。

#### (7) Configure Endpoint で Drop を Add より後に処理している — `XHCIController.swift:1176` / `:1197`【必須（CD-ROM）】

症状: Linux は「DCI 3 を落として DCI 3 を足す」を 1 つの Configure Endpoint（`add=0x09 drop=0x08`）で出す。仕様（xHCI 1.2 §4.6.6）は **Drop → Add** の順で処理する。逆順だと、足したものがそのあと消えて `eps=[1]` になり、`xhci_hcd ...: WARN Set TR Deq Ptr cmd with unknown completion code of 12`（`endpointNotEnabled`）が出る。これを抜くと `scsi` が出ない。

提案: Drop のループを Add のループより前に置く。

#### (8) `USBMassStorageBOT.setDataReady` が空 — `USBBOT.swift:545`【望ましい・現在は必須でない】

```swift
public func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {}
```

症状: コントローラは「デバイスがデータを積んだ」通知でしか IN のリングを歩き直さない。BOT は CSW を自分で作るので、通知が無いと CSW がゲストに渡らないはずだが、**leave-one-out では、これが空でも `scsi` まで到達した**。コントローラ側に別の再試行経路があるためと思われる。設計意図（通知で駆動する）に照らすと実装漏れなので、埋めるべき。

注意: 素朴に `endpointOut` の中から同期的に呼ぶと、コントローラが**非再帰のロックを持ったまま** `pollDevice` に入り、デッドロックする（実験で実際にハングした）。`DispatchQueue.global().async` などで別スレッドに逃がす必要がある。

#### (9) DCI から端点アドレスへの変換が OUT 側でずれる — `XHCIController.swift:179`【必須（CD-ROM）】

```swift
self.endpointNumber = (max(dci, 1) - 1) / 2
```

症状: EP n の OUT は DCI 2n、IN は DCI 2n+1。上の式だと DCI 2 が端点 0 になり、`endpointOut` に `address = 0` が渡される（実測: `[bot] OUT addr=0 len=31 head=55 53 42 43 ...` — 正しい CBW なのにアドレスが 0）。`USBMassStorageBOT` は `address == 0x01` しか受け付けないので、必ずスタールする。これを抜くと `scsi` が出ない。

提案: `kind.isIn ? max(dci,1) / 2 : max(dci,2) / 2`。

### 必須 6 点を当てたときの到達点

(1)(2)(4)(6)(7)(9) を当てると、3 台とも列挙され、CD-ROM が SCSI 層まで通る。

```
usb 1-1: New USB device found, idVendor=0627, idProduct=0001, bcdDevice= 1.00
usb 1-2: New USB device found, idVendor=0627, idProduct=0002, bcdDevice= 1.00
usb 1-3: New USB device found, idVendor=5848, idProduct=0004, bcdDevice= 1.00
usb 1-3: Product: Intersect USB CD-ROM
usb-storage 1-3:1.0: USB Mass Storage device detected
scsi host0: usb-storage 1-3:1.0
scsi 0:0:0:0: CD-ROM            INTERSEC VMM CDROM        1.0  PQ: 0 ANSI: 0
```

`/proc/scsi/scsi` にも `Vendor: INTERSEC Model: VMM CDROM Rev: 1.0 / Type: CD-ROM` が出る。`disabled by hub` も `WARN Set TR Deq Ptr` も `reset high-speed` も出ない。**xHCI モデルと BOT/SCSI の実装は、この 6 点を直せば設計どおりに動く。**

(5)(8) は現在の HEAD では必須ではないが、前者はログのノイズ、後者は設計意図との不一致なので、あわせて直すのがよい。

## 7. edk2 が制御転送を出さない件

edk2 の `XhciDxe` はスロット 1・2・3 に Enable Slot と Address Device を出したあと、**制御転送を 1 回も発行しない**。xHCI 側の上記不具合を全部直した複製でも同じだったので、edk2 側の判断（ポートのリセット待ち、あるいは `XHCI` プロトコルの別経路）で止まっている可能性が高い。ここは xHCI モデルの欠陥とは断定できないため、**未解決の観測事実として残す**。Windows のセットアップには進んでいない（意図どおり）。

## 8. `/dev/sr0` ができない理由（VMM の欠陥ではない）

SCSI の CD-ROM は `scsi 0:0:0:0` として正しく attach するのに `/dev/sr0` が現れない。調べると、この initramfs には `sr_mod` が入っておらず（`/proc/modules` に現れず、`modprobe sr_mod` も効かない）、`/sys/block/` にも `vda` しか無い。**ゲスト側の構成の問題**で、VMM の受け入れ判定には使えない。ISO の中身の一致確認（md5）はこの経路では取れないので、代わりに「SCSI 層まで到達した」ことを到達点とした。

## 9. 設計書 `v4d-xhci.md` の誤り（仕様側の指摘）

- 「The note placed CONFIG at op+0x38; the operational register map below follows the xHCI register set used by Linux `struct xhci_op_regs`: ... DCBAAP at 0x20, CONFIG at 0x28」とあるが、Linux の `struct xhci_op_regs` は DCBAAP=0x30 / CONFIG=0x38。設計書の値が誤りで、実装はそれに従ってしまっている（§6 の (2)）。
- 同書は PORTSC のビット位置を一次資料で確認済みとしているが、USBSTS の EINT/PCD の位置には触れていない。§6 の (1) はこの空白から入り込んだ。

## 10. 統合側で決めたこと（曖昧だった仕様の扱い）

- **MSI-X のベクタ番号**: NVMe が居ないときはベクタ 0（INTID 80）、居るときはベクタ 1（INTID 81）。NVMe が先に 0 を使うため、衝突を避けて後ろに置いた。ログで両方の構成を確認済み。
- **ポート割り当て**: キーボード→1、タブレット→2、CD-ROM→3。すべて USB 2 high speed（モデルが実装している唯一の速度）。ポート 4 は未使用。
- **端末入力の分配**: 同じ端末バイトを PL011 と USB キーボードの両方に流す。キーボードは押下と解放を 20 ms 間隔で送る（押しっぱなしにすると同じ文字が 2 回打てないため）。Shift が要る文字は Shift で挟む。変換表は `Sources/VMMCore/USBKeymap.swift` に置いた。
- **トレース**: 環境変数 `VMM_TRACE_XHCI` が設定されているときだけ、xHCI の BAR へのアクセスを `stderr` に出す。BAR のアドレスはゲストが決めるので、スロット 3 の BAR0 構成書き込み（`pcieECAMBase + (3 << 15) + 0x10`）から自動で拾う。既定は無効なので、通常の起動には影響しない。

## 11. 結論

- **統合（`main.swift`）は完了しており、意図したとおりに動く。** xHCI はスロット 3 に立ち、MSI-X は GICv2m の INTID を経由して Linux に届き、4 ポートが見え、端末入力はキーボードにも流れる。
- **デバイスが列挙されない原因は `Sources/VMMCore/` 側の 6 点**（必須）。禁止ファイルなので修正せず、ファイル・行・症状・提案を §6 にまとめた。(5)(8) は現在は必須でないが直す価値がある。(3) は既に修正済み。
- その 6 点を当てると、キーボード・タブレット・CD-ROM の 3 台が Linux で完全に enumerate され、CD-ROM は `scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM` として認識される。
- edk2 は制御転送を出さず、Windows のセットアップには至っていない。これは xHCI モデルの欠陥と断定できない（§7）。
- `swift test` は **707 tests in 45 suites passed**。

## 12. 次の一手

1. §6 の必須 6 点 (1)(2)(4)(6)(7)(9) を xHCI/BOT の担当者が直す。あわせて (5)(8) も埋める。(3) は修正済みだが、他に `% 0x20` のガードが残っていないか確認する。
2. 直したあと、Linux で `scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM` が出ること、`disabled by hub` と `WARN Set TR Deq Ptr` が出ないことを回帰条件にする。
3. `sr_mod` を積んだ initramfs を用意し、`/dev/sr0` の md5 が ISO と一致することを確認する（今回の initramfs では不可）。
4. edk2 が制御転送を出さない理由を `XhciDxe` 側から追う。ポートの PLS 遷移か、`XHCI` プロトコルの `RouteString` の扱いが疑わしい。

## 13. HEAD での再確認（2026-11-18）

§6 の 6 点が HEAD（`895fca8`）に入ったので、パッチを当てないツリーのまま Linux ゲストで列挙を通した。起動は `./run-firmware.sh <vars> --memory-mib 2048 --cpus 2 --disk /tmp/v4d-disk.img --usb-cdrom /tmp/v4d-small.iso --usb-input` だけで行い、VMM を直接叩いていない（標準入力は FIFO、`modprobe usbcore; xhci-hcd; xhci-pci` のあと `usb-storage`）。終了後に `pgrep -x vmm` が空であることを確認した。

### 結果: 3 台とも列挙され、CD-ROM は SCSI 層まで届く

```
[   12.397040] usb usb1: Product: xHCI Host Controller
[   12.534372] usb 1-1: new full-speed USB device number 2 using xhci_hcd
[   12.674046] usb 1-1: New USB device found, idVendor=0627, idProduct=0001, bcdDevice= 1.00
[   12.674057] usb 1-1: Product: Intersect USB Keyboard
[   12.796646] usb 1-2: new full-speed USB device number 3 using xhci_hcd
[   12.932746] usb 1-2: New USB device found, idVendor=0627, idProduct=0002, bcdDevice= 1.00
[   12.932762] usb 1-2: Product: Intersect USB Tablet
[   13.205930] usb 1-3: new high-speed USB device number 4 using xhci_hcd
[   13.349980] usb 1-3: New USB device found, idVendor=5848, idProduct=0004, bcdDevice= 1.00
[   20.275773] usb-storage 1-3:1.0: USB Mass Storage device detected
[   20.276047] scsi host0: usb-storage 1-3:1.0
[   21.299094] scsi 0:0:0:0: CD-ROM            INTERSEC VMM CDROM        1.0  PQ: 0 ANSI: 0
```

`/proc/scsi/scsi` も同じ内容を返した。

```
Host: scsi0 Channel: 00 Id: 00 Lun: 00
  Vendor: INTERSEC Model: VMM CDROM        Rev: 1.0 
  Type:   CD-ROM                           ANSI  SCSI revision: 00
```

§6 の到達予測どおりで、`disabled by hub`・`WARN Set TR Deq Ptr`・`reset high-speed` は出ていない。**§6 の必須 6 点は HEAD で正しく効いている。** `/dev/sr0` は今回も無い（§8 のとおり `sr_mod` が initramfs に無い）。

### 同じ起動での観測（§6 の (5)(8) を直す前）

この時点の HEAD は (5)(8) をまだ含んでいなかったため、CD-ROM の列挙に 2 つの痕跡が残っていた。

```
[   13.349975] usb 1-3: string descriptor 0 read error: -32
[   13.349982] usb 1-3: New USB device strings: Mfr=1, Product=2, SerialNumber=0
```

文字列記述子 0 番（LANGID 表）をスタールさせているためで、予測どおりのノイズである。製品名の行 (`Product: Intersect USB CD-ROM`) が出ていないのも同じ理由で、`iProduct` を解決できていない。

(5)(8) を直したあとの再実行では、この 2 点が次のように変わった（(5)(8) と §2 の `XHCIController.reset()` を入れた作業ツリーで、同じ手順。`swift build` と `swift test` は通過済み）。

```
[   13.198843] usb 1-3: New USB device found, idVendor=5848, idProduct=0004, bcdDevice= 1.00
[   13.198854] usb 1-3: New USB device strings: Mfr=1, Product=2, SerialNumber=0
[   13.198857] usb 1-3: Product: Intersect USB CD-ROM
[   13.198858] usb 1-3: Manufacturer: Intersect
```

`-32` は消え、`Product` と `Manufacturer` が解決される。3 台の列挙と `scsi 0:0:0:0: CD-ROM INTERSEC VMM CDROM` は変わらない。`usb-storage` の検出は 20.27 秒のままで、BOT の転送経路に回帰は無い。

### 同時に入れた xHCI のウォームリセット API

V4e（`v4e-warm-reset.md` の表「XHCI コントローラ」行）向けに、公開 `reset()` を足した。中身は HCRST（`hostControllerResetLocked`）をロックの中で 1 回通し、続けて接続中の USB デバイスの `reset()` を呼ぶだけである。

- レジスタ: 運用レジスタ（USBCMD/USBSTS/CRCR/DCBAAP/CONFIG）は生成直後の値に戻り、ランタイム（IMAN/IMOD/ERSTSZ/ERSTBA/ERDP）は HCRST と同じく温存する。USBCMD.INTE が落ちるので INTx は下がる（IMAN.IP は温存）。
- スロット: 全部無効化し、EP0 以外の端点も捨てる。次の Enable Slot は 1 番から振り直す。
- ポート: 接続は保ち、PED を落として CSC を立てる。halted に戻るので Port Status Change Event は次回の RUN で流れる（`attach` を RUN 前にしたときと同じ挙動）。

このため Linux ゲストでの観測は上のとおりで、リセット API を足しても通常起動の挙動は変わっていない（ゲストからは呼ばれない）。

### §6 の (5)(8) の扱い

- (5) LANGID: `index == 0` のときは `language` を検査しない形にした（キーボード側 `HIDControlState.stringDescriptor` と同じ判断）。提案どおり。
- (8) `setDataReady`: 提案どおり埋めた。ただし「通知で駆動する」設計に合わせ、**CBW を受けて IN データまたは CSW がホスト向けに用意できた時点**で通知する。`endpointOut` はコントローラのロックの中で呼ばれるので、素朴に同期で呼ぶと `pollDevice` に入ってデッドロックする（§6 の注意書きのとおり）。`DispatchQueue.global().async` で別スレッドに逃がし、コールバックはコントローラのロックの外で走らせている。テストで「呼び出し元と別スレッドであること」「解除後は通知しないこと」を固定した。

