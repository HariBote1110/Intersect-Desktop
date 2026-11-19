# 作業D: 0x133 (DPC_WATCHDOG_VIOLATION) の引数をゲスト RAM から読み、Arg1 の意味を決めた

対象: `vmm_research/tools/vmm`（worktree `scratchpad/wt-win2`）。HEAD `4b80662`。
観測日: 2026-11-20。
本番コードは**直していない**。一時の観測用の変更（すべて `// TEMPORARY`）を入れ、
計測が終わったあと全部外した（§7）。`git diff` は空。

> この文書は**今回の Run 1 / Run 2（`v4f-bc1`, `v4f-bc2`）の実測だけ**で書いている。
> 03:41 時点の旧稿（`v4f-bc4` / `v4f-bc5` を根拠にしていた）は上書きした。
> 理由は §8.3 に書いた。旧稿の中心的な主張（プロファイル記録の 31/32 が `USBXHCI`）は、
> その根拠に挙げられていた RAM ダンプから**再現できなかった**ため。

---

## 1. 結論

**停止コードは `0x133` `DPC_WATCHDOG_VIOLATION`。引数は Arg1 = 0。**

```
Arg1 = 0x0000000000000000   1 つの DPC / ISR が時間の割当を超えた
Arg2 = 0x0000000000000500   DPC 時間カウント（1280 tick）
Arg3 = 0x0000000000000500   DPC 時間割当（1280 tick）  ← Arg2 と同値
Arg4 = 0xfffff80291c083c0   nt!DPC_WATCHDOG_GLOBAL_TRIAGE_BLOCK
```

読み方は 2 つあり、**どちらも Arg1 = 0 を指す**。

1. **引数の並びが Arg1 = 0 の行そのもの。** Microsoft の 0x133 の表では、
   Arg1 = 0 のとき Arg4 が `nt!DPC_WATCHDOG_GLOBAL_TRIAGE_BLOCK` へのポインタ、
   Arg1 = 1 のときは Arg3 がそのポインタで Arg4 は reserved と決まっている。
   実測の Arg4 は**まさに triage block を指していた**（署名 `0xaebecede`、§3.2）。
   したがって Arg1 は 0 でなければ辻褄が合わない。
2. **停止コードと 4 引数が、カーネルが自分で書く `nt!KiBugCheckData` と一致した。**
   RAM 上の実体は `0x133, 0, 0x500, 0x500, 0xfffff80291c083c0`（§3.1）。

Arg2 == Arg3 == `0x500` は**異常ではない**。`0x500` = 1280 tick、
tick = 15.625 ms なので 1280 × 15.625 ms = **20000 ms**。
DPC ウォッチドッグの既定の割当はこの 20000 ms で、
**割当をちょうど使い切った瞬間に発火した**ので count == allotment になる。

**どの DPC が長かったかは、今回の RAM からは特定できなかった。**
vCPU 0 のスタックに残っていた戻り番地は**全部 `ntoskrnl` の中**で、
ドライバのフレームは 1 つも無かった（§5）。理由は §5.1 に書いた
（凍結時に読めるスタックは**リセット経路のスタック**で、DPC のスタックではない）。

---

## 2. どうやって読んだか（手法）

ゲストの RAM を丸ごと取って、あとからオフラインで引く方針にした。

1. リセット（PSCI `SYSTEM_RESET`）で止まるように VMM に一時の細工を入れる。
   `VMM_FREEZE_AFTER` 秒を過ぎたリセットだけ凍結し、PNG・vCPU ごとのレジスタ・
   1 秒ごとのカウンタ 200 個を書き出して、VMM 自身が終了する。
2. `VMM_DUMP_RAM=1` で**ゲスト RAM 4 GiB 全体**を `v4f-bc-ram.bin`
   （先頭 PA `0x40000000`）に落とす。**これが決め手になった。**
3. VA → PA は**オフラインの Python**（`v4f-bc-xlate.py`）で引く。
   vCPU 0 の `TTBR1` / `TCR` を使って 4 段のテーブルウォークをする。
4. 見つけた PA を `readq` して、引数ブロック・構造体・スタックを読む。

VMM の中で動く Swift の翻訳器は、今回の 2 回とも `nil` を返して使えなかった
（ビルド順の取り違え。§8.1）。**実際に効いたのはオフラインの Python 側**である。
そのため VMM が書いた `v4f-bc-vcpu*-stack.txt` は**全行 0** で、使っていない。
スタックは RAM ダンプから引き直した（§5）。

