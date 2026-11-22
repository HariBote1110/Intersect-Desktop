# 作業F: DPC_WATCHDOG 停止時の xHCI 側の状態と、xHCI 1.2 との差異

対象: `wt-win2/vmm_research/tools/vmm`（V4d の VMM）
観測 Run: `v4f-xs2`（2026-11-20 08:19〜08:25）
証拠: `scratchpad/v4f-xs2-out/`（`v4f-xhcistate-xhci.txt` / `-ring.txt` / `-samples.txt` / `-ram.bin` / `freeze.png`）、`scratchpad/v4f-xs2.log`
本番コードは一切変更していない。計測は `// TEMPORARY` の一時変更のみで、最後に全撤去した（§7）。

---

## 0. 結論（先に要点）

1. **停止コードは `DPC_WATCHDOG_VIOLATION (0x133)`。** 画面の読みは Kimi（`v4f-xs2-shot`/`freeze.png`）による。
2. **ループ入口は freeze の 33.921 秒前**（`t=1326018833486000`）。**ループ最後は 11.118 秒前**。連続したループ区間は 17.43 s + 4.65 s + 0.31 s = **合計 22.40 秒**（freeze までの実時間スパンは 22.80 秒）。
3. **ループ直前の xHCI は、−45.94 s に Reset Endpoint → Address Device → Set TR Deq → Disable Slot → Address Device を、−43.94 s に Stop Endpoint を、−33.925 s に最後の Address Device を実行し、その完了イベントを置いた 4 ms 後にループへ入っている。** ループ中、ゲストは xHCI のレジスタを **1 つも読み書きしていない**（ring 上、ループ窓 22.8 秒間で xHCI アクセスは vCPU 2 の `0x44` 読み 5 回のみ＝これは **オフセット 0x44 = USBSTS**）。
4. **したがって xHCI モデルはループ中「何もしていない」。** ループが終わらないのは、xHCI からの通知が届かないからではなく、**最後のコマンド完了を受け取った後にドライバ側で `[obj+0x6c]` が 3 のまま進まない**ため（§6）。**xHCI を叩けば直る種類の待ちではない**、というのが今回の読み。
5. **xHCI 1.2 との差異は 5 件**（§5）。今回のループと関係しうるのは **D-1（Address Device で捨てた Endpoint Context を、ゲスト RAM 上でゼロに戻していない）** と **D-2（IMOD を無視し、MSI-X の間引きをゲストの ERDP 書き込みに律速させている）**。ただし **D-1 が今回のループの原因だとまでは言えない**（§6 で確信度を分けて書いた）。D-2 も、**仕様どおりに直すと割り込みは 54 回 → 約 594 回に増える**ので、「割り込み過多」を理由にはできない。

---

## 1. 観測の作り方（何を記録したか）

一時計測は 3 本。

| 仕掛け | 場所 | 内容 |
|---|---|---|
| xHCI 操作リング | `Sources/VMMCore/XHCIController.swift` の `XHCITrace` | 直近 200 万件。kind 1=reg read, 2=reg write, 3=event enqueue, 4=event placed, 5=MSI-X, 6=withheld, 7=command TRB。`CLOCK_MONOTONIC` の ns |
| PC サンプラ | `Sources/vmm/main.swift` | 100 ms ごとに全 vCPU を kick。各 vCPU が `hv_vcpu_run` から戻った直後に自分の PC/ELR/SP/TTBR1/TCR を記録（8192/vCPU） |
| PSCI  freezer | `Sources/vmm/main.swift` `handleHVC` | `VMM_FREEZE_ON_RESET=1` で SYSTEM_RESET を捕まえ、xHCI 状態 + 60 s リング + サンプル + 4 GiB RAM + 画面を吐いて `exit(0)` |

記録の意味（そのまま読める形）:

- kind 3 は「**コントローラがイベントを作った**」、kind 4 は「**ゲスト RAM のイベントリングに実際に書いた**」。
- kind 3 と kind 4 の **差**が「キューに積まれたが、まだリングに置けていない」区間。
- kind 6 は「IP は立ったが MSI-X を送らなかった」— **今回 0 件**（マスクも MSI-X 無効も発生していない）。
- `vcpu=-1` は「vCPU スレッド以外（UI/poll スレッド）」から出た記録。

---

## 2. 停止コードと時刻

### 2.1 停止コード（Kimi の読み）

`v4f-xs2-out/freeze.png` の読み:

> "Your device ran into a problem and needs to restart. We'll restart for you. Stop code: DPC_WATCHDOG_VIOLATION (0x133)"

ログ側の対応する行（`v4f-xs2.log`）:

```
[v4f] TEMPORARY: vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff8031a8d1804; freezing
[v4f] TEMPORARY: frozen on psci-reset (vCPU 0); exiting
```

