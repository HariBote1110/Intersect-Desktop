# 作業L: USB CD-ROM が CSW を 1 個だけ返さなくなる瞬間の VMM 状態

計測は既存 Run（12:33:35–12:40:42、`v4f-lostcsw-xhci.txt` 627,881 行）で取得済み。
本番コードに `// TEMPORARY` は残っておらず、`git diff` は空。

---

## 1. 見張り発火（3 回、すべて slot 3 = USB CD-ROM、tag は 3 回とも 697353568）

| # | CBW 時刻 | CBW 内容 | 発火時刻 | CBW からの遅れ | Stop Endpoint |
|---|----------|----------|----------|----------------|---------------|
| 1 | 12:38:50.795 | TESTUNIT len=0 | 12:38:52.963 | 2.168 s | 12:39:10.808（+20.013 s） |
| 2 | 12:39:14.765 | TESTUNIT len=0 | 12:39:16.866 | 2.101 s | 12:39:34.771（+20.006 s） |
| 3 | 12:39:42.788 | READ10 len=65536 | 12:39:44.799 | 2.012 s | 12:39:52.806（+10.018 s） |

CSW が返らなかった CBW は全 Run でこの **3 個だけ**。残り 25,881 件は CSW と対になっている
（`bot-cbw` 25,884 / `bot-csw` 25,880）。

## 2. 発火時の BOT 段階

- 1・2 回目: `bot-state phase=status tag=697353568 detail=[no-data-stage status=0]`
- 3 回目: `bot-state phase=dataIn tag=697353568 detail=[payload=65536 residue=0]`

いずれも **CSW は正しく用意されていた**（`phase=status` は CSW 保持中、`dataIn` は
`endpointIn` が次の呼び出しで CSW に遷移する状態）。`halt-after-status=0`。

## 3. slot 3 の EP 状態（`dump-ep`）

3 回とも同型:

```
dci=1 kind=control in=0            (idle)
dci=2 kind=data    in=0 walker=<前進済> awaiting=0 retry=0 pending=0
dci=3 kind=data    in=1 walker=<下表>   awaiting=0 retry=0 pending=0
```

| # | IN ウォーカー | cycle | peek |
|---|---------------|-------|------|
| 1 | 4522653760 | 1 | `guest` |
| 2 | 4522654016 | 1 | `guest` |
| 3 | 4522653504 | 1 | `guest` |

OUT (dci=2) のウォーカーは 3 回とも `awaiting=0` で前進済み = CBW は完全に受け取れている。

## 4. ウォーカー前後の TRB（`dump-trb`）

1 回目 dci=3（walker=4522653760）:

```
-4 4522653696 normal   cyc=1 len=512
-3 4522653712 eventdata cyc=1
-2 4522653728 normal   cyc=1 len=512
-1 4522653744 eventdata cyc=1
+1 4522653776 type=t0 cyc=0   <- 空き
+2 4522653792 type=t0 cyc=0
... +8 まで全て type=t0 cyc=0
```

2 回目（walker=4522654016）、3 回目（walker=4522653504）も同様に、
**ウォーカー以降 +16..+128 はすべて `type=t0 cyc=0` の空き TRB**。
ゲストは CSW 用の TRB を 1 つも積んでいない。直前は `normal + eventdata` の完結済みペア。

## 5. 知らせ（announce）と pollDevice の直近記録

3 回とも CBW 直後に以下が対で出ている（`announce dropped` は全 Run 0 件）:

```
announce issued gen=N has-callback=1
announce ran gen=N
poll reason=bot
poll-ep slot=3 dci=3 in=1 awaiting=0 walker=<上表> cycle=1 peek=guest
walk-stop slot=3 dci=3 walker=<上表> cycle=1 peek=guest awaiting=0 retry=0
```

- `announce issued` 25,869 / `announce ran` 25,869（欠落なし、generation 破棄なし）
- `ep-in addr=0x81 result=noData` は **全 Run 0 件**、`result=stalled` も 0 件
  → IN が NAK で `awaitingDevice` に落ちる経路は一度も通っていない。

## 6. 「死んでいる 20 秒間」にゲストがしたこと

CBW から Stop Endpoint(cmd type=15) までの区間を数えると（3 回とも同じ）:

- `doorbell`（ゲスト発行）: **0 件**
- `poll reason=`: 1 件
- `walk slot=3`: 1 件
- ログ行数: 294〜296 行（ほぼ無音）

ゲストは 20 秒間（3 回目は 10 秒間）**ドアベルを 1 回も鳴らしていない**。

## 7. 回復

- 1 回目: Stop Endpoint の 26.7 s 後に `port-reset` ×2 → `Address Device`(11) →
  `Configure Endpoint`(12) → `Set TR Dequeue`(16)。再開後の TESTUNIT は CBW から約 50 ms で
  `bot-csw status=0`。
- 2 回目: 同経路で復帰。
- 3 回目: 10.018 s で Stop Endpoint → 即 `port-reset` → 12.023 s に同じ CBW が再送され
  `bot-data-end sent=65536` → `bot-csw status=0` で完走（自己回復）。

1 回目のウォーカー 4522653760 は、12:39:42.314（CBW1 から 51.5 s 後）にゲストが TRB を公開し、
以降 432 回 poll されて 245 回 `ready` / 187 回 `guest` と正常に回っている。リング自体は壊れていない。

## 8. 停止コード（Kimi の読み）

- 画面: 「Your device ran into a problem and needs to restart.」「We'll restart for you.」
  背景は黒（青画面ではない）。
- 停止コード: **DPC_WATCHDOG_VIOLATION (0x133)**
- VMM 側: `TEMPORARY: vCPU 0: PSCI SYSTEM_RESET at pc=0xfffff8015b3d1804; freezing`
  → `frozen on psci-reset; exiting`（統計 427.04 s）
- 同時刻のインストーラ画面（12:40:33 時点）は「Windows 11 をインストールしています」「10% 完了しました」。

## 9. 原因（1 文）

CSW は BOT の `phase=status`（3 回目は `dataIn`）に正しく用意され、`announceDataReady` も
generation 一致で実行され `pollDevice` も IN を poll したが、IN リングのウォーカーが指す TRB の
サイクルビットがゲスト側のまま（`peek=guest`）だったため `readyTRBLocked` が何もせず `nil` を返し、
CSW を載せる TRB が 20 秒間ゲストから現れなかった（ゲストはその間ドアベルを 1 回も鳴らしていない）。

当該箇所:

- `Sources/VMMCore/XHCIController.swift:1719`（`readyTRBLocked` の `case .guest: return nil`）
  ← CSW が TRB に載らなかった直接の分岐
- `Sources/VMMCore/XHCIController.swift:507`（`guard endpoint.isIn || endpoint.awaitingDevice else { continue }`）
  ← poll 対象としては正しく選ばれている（= 選別漏れではない）
- 参考: `Sources/VMMCore/XHCIRing.swift:419`（`XHCITRBRead.guest` の定義）、
  `Sources/VMMCore/USBBOT.swift:571`（`case .status(let csw):` = CSW は保持されていた）

## 10. 限界

- ゲスト側がなぜ TRB を公開しなかったか（ドアベルも鳴らさなかった理由）は VMM からは見えない。
  Windows の xHCI ドライバ内部（DPC 遅延/リング再構築待ち）の可能性が高いが、本計測では断定できない。
- 3 回目だけ Stop Endpoint が 10 s（他は 20 s）で、対象が READ10 のデータ段である点が異なる。
  TESTUNIT の CSW 喪失とは別事象の可能性があるため、同列には扱わない。

## 追記（依頼側の判断）

- ゲストが CSW を読む TRB を積まなかったのは、CBW の転送の完了（OUT の Transfer Event）を受け取っていないからと読む。Windows の USB ストレージは、CBW の完了を受けてから CSW を読む TRB を積む。
- コードで見つけた取りこぼし: ERDP の書き込み（XHCIController.swift の `case Runtime.erdp:`、822 行付近）が IMAN.IP を消している。仕様では IP は IMAN への 1 書きで消すもの（xHCI 1.2 §5.5.2.1）で、ERDP の書き込みが消すのは EHB（§5.5.2.3.3）。DPC がリングを読み終えた直後にイベントが置かれて MSI-X が出ても、続く ERDP の書き込みで IP=0 にされ、ISR は「自分の割り込みではない」として DPC を出さない。イベントは未読のまま残る。
- 作業 F のループ中の状態（outstanding=1、IMAN.IP=1）は、未読のイベントが取り残された形と合う。作業 M で直す。