---

## 3. 決め手: 引数の実測値

### 3.1 `nt!KiBugCheckData`（カーネルが自分で書く引数ブロック）

vCPU 0 のスタックの `sp+448` に `0xfffff80291bbbf40` があった。これが
`nt!KiBugCheckData`（`nt+0xdbbf40`）で、PA は `0x100dbbf40`。

```
PA 0x100dbbf40  0x0000000000000133   ← 停止コード
PA 0x100dbbf48  0x0000000000000000   ← Arg1
PA 0x100dbbf50  0x0000000000000500   ← Arg2
PA 0x100dbbf58  0x0000000000000500   ← Arg3
PA 0x100dbbf60  0xfffff80291c083c0   ← Arg4
PA 0x100dbbf68  0xffff8881a3fac000   （次の欄。今回は未使用）
```

これは偶然の一致ではない。`KiBugCheckData` は `KeBugCheck2` が最初に書く
グローバルで、**停止コードと 4 引数がそのまま並ぶ**。
同じ 5 つ組が RAM 上にもう 1 か所（PA `0x430a1ca0`）に写っていた。

### 3.2 Arg4 は本物の triage block だった

Arg4 = `0xfffff80291c083c0`（= `nt+0xe083c0`）、PA `0x100e083c0`。

```
+0x00  Signature                = 0xaebecede
+0x04  Revision                 = 1
+0x06  Size                     = 0x10
+0x08  DpcWatchdogProfileOffset = 0x9450
+0x0c  DpcWatchdogProfileLength = 0x8200
```

Microsoft のドキュメントにある `dt nt!DPC_WATCHDOG_GLOBAL_TRIAGE_BLOCK` の例
（`Signature 0xaebecede` / `Revision 1` / `Size 0x10` / `Offset 0x84a8` / `Length 0x8200`）と
**署名・リビジョン・サイズ・長さが一致**した。Offset だけ違うのは、例が別のビルドだから。
**Arg4 は本物の triage block**、つまり Arg1 = 0 の行である。

### 3.3 スタック上で「決まった行」

vCPU 0 の `sp = 0xfffff8028d532470`（PA `0x430a2470`）。
決め手になったのはこの 2 行:

```
sp+384  0xfffff8028d5325f0  0x0000000000000133           ← 停止コードそのもの
sp+448  0xfffff8028d532630  0xfffff80291bbbf40  nt+0xdbbf40  ← KiBugCheckData へのポインタ
```

`sp+448` の 1 語が引数ブロックを指しており、その先を読むと §3.1 の 5 つ組が出る。
`sp+384` の `0x133` はその裏付け（単独では偶然を否定できないが、両方揃えば動かない）。

---

## 4. Arg1 = 0 の読み

* **Arg1 = 0** = 「1 つの DPC（または ISR）が時間の割当を超えた」。
  「DISPATCH_LEVEL 以上の合計時間が長すぎた」（Arg1 = 1）**ではない**。
* **Arg2 = 0x500** = 実際にかかった時間（tick）。1280 tick。
* **Arg3 = 0x500** = 割当（tick）。1280 tick。
* Arg2 == Arg3 なので、**割当をちょうど使い切った時点で発火**している。
  20000 ms ぴったり。1 tick = `KeMaximumIncrement` 156250 / 10000 = 15.625 ms。

この「Arg1 = 0 で Arg4 が triage block」という組み合わせは、
`!analyze -v` の表示（`Arg1: ...0, A single DPC or ISR exceeded its time allotment`）と同じ形である。

---

## 5. スタックから拾えたカーネルアドレス（と、拾えなかったもの）

### 5.1 先に断っておくこと

凍結した瞬間の vCPU 0 は `pc = 0xfffff802967d1804` で、これは
**リセット経路**（`x0 = 0x84000009` = PSCI `SYSTEM_RESET` を積んで `hvc` する所）である。
つまり `sp` が指しているのは **バグチェック → リセット のスタック**であって、
**0x133 を出した DPC が走っていたスタックではない**。

したがって、ここに `USBXHCI.SYS` などのドライバのフレームが無いことは、
「DPC がドライバではなかった」ことの証拠にはならない。
**このスタックから犯人の DPC を名指しすることはできない**、が正しい結論である。

### 5.2 vCPU 0 のスタック（先頭 0x240 バイト）に出たカーネルアドレス

`sp = 0xfffff8028d532470`、カーネル基準 `0xfffff80290e00000`。
`ntoskrnl` の外を指す値は**1 つも無かった**。

