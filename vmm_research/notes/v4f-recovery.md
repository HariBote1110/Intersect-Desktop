# 作業J: CD-ROM の装置回復が「最初に走った瞬間」を一時計測で捕まえた

対象: `wt-win2/vmm_research/tools/vmm`（HEAD `468768a`。イベントリング修正 4cd7647 を含み、
書き換え中の TRB の読み直し `e9c53ba` / `6b2f70e` は**含まない**。あれは `main` 側にある）
観測 Run: `v4f-recovery`（2026-11-20 10:01〜10:13 JST。トレース区間 676.07 s、freeze まで）
証拠: `scratchpad/v4f-recovery-xhci.txt`（7.5 MB / 119,251 行、追記のみで巻き戻らない全履歴）、
`v4f-recovery.log`、`v4f-recovery-freeze.png`、`v4f-recovery-w001..w042.png` と `v4f-recovery-watch.log`
本番コードは変更していない。計測は `// TEMPORARY` の一時変更だけで、最後に全撤去した（§10）。

---

## 0. 結論（先に要点）

1. **停止コードは `DPC_WATCHDOG_VIOLATION (0x133)`。** 画面の読みは Kimi による（§2）。
2. **回復の最初の操作は、freeze の 37.028 秒前の `Stop Endpoint (slot 3, DCI 2)`。**
   それから 3.7 ms 後に `PORTSC.PR`（port 3）1 回目、38.5 ms 後に 2 回目、73 ms 後に
   `Address Device (slot 3)`、2.00 秒後に `Set TR Dequeue Pointer (slot 3, DCI 2)`。
   **これより前に回復らしい操作は、媒体マウント時（−666.4 s、停止の 629 秒前）の
   `Reset Endpoint` + `Set TR Dequeue` 2 組だけ**（§5）。
3. **回復が始まる 20.009 秒前、ゲストは CD-ROM に `TEST UNIT READY` の CBW を 1 個渡したところで止まっている。**
   `bot-cbw` → `doorbell dci=2` の直後から、**20.009 秒間トレースに 1 行も出ない**。
   （この間も 5 秒ごとの `USBSTS` 読みだけは続いており、それは回数サンプルに残っている。
   転送を進める動き＝ドアベル・コマンド・BOT は 0 件。）
   **この CBW の CSW は、ゲストが取りに来ないまま port reset で捨てられた**（捨てた瞬間の行は無い。§9-7）。
   全 Run で CBW 14,777 個・CSW 14,776 個、**CSW が返らなかったコマンドはこの 1 個だけ**（§6）。
4. **TRB の torn read は 0 件**（全 Run、`trb-torn-totals events=0 distinct=0`）。60 秒の窓でも 0 件。
   この Run の木（`468768a`）には読み直しの修正（`e9c53ba` / `6b2f70e`）がまだ入っていないので、
   **torn read は「修正前の木でも」今回の停止には関与していない**。窓の中身は `trb-guest-owned`
   （ゲストがまだ所有している正常な状態）608 件 / 50 アドレスだけで、これは異常ではない（§7）。
5. つまり **xHCI モデルは、止まる前も止まっている間も何もしていない**。最後のコマンドまで
   遅延は中央値 92 µs・最大 5.2 ms で、CBW と CSW の対応は最後の 1 個を除いて完全。
   **ゲスト側が、CBW を 1 個置いてアウト側のドアベルを鳴らしたあと、IN 側（CSW を読む）TRB を
   公開するのをやめ、そのまま 20.009 秒間、USB の転送を 1 つも進めなかった**
   （この間も 5 秒ごとの USBSTS 読みだけは続く）。
   そして 20.009 秒後に回復が始まり、**その 1 周目は成功している**（−35.0258 の `TESTUNIT` は
   202 µs で CSW を受けた）。その十数秒後に画面が BSOD へ変わり（`w041` 10:12:38 はまだ 5 %、
   `w042` 10:13:00 が BSOD）、freeze は 10:13:06 ごろ（§5）。

---

## 1. 観測の作り方