`pc=0xfffff8031a8d1804` はイメージ外（`base=0x7ffec36e0000`, `size=0x2f0000` の別イメージ＝PSCI スタブ側）。前回ノート §8.1 の「1 行目＝`hvc #0` の直後」と一致する。

### 2.2 時刻（すべて freeze からの相対秒、負が過去）

| 事象 | t |
|---|---|
| リング記録の先頭 | −59.457 s |
| **xHCI の最後のコマンド実行**（Address Device, slot3） | **−33.925 s** |
| **ループ入口（vCPU 0 が `usbxhci+0x47a84` に初めて現れる）** | **−33.921 s** |
| xHCI 操作リングの最後の記録（vCPU 2 の USBSTS 読み） | −13.503 s |
| **ループ最後（`usbxhci+0x47a84`/述語の最後のサンプル）** | **−11.118 s** |
| vCPU 0 が `nt+0x214a68`（`mrs x0, CNTVCT_EL0`）に移る | −11.016 s 以降 |
| **freeze** | 0 |

`usbxhci` base = `0xfffff80311230000`（size `0xb6000`、pdb `usbxhci.pdb`）。
ループ = `usbxhci+0x47a84`、述語 = `usbxhci+0x5084..0x50a0`。

連続ループ区間（vCPU 0 のサンプルが `0x47a84` か述語の範囲に居続けた区間）:

```
−33.921 .. −16.487   17.43 s  (168 samples)
−16.283 .. −11.636    4.65 s  ( 46 samples)
−11.433 .. −11.118    0.31 s  (  4 samples)
```

**サンプル周期は約 104 ms**（100 ms ごとの kick に対し 1 サンプル）。
つまりループの観測分解能は **約 0.1 秒**で、それより短い「一瞬ループを抜ける」動きは
原理的に見えない。

区間内のサンプルは **220 個**、うち **218 個**がループ（`+0x47a84` か述語
`+0x5084..0x50a0`）。外れたのは **2 個だけ**:

```
−16.387 s  usbxhci+0x507c   ← 述語関数の入口付近（実質ループ内）
−11.533 s  nt+0x300afc      ← ループを抜けた後
```

（参考: 全 8192 サンプルの間隔の中央値は 67 µs。これは DPC 前の通常時に
kick 1 回で複数サンプル取れていたためで、ループ中の周期とは別物。）

---

## 3. ループ直前・ループ中の xHCI の動き（決め手の行）

### 3.1 ループ直前のコマンド列

この 60 秒のリング窓に記録された xHCI コマンドは **7 個**、すべて slot 3 に対するものだった（`kind=7` の記録）。
コマンドリング側には、これより前の試行を含む 11 個分の TRB が実行済みとして残っている（§4.2）。

```
−45.937  v0  ResetEndpoint    slot=3 ep=2
−45.937  v0  AddressDevice    slot=3
−45.936  v0  SetTRDeq         slot=3
−45.871  v3  DisableSlot      slot=3
−45.860  v0  AddressDevice    slot=3
−43.937  v1  StopEndpoint     slot=3 ep=2      ← ここから 10 秒の空白
−33.925  v2  AddressDevice    slot=3           ← 最後のコマンド
```

前半 5 個は 77 ms に詰まって走り、その後 **1.9 秒** 空いて Stop Endpoint、
そこから **10.0 秒** 空いて最後の Address Device。**この最後の 1 個が終わった
4 ms 後にループが始まる**（ループ入口 −33.921 s）。

以下、ループ入口の直前だけを抜く（`t` は freeze 相対）。

```
−33.926  v2  RD    0x460  -> 0xea3            ← PORTSC[2] 読み
−33.925  v2  CMD   AddressDevice  slot=3 ep=0 @0x1091882a0
−33.925  v2  ENQ   CmdComplete    code=1 slot=3
−33.925  v2  PLACE CmdComplete    code=1 @0x109189d50 cyc=0
−33.925  v2  MSI-X addr=0x8020040 data=0x55
−33.925  v2  WR    0x2000 = 0x0                ← doorbell 0（コマンドリング）
−33.534  v2  RD    0x44   -> 0x18              ← USBSTS 読み（以降 5 秒間隔で 5 回）
```

その 2 秒前（−43.937 s）には、同じ slot 3 に対して Stop Endpoint が走っていた:

```
−43.936952 v1  CMD   StopEndpoint  slot=3 ep=2 @0x109188290
−43.936925 v1  ENQ   CmdComplete   code=1 slot=3
−43.936919 v1  PLACE CmdComplete   code=1 @0x109189d10
−43.936914 v1  MSI-X addr=0x8020040 data=0x55
−43.936912 v1  WR    0x2000 = 0x0                ← doorbell 0（コマンドリング）
−43.936871 v0  WR    0x1038 = 0x109189d28       ← ERDP（CmdComplete を回収）
−43.936870 v0  WR    0x103c = 0x109189d28
−43.936724 v0  ENQ   TransferEvent code=1  slot=3 ep=2 → PLACE @0x109189d20
−43.936717 v0  WR    0x200c = 0x2                ← doorbell 3（DCI 2）
−43.936592 v0  ENQ   TransferEvent code=1  slot=3 ep=3 → PLACE @0x109189d30
−43.936564 v0  ENQ   TransferEvent code=13 slot=3 ep=3 → PLACE @0x109189d40  (13=Stopped)
−43.936559 v0  WR    0x200c = 0x3                ← doorbell 3（DCI 3）
−43.936538 v0  WR    0x1038 = 0x109189d58       ← ERDP（この 3 個を回収）
```

**ERDP は最後に `0x109189d58` まで進んでいる。** ここが後で効く（ループの 22.8 秒間、
ERDP はこの値から 1 バイトも動いていない）。

そして 10 秒後、**−33.925 s に Address Device が 1 回だけ**走り、そこで
リングは **終わる**。ループはその **4 ms 後**に始まる。

### 3.2 決定的な事実: ループ中は xHCI にアクセスが無い

ループ窓（−33.921〜−11.118 s、22.80 秒）の中で xHCI の記録は **5 件だけ**
（`+` はループ入口からの経過秒）:

```
+0.387 s  v2 k=1 off=0x44 -> 0x18
+5.398 s  v2 k=1 off=0x44 -> 0x18
+10.400 s v2 k=1 off=0x44 -> 0x18
+15.407 s v2 k=1 off=0x44 -> 0x18
+20.418 s v2 k=1 off=0x44 -> 0x18
```

**kind 3/4/5（イベント生成・配置・MSI-X）は 0 件。kind 2（書き込み）も 0 件。**
つまり **xHCI モデルは「ループ中に何もしていない」し、ゲストも「何も要求していない」**。
vCPU 2 の 5 秒周期の `0x44` 読みは USBSTS（HCH/EINT/PCD）の監視で、
ループ本体の待ちとは無関係（ループを回している vCPU 0 ではない点に注意）。

→ **「xHCI がイベントを出さないからループが回る」のではなく、「ループに入った時点で、既に必要な完了が全部出終わっていた」。** これが今回の一番の収穫。

### 3.3 ループ中の他 vCPU

| vCPU | ループ中の主な PC | 意味 |
|---|---|---|
| 1, 2, 3 | `nt+0x507574`（`KeStallWhileFrozen+0x2d4`） | 最後の約 11 秒、DPC ウォッチドッグが他 CPU を止めている |
| 1, 2, 3（それ以前） | `nt+0x47fe4c`（`HalProcessorIdle+0x1c`）／`storport+0x14994` | アイドル、または StorPort の待ち |

**ループ中、他の vCPU は xHCI を触っていない。** つまり「別の CPU が割り込みや
レジスタ経由でこの待ちを解く」経路は無い（§6 の「ドライバ内部の待ち」という読みと整合する）。

---

## 4. ループ終了時の xHCI 状態（freezer が取った実物）

### 4.1 `v4f-xhcistate-xhci.txt`（全文）

```
usbcmd=0x5 halted=0 eventInterrupt=1 portChange=1
dnctrl=0x2 crcr=0x109188201 dcbaap=0x10918a000 config=0x10
iman=0x3 imod=0xc8 erstsz=1 erstba=0x109188000 erdp=0x109189d50
msixControl=0x8000 msixAddr=0x8020040 msixData=0x55 msixMasked=0 pendingVectors=0x0 messageSignalled=1 lineActive=0
commandRing.address=0x1091882b0 cycle=0
eventQueue.count=0 eventRingFullLatched=0
eventRing: segments=1 segmentIndex=0 offset=214 cycle=0 outstanding=1 capacity=256
          nextAddress=0x109189d60 dequeuePointer=0x109189d50
port[0] device=yes enabled=1 changeBits=0x0 readPORTSC=0x6a3
port[1] device=yes enabled=1 changeBits=0x0 readPORTSC=0x6a3
port[2] device=yes enabled=1 changeBits=0x0 readPORTSC=0xea3
port[3] device=no  enabled=0 changeBits=0x0 readPORTSC=0x2a0
slot[1] port=1 addr=1 devctx=0x10918b000 state=3 intTarget=0 eps=2
slot[2] port=2 addr=2 devctx=0x109219000 state=3 intTarget=0 eps=2
slot[3] port=3 addr=3 devctx=0x1092ff000 state=3 intTarget=0 eps=1
```

読み取れること:

- **`usbcmd=0x5` = RUN=1, INTE=1。`halted=0`。** コントローラは走っている。
- **`iman=0x3` = IE=1, IP=1。** 割り込みは有効で、保留中。
- **`outstanding=1`**（イベント 1 個が未回収）、`offset=214`（次に書く位置）、`cycle=0`、
  `nextAddress=0x109189d60`、`dequeuePointer=0x109189d50`。
  ＝ **ゲストの次に処理するイベントは `0x109189d50`（offset 213）で、そこに置かれた
  最後の Address Device の完了イベントはまだ回収されていない**。
  （最後の ERDP 書き込みは −43.937 s の `0x109189d58`。下位 4 bit を落とすと `0x109189d50` で、
  EHB=1 を立てた「ここまで処理した」の表明。その後ゲストは ERDP を書いていないので、
  `d50` に置かれたイベント＝offset 213 が未処理のまま。`outstanding=1` はこの 1 個。）
- **`commandRing.address=0x1091882b0 cycle=0`。** ここが重要（§4.2）。
- **`slot[3] ... eps=1`。** slot 3 はコントロール EP（DCI 1）だけになっている。
- `config=0x10` = MaxSlotsEn=16。

### 4.2 コマンドリングが `0x1091882b0` で止まっている理由

コマンドリングを PA から直接読んだ（`0x109188200` が base、`crcr=0x109188201`）。

```
[ 0] 0x109188200 ty=12 AddressDevice  cyc=0 slot=3
[ 1] 0x109188210 ty=17 SetTRDeq       cyc=0 slot=3
[ 2] 0x109188220 ty=11 DisableSlot    cyc=0 slot=3
[ 3] 0x109188230 ty=12 AddressDevice  cyc=0 slot=3
[ 4] 0x109188240 ty=15 ResetEndpoint  cyc=0 slot=3 ep=2
[ 5] 0x109188250 ty=12 AddressDevice  cyc=0 slot=3
[ 6] 0x109188260 ty=17 SetTRDeq       cyc=0 slot=3
[ 7] 0x109188270 ty=11 DisableSlot    cyc=0 slot=3
[ 8] 0x109188280 ty=12 AddressDevice  cyc=0 slot=3
[ 9] 0x109188290 ty=16 StopEndpoint   cyc=0 slot=3 ep=2
[10] 0x1091882a0 ty=12 AddressDevice  cyc=0 slot=3     ← 最後に実行された
[11] 0x1091882b0 ty=13 ConfigEndpoint cyc=1 slot=2     ← walker はここで停止（期待 cycle=0）
...
[31] 0x1091883f0 ty= 6 Link           cyc=1 -> 0x109188200
```

walker は `0x1091882b0` を見て **cycle bit が 0 期待に対し 1** なので「まだゲストが
pubish していない」と判断して止まる。**これは正しい動作**（xHCI 1.2 §4.9.2 の
Producer Cycle State）。**つまりリングは健全で、詰まっていない。**

そして **`0x1091882a0`（最後の Address Device）は実行済みで、成功イベントも置かれている**
（§3.1 の `PLACE CmdComplete @0x109189d50`）。

### 4.3 イベントリングの実物（RAM から）

`erstba=0x109188000` → `ERST[0] = { base=0x109189000, size=256 }`。1 セグメントのみ。

cycle bit の連続区間:

```
offset   0..213   cycle=0   (214 TRBs)
offset 214..255   cycle=1   ( 42 TRBs)
```

`offset=214` が「次に書く所」なので、**`cycle=0` で書かれた最後のイベントは offset 213**。

```
offset 213: dw0=0x091882a0 dw1=0x00000001 dw2=0x01000000 dw3=0x03008400
            type=33 (Command Completion) code=1 (Success) slot=3 ep=0
            param = 0x1091882a0  ← 最後の Address Device の TRB アドレス
```

**「最後の Address Device の完了イベントが、リングの最後の 1 個として置かれ、ゲストはまだ回収していない」** ことが実物で確認できた。`erdp=0x109189d50` はそのイベント（`0x109189d50`）を指しており、**ゲストはその後 ERDP を進めていない**。

### 4.4 ループのオブジェクト（スタックから）

ループ中の vCPU 0 の SP は 2 種類だけ:

```
SP=0xfffff803116181a0  x162
SP=0xfffff80311618190  x 56
```

SP から読むと、`+0x118` に `usbxhci+0x47a50`（ループ関数の先頭）、
`+0x138` に `usbxhci+0x47a98`（述語呼び出しの戻り番地）が残っている。
前回ノート §7.3 と同じ「ループ関数＋述語のフレームが生きたまま」の形。

---

## 5. xHCI 1.2 との差異（仕様節番号と `file:line`）

以下は「実装が仕様と違う」箇所。**今回のループと関係しうるのは D-1 と D-2** だが、
D-1 は「実在する食い違い」までで、ループの原因だとまでは言えない（§6）。

### D-1. Address Device で捨てた Endpoint Context を、ゲスト RAM 上でゼロに戻していない ★