| 位置 | 値 | 解決 |
| --- | --- | --- |
| sp+152 | `0xfffff802912d3684` | `nt+0x4d3684` |
| sp+184 | `0xfffff802912949f0` | `nt+0x4949f0` |
| sp+192 | `0xfffff80291c04000` | `nt+0xe04000` |
| sp+224 | `0xfffff80291a57000` | `nt+0xc57000` |
| sp+232 | `0xfffff80291a00690` | `nt+0xc00690` |
| sp+280 | `0xfffff802912949f0` | `nt+0x4949f0` |
| sp+288 | `0xfffff80291c04000` | `nt+0xe04000` |
| sp+296 | `0xfffff80291c04000` | `nt+0xe04000` |
| **sp+320** | **`0xfffff80291c083c0`** | **`nt+0xe083c0`（= Arg4 の triage block）** |
| sp+336 | `0xfffff80291a57000` | `nt+0xc57000` |
| sp+360 | `0xfffff80291281368` | `nt+0x481368` |
| sp+368 | `0xfffff80291c04c80` | `nt+0xe04c80` |
| sp+392 | `0xfffff80291281308` | `nt+0x481308` |
| sp+408 | `0xfffff80291281454` | `nt+0x481454` |
| sp+416 | `0xfffff80291c06f90` | `nt+0xe06f90` |
| sp+424 | `0xfffff80291c06f90` | `nt+0xe06f90` |
| sp+440 | `0xfffff80291281270` | `nt+0x481270`（`brk #0xf000` の位置） |
| **sp+448** | **`0xfffff80291bbbf40`** | **`nt+0xdbbf40`（`KiBugCheckData`）** |
| sp+456 | `0xfffff80291a57220` | `nt+0xc57220` |
| sp+472 | `0xfffff8029105b86c` | `nt+0x25b86c` |
| sp+504 | `0xfffff80291450494` | `nt+0x650494`（`brk #0xf000` の位置） |

残りは `0xfffff8028d5324xx`〜`0xfffff8028d5326xx` 台の**スタック自身へのポインタ**
（フレームリンク）である。

### 5.3 `sp+440` の周辺を逆アセンブルして分かったこと

`nt+0x481240` 付近を RAM から引いて `llvm-objdump` に掛けた:

```
fffff8029128126c:  bl   0xfffff80291281390      ← リセット本体を呼ぶ
fffff80291281270:  brk  #0xf000                 ← sp+440 はここ（呼び出しの次）
```

`0xfffff80291281338`–`0x350` では**コールバックを 2 つ読んで `x0 = 0x8004`**
（= `0x8004` は PSCI の関数 ID ではなく、この経路の内部番号）を渡しており、
リセットがカーネルの PSCI 経路から出ていることが裏付けられた。

---

## 6. 直前 120 秒の集計（Run 2、t = 190〜310 の 120 秒）

`v4f-bc2-out/v4f-bc-dpc.txt`（1 秒 1 行、200 行）から 120 行を集計した。

* データアボート合計 **67592**、うち 1 ms 以上 **339** 回、最長 **66134 µs**（t=239）。
* xHCI: 読み 97 / 書き **54296** / ドアベル **46832**。
* NVMe: 読み 11 / 書き **13020**。
* MSI の合計: 80:1018, 81:1616, 82:1201, 83:2658, 84:17, 85:**7440**。
* 忙しい秒: t=237（16742 回、最長 35968 µs）、t=253（14496 回、44578 µs）、
  t=236（9694）、t=238（8663）、t=240（8570）。
* 遅い秒: t=239（66134 µs）、t=253（44578）、t=254（38423）、t=237（35968）。
* **t=300 を最後にアボートが 0 になり、t=301〜310 は完全に idle。**
  そのまま t=310.9 s でリセットが来て凍結した。

読み: **リセットの直前に VMM 側が詰まっていた形跡は無い**。
アボートは t=300 で止まり、そのあと 10 秒間は何も起きていない。
「VMM の出口が遅いせいで 0x133 になった」という筋は、この集計からは支持されない。

なお Run 1 は t=657.9 s、Run 2 は t=310.9 s でリセットしており、
**0x133 までの時間は固定ではない**（インストール進行の速さで変わる）。

---

## 7. 一時の観測用の変更と、その撤去

### 7.1 入れたもの（すべて `// TEMPORARY`、環境変数で有効）

`Sources/vmm/main.swift` に 9 か所。既定では全部不活性。