| 仕掛け | 実装 | 内容 |
|---|---|---|
| 追記専用ログ | 新規 `Sources/VMMCore/XHCITraceLog.swift`、`VMM_XHCI_TRACE_FILE` | `CLOCK_MONOTONIC` ns 付きの 1 行 1 イベント。**リングではなく追記のみ**なので、走行全体が残る |
| リングの覗き見 | `XHCIRing.swift` の `XHCITRBSnapshot.read` | 8 回読み直しても定まらない TRB を `trb-torn`、サイクルビットがゲストのままの TRB を `trb-guest-owned` として記録 |
| BOT の状態 | `USBBOT.swift` | `bot-cbw` / `bot-data-start` / `bot-data-end` / `bot-csw`（`since-cbw-us` 付き）、`bot-state` |
| コマンド | `XHCIController.swift` | `Stop/Reset Endpoint`・`SetTRDequeue`・`DisableSlot`・`AddressDevice` を、**実行直前の dequeue / cycle / stopped / halted / queued** と完了コード付きで記録 |
| レジスタ | 同上 | `USBSTS` / `PORTSC` の読みは**回数だけ**数え、5 秒ごとのサンプルと合計を最後に 1 行で書く |
| 凍結 | `main.swift`、`VMM_FREEZE_ON_RESET=1` | PSCI `SYSTEM_RESET` を捕まえ、**全 vCPU が `hv_vcpu_run` の外に出た状態で** xHCI/BOT を吐いて終了（再起動しない） |

環境は他の Run と同じ。ISO `/Volumes/ExtendSSD-W/…26300_9457.iso` は `O_RDONLY` で開いただけで、
ExtendSSD-W には何も書いていない。OOBE・アカウント・ネットワーク・パスワードの設定には入っていない
（インストールの「5%」で停止）。ディスクは新規 64 GiB スパース（`v4f-recovery-nvme.img`）、
変数ファイルも新規（`v4f-recovery-vars.fd`）。VMM は `setsid` でデタッチ起動した。

---

## 2. 停止コード（Kimi の読み）

`v4f-recovery-freeze.png` の読み:

> "Your device ran into a problem and needs to restart. We'll restart for you.
> Stop code: DPC_WATCHDOG_VIOLATION (0x133)"

ログ側の対応する行（`v4f-recovery.log` 260 行目）:

```
[v2] TEMPORARY: vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff8007a4d1804; freezing
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff8007a4d1804 (resetting)
[v2] TEMPORARY: frozen on psci-reset; exiting
```

`pc` の下位 5 桁は `…d1804` で、作業 E/F/K の全 Run と同じ。freeze した画面の md5 は
`8690b229844e8bc8839acc37bf6e8b11` で、`v4f-install3b-w037.png` / `v4f-install4-bsod.png` の BSOD と同一。

停止の直前まで、画面は「Windows 11 をインストールしています／5% 完了しました」だった
（`v4f-recovery-w036.png` 10:12:23 と `w041.png` 10:12:38 の Kimi の読み）。
BSOD の絵が出るのは `w042.png` の 10:13:00 で、`w041` はまだインストーラの 5 %。
つまり画面が BSOD に変わったのは 10:12:38〜10:13:00 の間で、**回復が始まった後のこと**。

---

## 3. 時刻表（freeze = 0、負が過去。T は trace の生値）