- 仕様: xHCI 1.2 **§4.6.5**（Address Device Command）は、Device Context を
  「入力コンテキストの内容で初期化する」と定める。Slot Context の
  **Context Entries（§6.2.2 Table 6-4 DW0[31:27]）** が「有効な Endpoint Context の
  個数」を表し、そこに含まれない DCI の Endpoint Context は **Disabled
  （§6.2.3 Table 6-6 の state=0）** として読める状態でなければならない。
- 実装: `addressDeviceLocked` は `slot.endpoints = [1: endpoint]` で
  **モデル内部の EP 集合を DCI 1 だけに置き換える**（`XHCIController.swift:1192`）。
  ところが `writeDeviceContextLocked` は「**いま存在する EP だけ**」を書く
  （`:2357` の `for (dci, endpoint) in slot.endpoints where dci != 1`）。
  消えた DCI 2..31 の Endpoint Context は **ゲスト RAM に前の内容が残ったまま**。
- 実測（freeze した RAM の実物）: slot 3 の Device Context `0x1092ff000`

  ```
  SLOT dw3=0x18000003 -> state=3(Configured) devAddr=3 ctxEntries=1
  EP1 dw0=0x00000001 state=1(Running) type=4(Control)  deq=0x09188df0 cyc=1
  EP2 dw0=0x00000001 state=1(Running) type=2(Bulk OUT) deq=0x2b0f7a00 cyc=1
  EP3 dw0=0x00000001 state=1(Running) type=6(Bulk IN)  deq=0x2b0f7400 cyc=1
  ```

  **`ctxEntries=1` なのに、EP2/EP3 は `state=Running` のまま残っている。**
  モデル側のダンプ（`slot[3] ... eps=1`）は「EP2/EP3 はもう無い」と言っている。
  ＝ **モデルとゲスト RAM の見え方が食い違っている。**
- 帰結: ドライバが `Context Entries` を読み直さずに EP2/EP3 の
  Endpoint Context を参照すると、**「Running なのにモデルは追跡していない EP」**
  を掴む。これは「完了が来ない」待ちを作りうる。
- 確信度: **「食い違いが実在する」は 高**（RAM の実物）。
  **「これが今回のループの原因」は 低〜中**（`[obj+0x6c]` はドライバの
  ソフトウェアオブジェクトで、Device Context とは別物のため）。
- なお、コマンド完了イベント自体は **副作用の後**に積まれている
  （`executeCommandLocked` が switch を抜けた後に `enqueueEventLocked`。
  `:1098-1103`）。**「イベントが先に載る」という当初の見立ては誤りだった**ので
  ここで訂正する。
- 今回の観測との対応: ループの待ち対象 `[obj+0x6c]` は、この
  「Address Device で EP を総入れ替えした」直後に **3（保留中）のまま**残った。
  ドライバ側の完了処理（`[obj+0x6c]` を 0/2 にする側）は
  **コントローラからの次の通知**を待っているが、モデルはもう何も出さない（§3.2）。

### D-2. IMOD（Interrupt Moderation）を保存するだけで使っていない ★

- 仕様: xHCI 1.2 **§4.17.2 / §5.5.2.4**（IMOD）。IMOD は「割り込みをまとめる
  時間」を指定する。IMODI（µs 単位）はタイマ機構、IMODC はカウンタ機構で、
  どちらか先に成立したほうで割り込みを上げる。片方が 0 ならその機構だけが無効。
- 実装: `case Runtime.imod: imod = value`（`XHCIController.swift:767-768`）だけで、
  **割り込みのタイミングを決める経路は `imod` を読んでいない**。`imod` の全出現は
  宣言 `:265`、ゲストへの返却 `:657`、書き込み `:767-768` の 3 箇所のみ。
- 実測: ゲストは `imod=0xc8`（IMODI=200 = 200 µs、IMODC=0）を設定していた（freeze ダンプ）。
  つまり **ゲストは 200 µs のタイマでまとめる設定**なのに、モデルは `imod` を一切見ない。
  実測は **イベントが動いた 25.5 秒間に 1275 イベント / 54 MSI-X**。
  最も集中した 1 秒（−56.87 s から）では **1249 イベント / 39 MSI-X**。
- **「毎イベント 1 割り込み」では無い。** 実装には `messageSignalled` ラッチがあり
  （`:251`, `:2218-2224`）、IP が立ってから MSI-X を送るのは 1 回だけ。
  次を送るのはラッチが下りたとき、つまり `updateInterruptLocked` が
  IP の低下を見たとき（`:2226`）。
- その IP を下ろしているのは、実測では **ERDP への書き込み**だった
  （`:789-791` で `iman &= ~pending; messageSignalled = false`）。
  リング上は **MSI-X 54 回に対し ERDP 書き込み 53 回**で、ほぼ 1 対 1。
  各 MSI-X の後に来る最初の ERDP までの遅れは**中央値 1.9 ms**（p90 17.4 ms、最大 37.8 ms）。
  **IMAN への書き込みは 0 回**（ゲストは IMAN.IP を直接クリアしていない）。