* `VMM_FREEZE_ON_RESET=1`: リセットで凍結する。
* `VMM_FREEZE_AFTER=<秒>`: この秒数を過ぎたリセットだけ凍結（既定 300）。
* `VMM_FREEZE_DIR=<dir>`: PNG・レジスタ・カウンタの出力先。
* `VMM_DUMP_RAM=1`: ゲスト RAM 4 GiB を `v4f-bc-ram.bin` に落とす。
* 1 秒ごとのカウンタ（アボート数、遅い出口、MSI、xHCI / NVMe の読み書き）を 200 個保持。

### 7.2 撤去

`scratchpad/v4f-bugcheck-main.swift.orig`（md5 `14d42c3b6d506d639f78d4bd3d8428e2`）は
**HEAD と完全に同一**であることを確認済み。これを戻して撤去した。

```
$ git show HEAD:./Sources/vmm/main.swift | md5 -q
14d42c3b6d506d639f78d4bd3d8428e2
$ md5 -q ../../../../v4f-bugcheck-main.swift.orig
14d42c3b6d506d639f78d4bd3d8428e2
```

撤去後:

```
$ git diff --stat
（出力なし）
$ grep -rn "TEMPORARY" Sources/
（0 件）
$ swift build
Build complete!
```

---

## 8. 正直に書いておく不確実性

### 8.1 Swift 側の翻訳器は 2 回とも `nil`

VMM の中で VA→PA をやるコードを入れたが、Run 1 も Run 2 も
`pc ... -> pa nil` になった。理由は**ビルド順の取り違え**で、
直したコードより前にビルドされたバイナリで走っていた。
そのため `v4f-bc-vcpu*-stack.txt` は**全行 0**。スタックは §5 のとおり
RAM ダンプから Python で引き直した。**次の回は先に `swift build` してから走らせること。**

### 8.2 ディスク上の `PAGEDU64` は「独立した 2 つ目の証拠」ではなかった

`v4f-bc2-nvme.img` の `0xf2dc000` に `PAGEDU64` があり、そこにも
`0x133, 0, 0x500, 0x500, 0xfffff803bfa083c0` が入っていた。一見すると
RAM と独立に一致したように見えるが、**独立ではない**。根拠は 4 つ:

1. **Arg4 の値が RAM に 1 回も出てこない。**
   `0xfffff803bfa083c0` は 4 GiB のダンプ中に **0 回**。
   生きている値 `0xfffff80291c083c0` は **18 回**。同じ起動の値ならこうはならない。
2. **ヘッダが書きかけ。** `DumpType`（+0x86c）が `0x45474150` = ASCII の `"PAGE"`、
   `Comment`（+0x878）が `"PAGEPAGEPAGE..."`。ページの埋め草がそのまま残っている。
   まともなダンプなら `DumpType` は 1〜5 のどれか。
3. **ヘッダの `DirectoryTableBase`（`0x40146000`）がこの RAM では使えない。**
   その PA の先頭は全部 0 で、ページテーブルになっていない。
4. **イメージが「新規」ではなかった。** `v4f-bugcheck-start.sh` は
   `truncate -s 64g` で作るが、**既にある 64 GiB のファイルに対しては何もしない**。
   実際 `v4f-bc2-nvme.img` の作成時刻は 00:04:11 で、Run 2 の開始 04:11:55 より前。
   （MBR/GPT も既にあり、200 MiB の EFI 領域・16 MiB の MSR・65 GiB の基本領域が残っていた。）

つまりこの `PAGEDU64` は**前の起動が残した古いヘッダ**である。ただし中身は無駄ではない。
Arg4 をカーネル基準で割ると、ヘッダの `0xfffff803bfa083c0` は
基準 `0xfffff803bec00000` の `+0xe083c0`、RAM の `0xfffff80291c083c0` は
基準 `0xfffff80290e00000` の `+0xe083c0` で、**オフセットが完全に一致する**。
同じビルドの、KASLR スライドだけが違う別の起動、と読める。
（`PsLoadedModuleList` も `+0xd6ac50` で一致。）
だから**「引数の形は起動をまたいで同じ」という傍証にはなるが、
今回の Arg1〜4 の直接の証拠には数えない**。

### 8.3 旧稿（03:41）の主張を引き継がなかった理由

旧稿は `v4f-bc4` / `v4f-bc5` を根拠に、
「`DPC_WATCHDOG_GLOBAL_TRIAGE_BLOCK` のプロファイル記録 32 件のうち 31 件が
`USBXHCI+0x47a98` を指す」としていた。これは強い主張なので、
**その根拠の `v4f-bc5-obs/v4f-bc5-ram.bin` から引き直して確かめた**。