| 相対 | T | 事象 |
|---|---|---|
| −676.07 〜 −675.62 | 1331850397… | ファームウェアの列挙: port 1/2/3 reset（PED=0）→ `AddressDevice` ×3 |
| −667.16 〜 −666.97 | 1331859306… | UEFI の再列挙（同じ 3 ポート） |
| −666.41 〜 −666.40 | 1331860057… | **媒体マウント時の回復**: `opac`(0xAC) len=3208 が 2 回。どちらもデータ段を返せず IN 側が STALL し、ゲストが `ResetEndpoint slot=3 dci=3 halted=1` + `SetTRDequeue` で解除 → その後 CSW（`status=1`, residue=3208）を読む。これと `REQUESTSENSE` の組が 2 回、最初の CBW から最後の CSW まで 0.9 ms（code は全て 1） |
| −666.40 〜 −57.66 | — | **約 609 秒のアイドル**。CD-ROM へは `GETEVENT`(0x4A) が 1 秒に 1 回だけ（この間 605 個、Run 全体で 607 個）。Setup の画面で待っていた時間 |
| −57.553 〜 −57.038 | 1332468909… | **CD-ROM からの実データ転送開始**（インストールが 5 % に進んだ区間）: 0.515 秒で CBW 2,136 個（`READ10` 1,409 + `TESTUNIT` 727）、43.39 MiB |
| −57.0376 | 1332469425195 | **最後の CBW（`TESTUNIT`, len=0）と、その 20 µs 後の最後の `doorbell dci=2`** |
| −57.0376 〜 −37.0284 | — | **この 2 行を最後に、20.009 秒間 doorbell も BOT も cmd も port-reset も 1 行も無い**（＝USB の転送が 1 つも進んでいない）。5 秒ごとの USBSTS 読みだけは 4 回続く |
| −37.0284 | 1332489434394 | **回復の最初の操作: `Stop Endpoint slot=3 dci=2`** |
| −37.0246 / −36.9899 | 1332489438133 / 1332489472901 | `PORTSC.PR`（port 3）2 回 |
| −36.9550 | 1332489507754 | `Address Device slot=3` |
| −35.0262 | 1332491436604 | `Set TR Dequeue Pointer slot=3 dci=2`（dequeue=4782553600） |
| −35.0258 | 1332491436933 | 回復後**唯一**のコマンド: `TESTUNIT`、CSW は 202 µs 後に正常（`status=0`） |
| −31.014 | 1332495448… | リング歩行 2 件（アドレス 4782553632 / 4753421280）だけ |
| 0.000 | 1332526462776 | freeze（`SYSTEM_RESET`）。**slot 3 の eps は `[1]` のみ** |

freeze の実時刻は **10:13:06 ごろ**（`v4f-recovery-xhci.txt` の mtime 10:13:06、`v4f-recovery.log` は 10:13:07。
画面の BSOD は `w042` の 10:13:00 で、freeze はその数秒後）。したがって
−57.04 s ≒ 10:12:09、−37.03 s ≒ 10:12:29（画面の時刻との対応は数秒の幅がある）。
確かなのは「10:12:38（`w041`）の時点で、まだインストーラの 5 % だった」こと。

---

## 4. 決め手の行（freeze 前 60 秒の窓から、そのまま）

```
T 1332469424499000 bot-cbw tag=1620182368 op=TESTUNIT len=0 in=0 cb=000000000000
T 1332469424526000 doorbell slot=3 dci=2 tds=0
T 1332469424602000 bot-csw tag=1620182368 status=0 residue=0 since-cbw-us=131
T 1332469424621000 doorbell slot=3 dci=3 tds=0
T 1332469425195000 bot-cbw tag=1620182368 op=TESTUNIT len=0 in=0 cb=000000000000   ← 最後の CBW
T 1332469425215000 doorbell slot=3 dci=2 tds=0                                     ← 最後の doorbell
T 1332489434394000 cmd StopEndpoint slot=3 dci=2 trb=4753421168 dequeue=4782553920 cycle=1 stopped=0 halted=0 queued=0
```

読み方:

- 1 個前の `TESTUNIT` は、CBW から **131 µs** で CSW が返っている。**最後の 1 個だけ CSW が無い。**
- 最後の CBW の 20.000 µs 後に `doorbell dci=2`（CBW の置き場所）がある。**しかし、その後に
  `dci=3`（CSW を取りに来る IN 側）のドアベルが 1 回も無い。** ドアベルは 44,146 件すべて素通しで
  記録している（間引きの対象外）ので、この欠落は確かな事実。ゲストは「CBW を置いてアウト側の
  ドアベルを鳴らす」までは進み、「CSW を読む TRB を置いてイン側のドアベルを鳴らす」に進まなかった。
- `trb-torn` はこの 20 秒の間も 0 件。（`trb-guest-owned` の印字が無いことは「歩いていない」証拠には
  ならない — 同じ (アドレス, ラベル) の組が 21 回目以降は数えるだけだから。§9-2 を見ること。）