- つまり **間引きの幅を決めているのは IMOD ではなく「ゲストが ERDP を書く速さ」**。
  仕様上は IMODI の経過で決まるべきところが、実装では
  **「ERDP 書き込み 1 回につき MSI-X 1 回」に結合**している。
- 注意（重要）: この Run では **モデルのほうが IMOD より強く間引いている**。
  同じ区間のイベント列に IMODI=200 µs を素直に当てはめると、割り込みは
  **594 回**になる（最多の 1 秒では **581 回**）。実測は全区間 54 回・最多秒 39 回。
  **つまり「割り込みが多すぎた」のではない。むしろ仕様どおりに直すと
  割り込みは約 10 倍に増える。** 問題は回数ではなく、**間引き方が
  「200 µs の時間窓」ではなく「ゲストの ERDP 書き込み」で決まっている**こと。

### D-3. 割り込み先（Interrupter Target）を保存するだけで使っていない

- 仕様: xHCI 1.2 **§6.2.2 Table 6-4 DW2[31:22]**（Slot Context の Interrupter
  Target）と **§4.17.1**「イベントは、そのスロットが指定した interrupter の
  イベントリングに書かれる」。
- 実装: `slot.context.interrupterTarget = input.slotContext.interrupterTarget`
  （`XHCIController.swift:1285`）で保存するが、**イベントを積む経路
  （`enqueueEventLocked` → `flushEventsLocked`）は常に唯一の `eventRing` に書く**
  （`:2134-2196`）。`interrupterTarget` を読む箇所は無い。
- 実測: 今回のゲストは **interrupter を 1 個しか使っていない**（`erstsz=1`、
  `erstba=0x109188000`、全スロット `intTarget=0`）ので **実害は出ていない**。
  ただし「複数 interrupter を使うゲスト」では全イベントが 0 番に集まる。

### D-4. イベントリング満杯時の報告が「1 個だけ」で、以降の抑止が無い

- 仕様: xHCI 1.2 **§4.9.4 / §6.4.2.8**。Event Ring Full のときコントローラは
  **Host Controller Event TRB（type 37）を 1 個**書き、**それ以上は書かない**
  （リングが空くまで待つ）。
- 実装: `if eventRingFullLatched && ring.hasSpace { ... write overflow ... }`
  （`XHCIController.swift:2156-2168`）。1 個書いたら `eventRingFullLatched = false`
  （`:2165`）にするので、**次のイベントでまた通常イベントを書きに行く**。リングが
  「1 個空いた瞬間に通常イベントで埋まる」動きになり、**「満杯を報告して
  待つ」という仕様の意図（ゲストに処理させる）が弱まる**。
- 実測: 今回は `eventRingFullLatched=0`、`eventQueue.count=0` で
  **満杯は起きていない**（`outstanding=1` のみ）。よって今回のループには
  寄与していない。**将来の負荷時に効く差異**として記録する。

### D-5.（参考）MSI-X は 1 ベクタ固定

- 仕様: 複数ベクタを許す（§6.1）。実装は `msixTable[0]` しか持たない
  （`XHCIController.swift:2220`, `:2239-2242`）。
- 実測: ゲストも 1 本しかプログラムしていない（`msixAddr=0x8020040`,
  `msixData=0x55`, mask 0）。**今回の実害なし。**

> 参考として、**USBSTS は仕様どおり**だった。BAR オフセット `0x44` は
> operational（`0x40`）+ `0x04` = **USBSTS** で、リング記録の
> `RD 0x44 -> 0x18` は「HCH(bit0)=0 / EINT(bit3)=1 / PCD(bit4)=1」を意味する。
> これは freeze ダンプの `halted=0 eventInterrupt=1 portChange=1` と完全に一致する。
> なお本ノートの初稿ではこの `0x44` を「PORTSC[0]」と書いていたが、誤りだったので
> **USBSTS** に訂正した。（PORTSC[0] は `0x440` で、リングにも `RD 0x440 -> 0x6a3` として別に出ている。）
> `usbcmd=0x5`（RUN=1, INTE=1）と `halted=0` も §5.4.1 / Table 5-20 どおり。

---

## 6. 原因の仮説と確信度

### 仮説

**ループは「xHCI の通知待ち」ではなく、既にモデルから通知を受け取った後の
「ドライバ内部の状態遷移待ち」である。** ループ中に xHCI へのアクセスが
一切ない（§3.2）ことから、**モデルが何かを出し渋っているのではなく、
出し終わった後にドライバ側が `[obj+0x6c] = 3` を 0/2 へ進められずにいる**、
と読むのが観測に最も合う。