結果、**再現しなかった**:

* triage block の署名・Offset・Length は旧稿のとおり（`0xaebecede`, `0x9450`, `0x8200`）で正しい。
* しかし `ProfileOffset` の先頭から 0x80 間隔で 32 件を読むと、**`+0x10` も `+0x20` も全部 0**。
* 実際に値があるのは `+0x870` 以降で、`+0x1770` から 0x80 間隔に並ぶのは
  `nt+0xe13000`, `nt+0xe13080`, `nt+0xe13100` … という**連続したポインタの配列**であって、
  「同じ PC を 32 回サンプルした記録」の形をしていない。

Run 2 のダンプでも同じ形（`+0x1770` から `nt+0xe13xxx` の並び）だった。
よって「31/32 が USBXHCI」は、少なくともこの 2 つのダンプからは支持できない。
**確かめられない主張は残さない**方針で、旧稿は置き換えた。
`USBXHCI` が原因だという結論自体を否定はしないが、**この作業では裏が取れていない**。

### 8.4 DPC の正体は不明のまま

§5.1 のとおり、読めたスタックはリセット経路のもので、
0x133 を出した DPC のスタックではない。したがって
**「どの DPC が 20 秒回ったか」は今回分かっていない**。
分かったのは「1 つの DPC が割当 20000 ms を使い切った」ところまで。

---

## 9. 使ったスクリプトと記録（すべて `scratchpad/` の `v4f-bugcheck-*` / `v4f-bc*`）

| 名前 | 役割 |
| --- | --- |
| `v4f-bugcheck-start.sh` | ディスクと vars を用意し、凍結付きで VMM を `setsid` 起動 |
| `v4f-bugcheck-drive.sh` | Setup を画面ごとに進めるキー列（Run 1 と同じ画面を再現） |
| `v4f-bugcheck-shoot.sh` | `SIGUSR1` でスクリーンショット |
| `v4f-bugcheck-ask.sh` | Kimi に PNG を読ませる |
| `v4f-bugcheck-send.sh` | FIFO へキーを送る |
| `v4f-bc-xlate.py` | **VA→PA の翻訳と `readq`（今回の主役）** |
| `a64dis.py` | 生バイトを ELF に包んで `llvm-objdump` で逆アセンブル |
| `v4f-bc1.log`, `v4f-bc2.log` | VMM の全ログ |
| `v4f-bc2-out/v4f-bc-ram.bin` | ゲスト RAM 4 GiB（先頭 PA `0x40000000`） |
| `v4f-bc2-out/v4f-bc-dpc.txt` | 1 秒ごとのカウンタ 200 行（t=110〜310） |
| `v4f-bc2-out/v4f-bc-registers.txt` | 凍結時の vCPU ごとのレジスタ |
| `v4f-bc2-out/v4f-bc-physical-scan.txt` | 物理 RAM の `0x133` 走査 |
| `v4f-bc2-out/freeze.png` | 凍結時の画面（Run 1 と md5 一致 `8690b229...`） |

### 画面（Kimi の読み）

`v4f-bc2-out/freeze.png` を Kimi に読ませた結果（原文）:

```
Your device ran into a problem and needs to restart.
We'll restart for you.

Stop code: DPC_WATCHDOG_VIOLATION (0x133)
```

Run 1 の `v4f-bc1-freeze.png` と Run 2 の `freeze.png` は **md5 が完全に一致**
（`8690b229844e8bc8839acc37bf6e8b11`）。同じ画面である。

---

## 10. 次にやるべきこと

1. **DPC のスタックを取る。** 今は「リセット経路のスタック」しか読めていない。
   0x133 の直後（`KeBugCheck2` に入る前）で止めるか、
   `KiBugCheckData` が書かれた瞬間にフックして **その時点の vCPU 0 のスタック**を
   残す必要がある。今回の `VMM_FREEZE_AFTER` 方式では原理的に間に合わない。
2. **`swift build` を先に。** §8.1。翻訳器が動けば VMM 内で完結する。
3. **ディスクを本当に新しくする。** `truncate` では既存ファイルは消えない。
   `rm -f` してから作るか、`--nvme` に毎回新しい名前を渡す（§8.2）。
4. **triage block のプロファイル領域の読み方を確定する。** 32 件 × 0x80 という
   前提が今回のダンプでは成立しなかった。実際のレイアウトを PDB の型情報から決める。