窓（−60 s 〜 0）の内訳: イベント 13,414 件 = `doorbell` 5,696 / `bot-cbw` 2,140 /
`bot-csw` 2,139 / `bot-data-start`・`-end` 各 1,412 / `trb-guest-owned` 608 行（50 アドレス。
うち 587 行は同じアドレスの再訪で `n=` が付く）/ `cmd` 3 / `cmd-done` 2 / `port-reset` 2 /
`trb-torn` **0**（+ `freeze` 1 行）。

レジスタ読みの推移（5 秒サンプル、`usbsts` / `portsc` の累計）:

| 相対 | usbsts | portsc | 5 秒の増分 |
|---|---|---|---|
| −60.31 | 137301 | 279 | +1 / 0 |
| −55.30 〜 −40.29 | 137302 〜 137305 | 279 | +1 / 0（毎回同じ） |
| −35.281 | 137310 | 316 | **+5 / +37**（この 5 秒に回復の開始が入る） |
| 合計 | 137310 | 317 | —（サンプル 316 の後に PORTSC があと 1 回） |

止まる前の 20 秒は、ゲストは USBSTS を 5 秒に 1 回読むだけ（PORTSC は読まない）。
回復に入った区間でだけ PORTSC の読みが 37 回に増える。**「ゲストが USB の転送を進めていない」ことが数字で出ている。**

---

## 5. 回復の最初の操作と、その直後の状態

最初の操作は **`Stop Endpoint`（slot 3 = CD-ROM、DCI 2 = Bulk OUT）**。ログの値は

```
cmd StopEndpoint slot=3 dci=2 trb=4753421168 dequeue=4782553920 cycle=1 stopped=0 halted=0 queued=0
cmd-done StopEndpoint slot=3 code=1
```

- `dequeue=4782553920` (`0x11d0ffb40`)、`halted=0` / `stopped=0` / `queued=0`。
  **エンドポイントは Running（halted=0）で、モデルの数え上げ上は保留中の TD も無かった**
  （＝モデル側に未完了の転送は無い）。
- 完了コード `1` = Success。つまり「止めるものが無いのに止めた」形。
- `halted=0` なので、**BOT のストール（CLEAR_FEATURE で解除する種類の停止）ではない。**
  作業 F の追記にあった「Reset Endpoint（halted=1）→ SetTRDequeue」とは別の形で、
  こちらは**タイムアウトによる取り消し**の形。

続き:

| 相対 | 操作 | 記録された値 |
|---|---|---|
| −37.0246 | `PORTSC.PR` port 3 | 書き込み時の `enabled=1`（PED=1 のままリセット） |
| −36.9902 | `doorbell slot=3 dci=1`（EP0） | — |
| −36.9899 | `PORTSC.PR` port 3 | 2 回目。`enabled=1` |
| −36.9550 | `Address Device slot=3` | `trb=4753421216`。**この時点で slot 3 の eps は `[1]` に戻る**（実装が `slot.endpoints = [1: …]` で置き換える） |
| −35.0262 | `Set TR Dequeue Pointer slot=3 dci=2` | `dequeue=4782553600`（`0x11d0ffa00`、元の位置から 320 バイト＝20 TRB 手前）、`cycle=1`、完了コード `1` = **dci 2 はこの時点で存在していた** |

そして **freeze の瞬間、slot 3 の eps は `[1]` だけ**:

```
freeze slot=3 port=3 addr=3 ctx=4755288064 eps=[1]
freeze-slot3-dci1 dequeue=4753423440 cycle=1 halted=0 stopped=0 awaiting=0 pendingBytes=0 queued=0
bot-state open=[none] in-halted=0 out-halted=0 halt-after-status=0
```

- `SetTRDequeue` が −35.026 に**詳細付き**（`dequeue=` が出ている）で成功している以上、その時点で dci 2 は
  存在していた（`setTRDequeuePointerLocked` は該当 DCI が無ければ `endpointNotEnabled` を返す実装）。
  ところが `Address Device`（−36.955）は実装上 `slot.endpoints = [1: …]` で置き換えるので、
  **−36.955 と −35.026 の間に `Configure Endpoint` が 1 回入っている**（記録対象外なので行は無い）。
  つまり順序は **Stop Endpoint → port reset ×2 → Address Device → Configure Endpoint → Set TR Dequeue** で、
  Windows の回復の定型どおり。**この時点では回復は正常に進んでいた。**
