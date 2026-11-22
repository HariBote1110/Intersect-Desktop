# V4f: 条件を変えてインストールを繰り返し、warm reset のあとの止まりを捕まえた（作業 Y）

## 目的 / 仮説
- 作業 X（v4f-rep.md）は 4/4 で OOBE に着き、作業 T（v4f-install9.md）の止まりは捕まらなかった。
- 条件を変えて止まりを起きやすくし、止まった瞬間の状態を採る。
- 仮説: vCPU のスレッドがホストで追い出されやすいと、割り込みの取りこぼしが起きやすい。

## 環境
- VMM: main 0d2df45
- ゲスト: 4 vCPU、4096 MiB。ほかは作業 X と同じ（v4f-rep.md）。
- 条件 L: ホストの論理 CPU 10 本を、空回りのシェル 10 本で埋めた。
- 条件 C（8 vCPU）: 流していない。L-2 で止まりを捕まえたため。
- 作業者: Haiku 5.5

## 結果
| 回 | 条件 | warm reset | 終わり方 |
| --- | --- | --- | --- |
| L-1 | 負荷あり、4 vCPU | 2 回 | 01:32 に OOBE。見張りは OOBE の静止を止まりと誤って判定し、ダンプを書いた（正常時の参考になる） |
| L-2 | 負荷あり、4 vCPU | 1 回 | 1 回目の warm reset のあと、TianoCore の「Start boot option」の画面で止まった。見張りが GUEST-STALL captured を出した |

### L-2 の止まりの状態（state-001〜011、SP/v4f-cond-L-2-dump）
- 報告したのは vCPU 0 だけ。
  - vCPU 1〜3 は warm reset のあと、PSCI CPU_ON を待っている（ファームウェアの段階では起こされない）。そのため `no report` になる。これは正常。
- vCPU 0 は EL1 にいた。
  - pc はファームウェア（0x13f33e…）と、ブートローダーらしい所（0x478e…・0x478f…）を巡っていた。
  - 11 回のダンプのあいだ、exit の数は data abort・hvc・sysreg のどれも 1 つも増えていない。MMIO にも触らずに回っている。
  - cpsr の I ビットは主に 0 で、IRQ は受け付ける状態だった。
- 割り込みとタイマーの比較:

| 項目 | 正常（L-1、OOBE で待機中、4 vCPU とも） | 止まり（L-2、vCPU 0、11 回とも同じ） |
| --- | --- | --- |
| ICC_RPR_EL1 | 0xff（何も処理していない） | **0x50** |
| ICC_AP1R0_EL1 | 0 | **0x400**（優先度 0x50 の割り込みが受け付けられたまま、終わっていない） |
| ICC_PMR_EL1 | — | 0xf8 |
| CNTV_CTL_EL0 | 1 または 2 | **5**（有効・時刻が来て鳴っている） |
| vtimer の mask | 0 | **1** |
| 保留中の IRQ（HVF） | — | 0 |

- 読み:
  - 優先度 0x50 の割り込みが受け付けられたまま、EOI されていない。
  - そのため RPR が 0x50 に留まり、同じか低い優先度の割り込み（タイマーを含む）は届かない。
  - タイマーは鳴ったまま隠されている。ファームウェアのタイマーのイベントが進まず、ブートローダーが待ちから出られない形に合う。
- 最後の exit:
  - vCPU 2 は PSCI SYSTEM_RESET の HVC（esr 0x5a000000、pc は Windows のカーネル）。この vCPU が warm reset を求めた。
  - vCPU 1・3 は、Windows のカーネルの中で、reset のために止められた。
- RAM のダンプ ram-006.bin は 0 バイトで、ログは `write failed, not quiescent`。

## 結論（仮説）
- **warm reset が、各 vCPU の GIC の CPU インターフェイスの状態（ICC_AP1Rn など、受け付け中の優先度）を戻していないのではないか。**
  - `performWarmReset` は `hv_gic_reset()` を呼ぶ。SDK の説明によれば、これが戻すのは distributor・redistributor と「デバイスの内部の状態」だけ。vCPU ごとの CPU インターフェイスのレジスタは、説明に無い。
  - vCPU の `reset(to:)` は、汎用レジスタ・システムレジスタ・vtimer の mask・PMU を戻す。ICC のレジスタには触れていない。
  - Windows が割り込みを処理している最中（受け付けて、まだ EOI していない）に別の vCPU が SYSTEM_RESET を呼ぶと、受け付け中の優先度が次の起動に残る。ファームウェアはそれを知らないので、EOI しない。
- 時々しか起きないのは、reset の瞬間に vCPU 0 が割り込みを処理中かどうかによるため、と読める。ホストの負荷があると、処理中に止められる時間が延びる。
- 作業 T（2 回目の warm reset のあと、Windows のカーネルで 3 vCPU が PMCCNTR を読んで回っていた）も、同じ原因で説明できる。
  - 残った優先度が低い方なら、ファームウェアは通る。
  - そのあと Windows の IPI などが届かず、待ちのループに入る。
  - **未確認。**
- **確かめてはいない仮説。** hv_gic_reset が ICC_AP1R0 を戻さないことは、まだ実験で確かめていない。

## 見張りの仕掛けの不具合（別件、要修正）
- `writeGuestRAM` は、4 GiB を 1 回の `write(2)` で書こうとしている。Darwin の write(2) は、INT_MAX を超える長さに EINVAL を返す。1 GiB の確認（作業 W）では通ったが、4 GiB では最初の呼び出しで失敗する。1 回あたり 1 GiB 以下に分けて書く必要がある。
- PSCI CPU_ON を待っている vCPU は `runLoop` の先頭に来ないため、報告しない。
  - 「電源が切れている」と書き出せると、誤読がなくなる。
  - RAM のダンプが「not quiescent」になる原因にもなっている。
- 見張りの台本は、OOBE で入力を待つ静止も止まりと判定する（L-1）。観測する側が、OOBE に着いたら見張りを早めに止める必要がある。

## 次の一手
1. 小さな実験:
   - 状態: vCPU の ICC_AP1R0_EL1 を 0x400 にする（または、割り込みを受け付けたままにする）。
   - 操作: `hv_gic_reset()` を呼ぶ。
   - 確かめること: AP1R0 と RPR が戻るか、を読み返して確かめる。
2. 戻らないなら修正する:
   - warm reset の `reset(to:)` で、vCPU 自身のスレッドから `hv_gic_set_icc_reg` を呼ぶ。
   - 戻す値は、AP0R/AP1R を 0、PMR・IGRPEN1・BPR・CTLR をリセット値。
3. `writeGuestRAM` を分けて書くように直す。CPU_ON を待つ vCPU も報告するようにする。
4. 負荷ありの条件 L で、インストールを繰り返して確かめる。