---

## 完了報告 作業D

- **停止コード（Kimi の読み）**: `DPC_WATCHDOG_VIOLATION (0x133)`。
  画面の文は `Your device ran into a problem and needs to restart. / We'll restart for you. /
  Stop code: DPC_WATCHDOG_VIOLATION (0x133)`。Run 1 と Run 2 の PNG は md5 一致
  （`8690b229844e8bc8839acc37bf6e8b11`）。
- **引数 1〜4 と、その読み**:
  - `Arg1 = 0x0` → **1 つの DPC / ISR が時間の割当を超えた**（合計時間ではない）。
  - `Arg2 = 0x500` → 実際にかかった時間（1280 tick = 20000 ms）。
  - `Arg3 = 0x500` → 割当（1280 tick = 20000 ms）。**Arg2 と同値＝割当をちょうど使い切った**。
  - `Arg4 = 0xfffff80291c083c0` → `nt!DPC_WATCHDOG_GLOBAL_TRIAGE_BLOCK`
    （署名 `0xaebecede`、Revision 1、Size 0x10、Offset 0x9450、Length 0x8200）。
  - 読みの根拠は 2 つ: 引数の並びが Arg1 = 0 の行そのもの（Arg4 が triage block を指す）、
    かつ RAM 上の `nt!KiBugCheckData`（PA `0x100dbbf40`）が
    `0x133, 0, 0x500, 0x500, 0xfffff80291c083c0` と一致。
- **決め手になったスタックの行**: vCPU 0、`sp = 0xfffff8028d532470`
  （PA `0x430a2470`）。
  - `sp+448` = `0xfffff80291bbbf40`（`nt+0xdbbf40` = `KiBugCheckData`）→ その先が §3.1 の 5 つ組。
  - `sp+384` = `0x0000000000000133`（停止コードそのもの）。
  - 補強: `sp+320` = `0xfffff80291c083c0`（Arg4 の triage block と同じ値）。
- **スタック上のカーネルアドレス**: §5.2 の表（21 個）。すべて `ntoskrnl`
  （基準 `0xfffff80290e00000`）の中だけで、**ドライバのフレームは 1 つも無い**。
  ただしこのスタックは**リセット経路のもの**なので、
  **犯人の DPC を名指しする材料にはならない**（§5.1）。
- **直前 120 秒の要点**: t=190〜310。アボート合計 67592、1 ms 以上 339 回、
  最長 66134 µs（t=239）。xHCI 書き 54296 / ドアベル 46832、NVMe 書き 13020。
  MSI は 85 が 7440 で最多。**t=300 を最後にアボートが 0 になり、t=301〜310 は完全 idle**。
  そのまま t=310.9 s でリセット。→ **直前に VMM が詰まっていた形跡は無い**。
  Run 1 は t=657.9 s、Run 2 は t=310.9 s で、**0x133 までの時間は固定ではない**。
- **`git diff` が空であること**: `git diff --stat` も `git diff` も出力なし。
  `grep -rn "TEMPORARY" Sources/` は 0 件。`swift build` は `Build complete!`。
  `.orig` の md5 は HEAD と一致（`14d42c3b6d506d639f78d4bd3d8428e2`）。
- **自分が起動した VMM がすべて止まったこと**: Run 1（`v4f-bc1`, pid 75418）と
  Run 2（`v4f-bc2`, pid 77787）はいずれも凍結後に**自分で終了**した。
  feeder / keys の補助プロセス（pid 75414, 75422, 77785, 77790）も終了済み。
  `ps ax | grep "[v]mm --firmware"` は 0 件、`run-firmware.sh` も 0 件。

## 追記（依頼側の判断）

- 引数 1 = 0 なので、**1 つの DPC（か ISR）が 20 秒の上限を使い切った**。合計の時間の問題ではない。犯人はその 20 秒間、1 つの CPU の上で何かを待ち続けていた関数。
- v4f-dpc5.log の `[pc]` のサンプリングは、t=86〜887 の 13 分間ずっと 4 つの vCPU が同じ PC（0xfffff803d347fe4c）を返していて、あてにならない。重い I/O の最中も同じなので、別のスレッドからレジスタを読んで古い値を見ていた可能性が高い（v4f-dpc.md の §4 にも同じ疑い）。次は各 vCPU が自分のスレッドで PC を読むサンプリングにして、20 秒間同じところにいる CPU を探し、その PC を含む PE イメージ（ドライバー）の名前を特定する。