- そして −35.0258 の `TESTUNIT` は、この復活した dci 2 を通って **202 µs で CSW を受け取っている**
  （`status=0`）。**回復の 1 周目は成功している。**
- −31.0141 / −31.0140 に、リング歩行の記録が 2 件だけある。アドレスで読むと**別々のリング**:
  `4782553632` = `0x11d0ffa20` は **dci 2 のリング**（`SetTRDequeue` が与えた `0x11d0ffa00` の
  32 バイト後。全 Run でこのアドレスに付いたラベル 21 件のうち 20 件が `slot3.dci2`）、
  `4753421280` = `0x11b5373e0` は**コマンドリングの次のスロット**（最後のコマンド `SetTRDequeue` の
  TRB `0x11b5373c0` の先）。どちらも**ゲストがまだ所有している**ので歩行は止まった。
  つまりこの瞬間、ゲストは dci 2 のリングとコマンドリングを 1 回ずつ見に行かせたが、
  **そこには何も公開していなかった**（この 2 件は「回復の続きをやろうとした」動き）。
  （`trb-guest-owned` の `endpoint=` ラベルは 760 アドレス中 321 で食い違うので当てにしない。§9-3）
- **その後 31 秒、トレースには何も無い**（スロットのドアベル 0 回、`cmd` 0 件、BOT 0 件）。
  −31.014 の 2 件を最後に、**ゲストは xHCI に一切触っていない**。
- freeze の実物（`eps=[1]`）は **バグチェックのあとの状態**であることに注意（§9-6）。
  バグチェックの画面は 10:12:38（`w041` はまだインストーラの 5 %）と 10:13:00（`w042` が BSOD）の
  間に描かれている。したがってこの `eps=[1]` は「クラッシュしたカーネルが残した状態」で、
  いつ Bulk が外れたかをこの 1 枚からは決められない。
- なお、**回復の最初の操作の 6 秒前（`w036` 10:12:23）でも画面はまだインストーラの 5 %** だった
  （freeze を 10:13:06 として逆算すると −37.03 s ≒ 10:12:29。画面と trace の対応には数秒の幅がある）。
  つまりこの回復は、画面にエラーが出る前の「静かな」回復である。
- なお `bot-state open=[none]` は「CBW 待ち」だが、これは −37.0246 の port reset が
  `device.reset()` を呼んで BOT を `waitingForCBW` に戻した結果で、**最後の CBW の CSW が届いた証拠ではない**
  （`USBBOT.reset()` は phase を `waitingForCBW` に上書きするので、待っていた CSW はそこで捨てられる）。

---

## 6. SCSI コマンドと CSW の対応（Run 全体）

- CBW 14,777 個 / CSW 14,776 個。**対応が取れないのは 1 個だけ**で、それが §4 の最後の
  `TESTUNIT`（tag `0x60920560` = 1620182368、len=0、`cb=000000000000`）。
- tag はホストが使い回す（14,777 個で種類は 11,463、最多の `1620182368` が 2,688 回）ため、
  対応付けは**順序**で行った（各 CBW の直後に来る CSW を 1 対 1 で消費）。
  上の「1 個だけ」はこの方法での数え上げ（CSW が先に来る＝孤立 CSW は 0 件）。
- CBW→CSW の遅延（`since-cbw-us`）は、止まる前 120 秒（2,220 件）で中央値 **92 µs**、90 %点 369 µs、
  最大 **5,213 µs**。10 ms を超えたのは全 Run で 4 回だけで、いずれも −672 〜 −669 秒（媒体マウント直後）の
  `READ10` 64 KiB が続いた区間。**停止の 20 秒前に、モデル側の遅れは無い。**
- データ段も整合している: `bot-data-start` と `bot-data-end` は 13,652 対で 1 対 1、
  `have=` と `sent=` は全件一致。`want=` と `have=` が食い違うのは 8 件だけで、
  いずれも「要求より短いデータ」を返した短読み（`INQUIRY` 255→8、`MODESENSE10` 65520→38、
  `READTOC` 1364→20 など）で、対応する CSW の `residue=` は差と一致している。
  うち 1 件（`MODESENSE10` 65520→38）は同じ tag が続くため**順序で対応付けた値**で、
  その 1 件だけは前後の取り違えを否定できないが、値の整合は取れている。