その「進められない」背景として、xHCI モデルには
**D-1（捨てた Endpoint Context がゲスト RAM に Running のまま残る）** と
**D-2（IMOD を無視し、間引きをゲストの ERDP 書き込みに依存させている）** という 2 つの実装差がある。
D-2 は割り込みのタイミングをゲストの ERDP 書き込みに縛る。D-1 はドライバが古い EP 状態を掴む余地を作る。
**ただし、どちらが 0x133 の直接原因かは、この計測だけでは決められない。**
実際、モデルの現状は**割り込みをむしろ強く間引いている**（54 回 vs 仕様どおりなら 594 回）ので、
「過剰割り込みで DPC が長引いた」という筋書きはこの Run では成り立たない。
残る論点は**回数ではなく、割り込みが ERDP 書き込みに同期してしまうタイミングのずれ**。

### 根拠（観測と一対一で対応するもの）

| 根拠 | 観測 |
|---|---|
| ループ中 xHCI へのアクセスが 0 | §3.2（22.8 s で 5 件、すべて USBSTS 読み） |
| ループ中イベント生成・配置・MSI-X が 0 | §3.2（kind 2/3/4/5 = 0） |
| ループ直前 12 秒に 7 コマンド（Reset EP → Address → SetTRDeq → Disable → Address → Stop EP → Address） | §3.1 |
| 最後の Address Device の完了イベントが「置かれたが未回収」 | §4.3（offset 213, `param=0x1091882a0`） |
| その直後に slot 3 の EP が `[1:control]` に総入れ替え | §4.1（`slot[3] eps=1`）+ `:1192` |
| ゲスト RAM 側は EP2/EP3 が `Running` のまま（モデルと不一致） | §5 D-1（実物の Device Context） |
| ゲストは ERDP を進めていない | §4.1（`erdp=0x109189d50` = 最後のイベント） |
| IMOD=0xc8 を設定しているが、割り込み間引きの判断に使われない | §5 D-2（`:767-768`、`:657` はゲストへの返却のみ） |
| MSI-X 54 回に対し ERDP 書き込み 53 回（遅れ中央値 1.9 ms） | §5 D-2（リング上の順序） |
| 割り込みは 1 本・マスク無し・抑止 0 件 | §3.2（kind 6 = 0）、§4.1 |
| 他 vCPU は xHCI を触らず `KeStallWhileFrozen` で停止 | §3.3 |

### 確信度

- **「ループは xHCI の通知待ちではない」**: **確信度 高**。ループ 22.8 秒間で
  xHCI への読み書きは 5 件（すべて USBSTS）、イベント生成・配置・MSI-X は 0 件。
  取りこぼしは `dropped=0`（リングのヘッダに記録）で否定できる。
- **「D-1（捨てた EP Context が RAM に Running で残る）は実在する」**: **確信度 高**。
  freeze した RAM の slot 3 が `ctxEntries=1` なのに EP2/EP3 が `state=Running`。
- **「D-1 が今回のループの原因」**: **確信度 低〜中**。`[obj+0x6c]` は
  ドライバのソフトウェアオブジェクトで、Device Context とは別物。
  両者を結ぶ証拠は今回取れていない。
- **「IMOD 無視が DPC 長期化の一因」**: **確信度 低**。IMOD が無視されているのは
  実装を読んで確実（`:767-768` のみ、割り込み経路からの参照 0）。ただし実測では
  1275 イベントに MSI-X 54 回で、`messageSignalled` ラッチが既に強く間引いている。
  仕様どおり IMODI=200 µs を実装すると**回数はむしろ約 10 倍に増える**（594 回）。
  **「IMOD を実装すれば今回のループが消える」とは言えない。**
- **「D-3/D-4/D-5 は今回の原因ではない」**: **確信度 高**。実測で
  該当状態（複数 interrupter・満杯・複数ベクタ）が起きていないことを確認した。

### 反証しておくこと

- 「xHCI がイベントを出さないからループする」は **誤り**。ループに入る前に
  必要なイベントは出終わっている（§3.1）。**足りないのはイベントではなく、
  イベントの後に来るはずの「状態の確定」**。
- 「コマンドリングが詰まっているから」も **誤り**。walker の停止は
  cycle bit の正常な判定（§4.2）。リングは空いている。
- 「コマンド完了イベントが副作用より先に載るから」も **誤り**（当初の私の見立て）。
  実装は副作用の後にイベントを積む（`:1098-1103`）。**この説は撤回する。**

---

## 7. 一時変更の撤去（証拠）

作業後に以下を確認した。

- `grep -rn TEMPORARY Sources/` → **0 件**
- 復元は `scratchpad/v4f-xhcistate-main.orig.swift`（md5 `14d42c3b6d506d639f78d4bd3d8428e2`）
  と `scratchpad/v4f-xhcistate-xhci.orig.swift`（md5 `3ae73f92dc0b017183fa9a36ff2956cd`）から。
  復元後の実ファイル `Sources/vmm/main.swift` / `Sources/VMMCore/XHCIController.swift` の
  md5 は **それぞれ上記と一致**することを確認した。