- 停止直前の 0.515 秒は `READ10` が主体（1,409 個）で、`TESTUNIT`（727 個）が合間に挟まる。
  **最後に残ったのが `TESTUNIT`（len=0、データ段なし）** という点は、
  「大きい読み込みの途中で時間切れ」ではなく「合間のポーリングで止まった」ことを示す
  （直前の 1 個も `TESTUNIT` で、そちらは 131 µs で完了している）。

---

## 7. TRB の torn / guest-owned

- `trb-torn` は **全 Run 0 件**（`trb-torn-totals events=0 distinct=0`）。60 秒の窓でも 0 件。
  この Run の木は `468768a` で、読み直しの修正（`e9c53ba` / `6b2f70e`）は入っていない。
  したがって **「修正前の木でも torn read は 0 件」**であり、停止の原因を torn read に置く読みは
  この Run では成り立たない（作業 K の `6b2f70e` の Run でも 0x133 は出ている）。
- `trb-guest-owned` は全 Run 58,322 件（うち行として残したのは 18,201 件。アドレス 760・
  (アドレス, ラベル) の組 1,082 で、組ごとに 20 回で打ち切って以降は数だけ）、
  うち窓内 608 件 / 50 アドレス。
  これは**サイクルビットがゲスト側のまま**という正常な状態（ホストがまだ公開していない）で、
  walk を止めるのが仕様どおりの動き。**異常の指標ではない。**
- 停止した 20.009 秒の間、トレースは `doorbell` と BOT については**文字どおり 1 行も無い**。
  `doorbell` は間引かずに全件出しているので、**ゲストはこの間にドアベルを 1 回も鳴らしていない**。
  一方 USBSTS は全 Run を通じて 5 秒に 1 回読まれており（5 秒サンプルの増分がずっと `+1 / 0`）、
  **この 20 秒も同じ 4 回**読まれている。つまりゲストの側では「5 秒ごとに状態を見る何か」だけが
  生きていて、**USB の転送を進める動き（ドアベル）は止まっている**。
- 参考: `doorbell` は 44,146 件で、**付けた TD の数え上げは全件 `tds=0`**。ただしこの数え上げは
  `finishDescriptorLocked` の 1 か所で増える値をドアベルの前後で差分しただけで、
  **完了はデバイス側の通知（`pollDevice`）のスレッドで起きる**ため、ドアベルの窓の中では増えない。
  **この数字は根拠に使わない。** リングが進んでいたことは `bot-cbw` が 14,777 件あることで足りる。

---

## 8. 原因（1 文）

**CD-ROM へ `TEST UNIT READY` の CBW を 1 個置いてアウト側のドアベルを鳴らしたゲストが、その CSW を
読む TRB を公開せず、20.009 秒（DPC 監視の上限 20 秒とほぼ同じ）止まった末に、取り消しの形の
`Stop Endpoint` → port reset ×2 → `Address Device` → `Configure Endpoint` → `Set TR Dequeue` を走らせ、
その 1 周目は成功した（次に出した `TESTUNIT` は 202 µs で正常に完了）ものの、
その十数秒後に `DPC_WATCHDOG_VIOLATION (0x133)` でバグチェックした**——xHCI モデルはその全期間、
要求が来るのを待っていただけで、取りこぼしも TRB の torn read もしていない。

（観測の限界: この計測は「xHCI モデルが原因ではない」ことを示す。**なぜゲストが IN 側の TRB を
公開しなかったか**は xHCI の外の話で、ここからは言えない。§9-4。）

---

## 9. 限界（この計測で言えないこと）

1. **`Configure Endpoint` を記録していない。** そのため「−36.955 と −35.026 の間に Configure が
   1 回入った」ことは `Address Device` の実装（`slot.endpoints = [1: …]`）からの推測で、
   行としては残っていない。**Bulk の 2 本がいつ外れたか**も、freeze が後追いである理由で特定できない（6 項）。
2. **`trb-guest-owned` の重複は同じ (アドレス, ラベル) の組の 21 回目以降を数えるだけ**にした
   （ファイルを有界にするため）。したがって「既出のアドレスで walk が止まった」ことは件数からしか分からない。
3. **`trb-guest-owned` の `endpoint=` ラベルは当てにならない。** 全 Run で 760 アドレスのうち
   321 に 2 つ以上のラベルが付く（ラベルは walk を起こした時点のスロットの値で、TRB の持ち主ではない）。
   したがってリングの同定は**アドレス**で行った（§5）。
4. **なぜゲストが TRB の公開をやめたか**は、xHCI の外（usbxhci の DPC、上位の USBSTOR、I/O の待ち行列）の
   話で、この計測の範囲外。作業 E/F の「同じ PC `…d1804` で 20 秒待つ」と符合する。
5. 20.009 秒という値は、Windows の DPC 監視の上限（20 秒）と近い。**Stop Endpoint が
   「監視が怒る前」に走っている**のか「監視と同時」なのかは、この計測だけでは切り分けられない。
6. **freeze の実物 `eps=[1]` はバグチェック後の状態**で、`SYSTEM_RESET` を捕まえて撮っている
   （`v4f-recovery.log` 260 行）。BSOD の画面は 10:12:38〜10:13:00 の間に描かれているので、
   **「いつ Bulk の 2 本が外れたか」は freeze の 1 枚からは決められない**。
   確かなのは「−31.014 を最後にゲストが xHCI に触っていない」ことまで。
   （この 31 秒の間に画面は BSOD へ変わっているので、その間ゲストが xHCI に触っていないこと自体は
   不思議ではない。**そこから原因を読むことはしない。**）
7. **最後の `TESTUNIT` の CSW が「捨てられた」経路は記録していない。** port reset が
   `device.reset()` を呼び BOT を `waitingForCBW` に戻すこと（`XHCIController.performPortResetLocked`
   → `USBBOT.reset()`）はコードで確認したが、捨てた瞬間の行は出していない。
   確かなのは「CSW が 1 個も出ていない」ことだけ。

---

## 10. 一時変更の撤去

- 4 ファイル（`main.swift` / `XHCIController.swift` / `XHCIRing.swift` / `USBBOT.swift`）を
  事前に取った無改変コピー（`v4f-recovery-{main,xhci,xhcirin,bot}.orig.swift`）へ戻し、
  新規の `Sources/VMMCore/XHCITraceLog.swift` を削除した。復元後、4 ファイルの md5 が
  コピーと一致することを再確認した（`14d42c3b…` / `c8a3c25f…` / `d0e6019b…` / `984783d6…`）。
- `swift build` は `Build complete!`。`grep -rn TEMPORARY Sources/` は 0 件、`git diff` は空
  （`?? vmm_research/external` はビルド前から在る未追跡物で、触っていない）。
- 走行に使ったプロセス（VMM・FIFO の feeder・キー送り）はすべて終了済み。
  feeder 31619・キー送り 31625 は `ps -p` で存在しないこと、VMM 31621 も同様であることを確認し、
  `ps` に `debug/vmm` / `run-firmware` のプロセスが 1 つも無いことも確認した。

## 追記（依頼側の判断）

- 本ノートの「ゲストが IN 側の TRB を公開しなかった」という読みには同意しない。§4 の並びでは、1 つ前の TEST UNIT READY の CSW のあと（424621）に dci=3 のドアベルが鳴っている。これは次の CSW を受け取る IN の TRB を先に積んだドアベルで、最後の CBW（425195）の CSW の受け皿はすでにあったと読める。それでも CSW が出ていないので、**VMM の側で CSW を IN の TRB に渡し損ねた**可能性が高い（BOT の知らせ → pollDevice → IN の処理のどこか）。
- 20.009 秒は Windows の USB のコマンドの時間切れ。そのあとの回復の途中で usbxhci の DPC が 23 秒ループして 0x133 になる（v4f-xhcistate.md、v4f-stuckdpc.md）。**0x133 の根は、この 1 個の CSW が返らないこと。**
- 次: 「CBW から 2 秒たっても CSW を返していない」を VMM の側で見つけた瞬間に、IN と OUT のエンドポイントのウォーカーの位置、その前後のゲストの TRB、BOT の段階、知らせの状態を書き出す（回復で状態が消える前に取る）。