- `swift build` → `Build complete!`
- `git diff` → **空**（0 行）。`git status --porcelain` は
  `?? vmm_research/external` の 1 行のみで、これは**この作業より前から存在する
  未追跡のシンボリックリンク**（Nov 19 作成）。今回の変更ではない。
- 起動した VMM / feeder / key 送出の PID（`8777`, `8780`, `8773`, `11714`, `11718`, `11712`）は
  **すべて終了済み**（`ps -p` で確認）。他の作業の VMM（`13118`）は**私が停止したものではない**
  （現在は本人の作業終了により既に居ない）。

---

## 8. 次にやるべきこと（優先順）

1. **`[obj+0x6c]` を書く側を特定する。** 今回も「読む側」しか見えていない。
   `usbxhci+0x19718`（`+0x19750` の `blr` 経由でループを呼ぶ関数）の
   `.pdata` unwind info からフレームサイズを取り、`obj+0x6c` への store を
   全走査する。**これが「3 を 0/2 にする主体」**。
2. **D-1 の修正を試す。** Address Device（と Disable Slot）で捨てた DCI の
   Endpoint Context を、ゲスト RAM 上で **state=Disabled にゼロ埋め**する。
   `Context Entries` と実体が一致するようになる。**ドライバが古い EP を
   掴まなくなるか**を判定できる。
3. **D-2（IMOD）を実装する。** `imod` の IMODI と IMODC を読み、
   200 µs の時間窓（と IMODC のカウンタ）で MSI-X をまとめる。
   今は `messageSignalled` ラッチで**ゲストの ERDP 書き込みに律速**されている。
   ただし **この Run の実測では、仕様どおりにすると割り込み回数は
   54 回 → 約 594 回へ増える**（§5 D-2）。「回数を減らす」目的ではなく
   **タイミングを仕様に合わせる**目的の変更だと理解してから着手する。
4. **D-4（Event Ring Full）の意味を仕様どおりに。** 満杯報告後は
   「ゲストが ERDP を進めるまで通常イベントを書かない」に変える。
5. 余力があれば D-3（interrupter target）と D-5（複数ベクタ）。優先度は低い。

---


## 追記（依頼側の判断）

- この計測は、イベントリングの修正（4cd7647）の**前**のコードで行った。
- ループに入る前の 12 秒、Windows は CD-ROM（slot 3）に対して Reset Endpoint → Address Device → Set TR Dequeue → Disable Slot → Address Device を繰り返している。これは USB の装置の回復（作り直し）の動き。**回復に入った理由は、この 60 秒の窓より前にある。** 完了のイベントが消えて BOT のコマンドが時間切れになり、回復に入った、という筋が自然で、4cd7647 で直したイベントの上書き・破棄と合う。
- ループの最中、VMM の側には取りこぼし（dropped=0）も、送らなかった割り込みも無かった。最後のイベント（offset 213、Address Device の完了）はサイクルビット 0 で正しく置かれ、MSI-X も送っている。待ちの正体は、回復の途中のドライバの状態（D-1 の、Endpoint Context が RAM 上で Running のまま残る食い違いが関わる可能性）。
- 次: 4cd7647 を入れた VMM でインストールを試し（作業 H）、回復そのものに入らなくなるかを見る。入るなら D-1 を直す。

## 追記（2026-11-22）: D-1 を直した

- 直したコミット: テストは e15469a、修正は acf5987。
- 修正の中身:
  - `writeDeviceContextLocked` は、モデルに無い DCI 2〜31 について、RAM の Endpoint Context の EP State（DW0 bit 2:0）を 0（Disabled）にする。ほかのフィールドは残す（QEMU の xhci_disable_ep と同じ）。
  - Deconfigure のあとと、EP0 しか残らない Configure Endpoint のあとは、Slot State を Addressed にする（§4.6.6）。
  - Reset Device のあとは、Context Entries を 1 にする（§4.6.11）。
- ついでに見つかったテストの不具合: fixture が Device Context を Slot ごとに 0x80 間隔（E2E は 0x100）で置いていて、Slot 同士が重なっていた。1 KiB 間隔に直した（テストは b5689cd、直しは 786aba7）。
- 確かめたこと:
  - swift test は 900 件すべて通過。
  - Linux は USB の CD-ROM を認識して /bin/sh まで起動した。
  - Windows は Setup の言語選択の画面まで出た（Qwen の読み）。
  - インストール全体はこの修正のあと流していない。
- 直していない差異:
  - Address Device の Slot State の検査（Context State Error）。
  - enum の `.enabled` は、仕様の Default を意味している（名前と意味のずれ）。
