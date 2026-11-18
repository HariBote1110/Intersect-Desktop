# V4e: PSCI SYSTEM_RESET のインプロセス・ウォームリセット設計（ドラフト）

対象: Windows 11 ARM64 セットアップがインストール途中で行う再起動（Windows → UEFI ResetSystem → PSCI SYSTEM_RESET）を、VMM プロセスを起動し直さずに完結させる。

- VMM: `/Users/yuki/GitHub/Intersect-Desktop/vmm_research/tools/vmm`
- 背景資料: `v4-design.md` の V4e 行（SYSTEM_RESET で VM 全体を初期化し直す。Linux で再起動を繰り返しても壊れないこと）、`v4-research-windows.md` §5.5（UTM #7850 / #7648: ウォームリセットは第一級機能で、`hv_gic_reset` を含むフル再初期化を行う）、`v3-design.md:49`（V3 は「リセットでの即終了」を意図的に選んだ。V4 が本実装を担う）
- 本書は設計のみ。コード変更は行わない。`swift build` は現状で成功している。

## 目的

Windows 11 ARM64 セットアップはインストール中に数回の再起動を要求する。この再起動は Windows → UEFI `ResetSystem` → PSCI SYSTEM_RESET（0x8400_0009、HVC 経由）の連鎖で VMM に届く。現状の VMM は SYSTEM_RESET を「終了コード 0 を伴うプロセス終了」として扱っており、呼び出し側のシェルスクリプトが VMM を再度起動する必要がある。

V4e の目的はこのリセットをプロセス内で完結させることである:

1. SYSTEM_RESET を受けたとき、VMM プロセスを終了せず、edk2 をリセットベクター（PC=0、x0..x3=0）から再実行する。
2. 「壊してはならないもの」: ディスクイメージ（渡された fd をそのまま使うので自明に保持される）、vars フラッシュのコミット済み内容（`VariableStore` の `pwrite`+`fsync`。main.swift:899-926）。
3. それ以外のゲスト可視状態（vCPU レジスタ、GIC、RAM 上に残った前ブートのデータ、各デバイスモデルの実行時状態）は原則として初期化する。
4. 併せて、CI が「リセットで正常終了」と判定できる従来挙動をオプションとして残す（未確定事項 #4）。

## 現状

### SYSTEM_RESET の現在のハンドリング

`main.swift:2744-2752`（`handleHVC` 内の `psciSystemReset`）: `psciSystemReset` は `firmwareMode` に関係なく `stopEveryVCpu()` を呼び、`RunOutcome.stop` を返す。`firmwareMode` のときだけ `control.setExitCode(0)` を先に行う（main.swift:2745-2747）。`stopEveryVCpu()`（main.swift:2803-2808）は `control.requestExit()` ＋ `control.kickAllVCpus()` で、全 vCPU スレッドを `hv_vcpu_run` から追い出し、`main()` のオーケストレーションループ（main.swift:2069-2079）を終了させる。以降は通常の tearDown（join → スクリーンショット → `hv_vm_destroy`、main.swift:2082-2143）が走り、プロセスが終わる。

### vCPU スレッドの構造

- vCPU スレッドは `runVirtualCPU`（main.swift:2270-2459）内で `hv_vcpu_create` から `hv_vcpu_destroy` までを一貫して自スレッドで行う。HVF の要件（hv_vcpu.h:36-39「Must be called by the owning thread」）。
- 二次 vCPU は `control.waitForStart(index)` で park し、PSCI CPU_ON を待つ（main.swift:2352-2358）。CPU_OFF で再度 park する（main.swift:2396-2409）。
- `RunOutcome`（main.swift:1252-1258）: `keepRunning` / `park` / `stop`。`.stop` は run loop の終了、すなわち `hv_vcpu_destroy` を意味する。

### 既存の再利用可能な部品

- **`reset(to:x0:)`**（main.swift:2326-2340）: 汎用レジスタ全クリア（x0 のみ引数）、PC、CPSR、`resetSystemRegisters`（main.swift:2248-2267）のシステムレジスタ 18 本への 0 書き込み、`hv_vcpu_set_vtimer_mask(false)`。「一度走った vCPU」を CPU_ON で再開するために既にある。ウォームリセットの vCPU 初期化はこれをそのまま流用できる。
- **`hv_gic_reset()`**: HVF の in-kernel GIC をディストリビューター・再ディストリビューター・内部状態ごと初期化する（SDK ヘッダ hv_gic.h:267-276）。UTM のウォームリセットがこれを呼んでいる（v4-research-windows.md §5.5）。
- **すでに `reset()` を持つデバイス**: USBKeyboard（USBKeyboard.swift:320-332）、USBTablet（USBTablet.swift:146-157）、USBBOT（USBBOT.swift:535-540）、USBNCM（USBNCM.swift:892-902）。
- **VirtioPCI `resetLocked()`**（VirtioPCI.swift:391-409）: deviceStatus=0 で発火する完全なトランスポートリセット。公開メソッドに昇格すれば V4e からも呼べる。
- **XHCI `hostControllerResetLocked`**（XHCIController.swift:895-926）: HCRST（usbcmd のホストコントローラーリセットビット）処理の本体。iman/imod/erstsz/erstba/erdp は仕様どおり意図的に温存する（XHCIController.swift:243-254「They survive a host controller reset」）。

### 現状の欠落

- 公開された `reset()` が無いデバイス: PL011、PL031、CFIFlash、FwCfg、RamFB、PCIHostBridge、NVMeController、XHCIController。
- RAM 上の一時的イメージ（DTB、カーネル/initrd）の再ロードの仕組みが無い。
- vars フラッシュの状態機械（コマンド途中）の破棄と `VarsFlashMapping` の再確立が無い。
- 「リセット要求」を表す `RunOutcome` の状態と、全 vCPU の停止を合わせるバリアが `Control` に無い。

## リセットする状態（部品ごとの表）

| 部品 | リセット内容 | 方法 / 手がかり（file:line） |
|---|---|---|
| vCPU 汎用レジスタ・PC・CPSR | x0..x30=0（vCPU0 も x0=0）、PC=リセットベクター、CPSR=EL1h・全割込マスク | 既存 `reset(to:x0:)`（main.swift:2326-2340）と `initialCPSR`（main.swift:94 で定義、2331 で適用） |
| vCPU システムレジスタ | SCTLR/TTBR/TCR/MAIR/VBAR/SP/ELR/SPSR/CNTV_* 等 18 本を 0 に | `resetSystemRegisters`（main.swift:2248-2267）をそのまま再適用 |
| 仮想タイマーマスク | マスク解除（初回期限切れが vCPU に見えるように） | `hv_vcpu_set_vtimer_mask(false)`（main.swift:2337-2339 に既存） |
| vCPU の HVF 内部状態 | destroy/recreate は**しない**。レジスタ書き込みで初期化する | hv_gic.h:40-43「Once the virtual machine vcpus are running, its topology is considered final. Destroy vcpus only when you are tearing down the machine」。register-write 方式を V4e の判断とする |
| GIC（ディストリビューター/再ディストリビューター/内部状態） | 全初期化。PENDING だった SPI/MSI も消える | `hv_gic_reset()`（hv_gic.h:268-276）。GIC は HVF の in-kernel デバイス（main.swift:1641-1657 で `hv_gic_create`）であり、VMM 側に保持する割込状態は無い |
| RAM 内容 | **ゼロ化しない**（高速化のためではなく、QEMU のウォームリセットと同じ挙動が正しいモデルであるため）。ただし下記の DTB だけは再書き込みする | QEMU 前例: system_reset では ROM の再ロードは走るが RAM はそのまま。edk2 は RAM の残骸に依存しない |
| RAM 上の DTB（firmwareMode） | **再コピー必須**: SEC は RAM 先頭（0x4000_0000）の DTB を期待し、前ブートがその領域を汚している可能性がある | main.swift:59-61（SEC スタックと DTB 領域の注記）、main.swift:1571-1578（`dtbAddress = alignUp(ramBase, 8)`）、main.swift:1725-1727（初回の `memcpy`）。リセット時は同じ `deviceTree` バイト列を再 `memcpy` する（生成は 1 回でよい） |
| コードフラッシュ（bank 0） | 再コピー不要。RX マップされたホストメモリで、ゲストは書けないため内容は不変 | main.swift:1742-1759（`mmap` + `hv_vm_map` RX。書き込みはすべてトラップする） |
| vars フラッシュの内容 | 消す必要は**ない**。リセット前にコミット済みの内容がそのまま次サイクルで読まれる。ここが「ウォーム」の本質 | `VariableStore` のコミット経路（main.swift:893-929）、`openVariableStore`（main.swift:945-987） |
| CFIFlash 状態機械 | 実行中コマンド（`programReady`/`bufferedData`/`eraseReady`/`awaitingStatusRead` 等）をすべて破棄し `.readMode` へ。**新規 `reset()` が必要** | `State` enum（CFIFlash.swift:40-58）。コマンド破棄だけなので内容は壊れない（storage への書き込みは confirm を要するため） |
| `VarsFlashMapping`（vars bank の直接マップ） | CFIFlash を強制的に read-array にした後、`install()` を呼んでマップを確保 | `VarsFlashMapping`（main.swift:1062-1158）、`install()`（main.swift:1132-1137）。通知は state をロック下で再読みする設計（v4-flash-direct-map.md）を維持し、通知の引数は信用しない |
| PL011 UART | `receiveFIFO` 空、`transmitInterruptLatched=true`（TXIS idle アサート）、`interruptLineActive=false`、プログラムレジスタ全 0。reset の最後に `raiseInterruptHandler(false)` を呼びラインを下げる。**新規 `reset()` が必要** | PL011.swift:62-86（状態一式）。`transmitInterruptLatched` の初期値は true（PL011.swift:69-72） |
| PL031 RTC | レジスタ・割込ラッチをクリア。時刻は継続（実機の RTC もそう）。**新規 `reset()` が必要** | PL031.swift。時刻源は main.swift:1741 の `now:` クロージャのみ |
| FwCfg | `selector` を署名へ、`dataOffset=0`、`dmaAddressUpper=0`。**新規 `reset()` が必要** | FwCfg.swift:88-96（状態 3 つ）。well-known selector から読み直す形になる |
| `etc/ramfb` ファイルと RamFB | ファイル内容を 0 クリアし `RamFB.storedConfig = nil`（フレームバッファ解除）。**新規 `reset()` が必要**。次のブートで QemuRamfbDxe が再度設定する | main.swift:1869-1879（writable な `etc/ramfb`、onWrite → `ramfb.configure`）、RamFB.swift `storedConfig` |
| PCI ホストブリッジ | BAR アドレス（`BarState.address`/`probing`）と `Slot.command`/`interruptLine`/`interruptLevel` を 0 に戻し、ゲストに BAR を再プローブさせる。VID/DID 等の静的構成は不変。**新規 `reset()` が必要** | PCI.swift:105-149（`BarState`、`Slot`） |
| Virtio PCI トランスポート | `resetLocked()` を公開 `reset()` に昇格（deviceStatus=0、キュー再初期化、INTx ラッチ解除）。`VirtioBlockBackend.reset()` は no-op なのでディスク内容は無傷 | VirtioPCI.swift:391-409、VirtioBlock.swift:135-138 |
| NVMe コントローラ | キュー全消去、CSTS(`status`)=0、`pendingVectors=0`、`pendingEventRequests=0`、`registers[]`/`msix*`/`features` も初期値へ。**新規公開 `reset()` が必要**。内部 `disableLocked`（NVMe.swift:512-522）が下請けになる | NVMe.swift:161-195（状態一式）。fd は閉じない・開き直さない |
| XHCI コントローラ | `hostControllerResetLocked` を公開 `reset()` 経由で 1 回通す（HCRST 相当）。ランタイムレジスタ（iman 等）は仕様どおり温存。**新規公開 `reset()` が必要** | XHCIController.swift:895-926、温存の意図 XHCIController.swift:243-254 |
| USB デバイス（keyboard/tablet/BOT/NCM） | 既存 `reset()` を呼ぶだけ。キーボードの修飾キー状態なども消える | USBKeyboard.swift:320-332、USBTablet.swift:146-157、USBBOT.swift:535-540、USBNCM.swift:892-902 |
| ACPI テーブル / SMBIOS テーブル（fw_cfg 経由） | VMM 側のファイル内容は不変。`etc/acpi/rsdp`・`etc/acpi/tables`・`etc/table-loader`（main.swift:1850-1855）は初回生成のまま使われ、RAM 上のテーブルは次ブートで edk2 の loader が再配置する。リセット時の作業は無し（FwCfg の selector リセットのみ） | main.swift:1850-1855。テーブルはゲスト RAM に置かれる（`v4-research-fwcfg-acpi.md`）ため、RAM 不変でも次ブートで再構築される |
| SMBIOS UUID | リセットでは再生成しない（1 生成を維持）。詳細は未確定事項 #1 | main.swift:1857-1865（startup で 1 回だけ生成） |
| PSCI / CPU_ON の VMM 側状態 | 全 vCPU をリセット時に停止させ、二次 CPU は park（OFF）へ戻す | `Control` の phase 群（v4-smp.md の parked モデル） |
| MMIO 統計 | リセット境界でクリアする（`MMIOStatistics` に `clear()` を追加） | main.swift:560、teardown の `printMMIOStatistics` |
| シリアル入力 | stdin スレッドは止めない。抱えているバイト列は破棄しない（PL011 reset 直後に入り直した分は次のブートに届く） | main.swift:2064-2066、2184-2221 |

## 手順

### 概要

SYSTEM_RESET は「stop の手前で止まり、状態を初期化して、ブートシーケンスの先頭からやり直す」。vCPU スレッドは destroy せず、`reset(to:x0:)` の経路で各所有スレッド上の自分の vCPU を初期化する。デバイスは全 vCPU 停止を確認した後、`dataAbortLock` の下で一括 reset する。

### 手順 1: `RunOutcome` と `Control` の拡張

- `RunOutcome` に `case resetRequested` を追加する（main.swift:1252-1258 の拡張）。
- `handleHVC` 内の `psciSystemReset` は `control.requestReset()`（新設。`requestExit` と同型で、かつ `kickAllVCpus()` を伴う）を呼び、`.resetRequested` を返す。`firmwareMode` の `setExitCode(0)` は従来モード（未確定事項 #4）だけで使う。
- `Control` に、(a) リセット要求フラグ、(b) バリア到着カウンタ、(c) 「再開指示」を追加する。`hv_vcpus_exit` は「走っていない vCPU の次の `hv_vcpu_run` も即座に返す」ので、`kickAllVCpus()`（main.swift:361-367）で停止中（park）のスレッドも含めて全員が run loop の出口へ向かえる。

### 手順 2: 全 vCPU の停止（バリア）

1. SYSTEM_RESET を受けたスレッドが `control.requestReset()` を呼ぶ（内部で `kickAllVCpus()`）。
2. 各 vCPU スレッドは run loop（main.swift:2368-2451）を `resetRequested` 判定で抜け、レジスタには一切触らずバリアカウンタを増やして待機する。この時点で「どの vCPU も `hv_vcpu_run` に入らない」ことが保証される。
3. park 済み（CPU_OFF）のスレッドは `condition.broadcast()`（main.swift:363）で起床し、同じバリアへ向かう。バリアの成立条件は「`cpuCount` 全員が到着」。

### 手順 3: GIC とデバイスの一括リセット

`main()` のオーケストレーションループがバリア成立を検知し、`dataAbortLock`（main.swift:562-564）の下で次を実行する:

1. `hv_gic_reset()`（hv_gic.h:267-276）。
2. DTB の再コピー（`deviceTree` を `hostPointer(dtbAddress)` へ `memcpy`。main.swift:1725-1727 と同じ操作）。
3. デバイス reset: PL011 → PL031 → FwCfg → RamFB（`etc/ramfb` ゼロクリア＋`storedConfig=nil`）→ PCI（BAR/コマンド/INTx ラッチ）→ VirtioPCI → NVMe → XHCI → USB 各デバイスの `reset()`。
4. CFIFlash を強制的に `.readMode` へ戻し、`varsFlashMapping.install()`（main.swift:1132-1137）で直接マップを再確立。

**順序の原則は「GIC reset → デバイス reset」**。根拠: デバイス reset（と並走する stdin スレッド）は `hv_gic_set_spi` / `hv_gic_send_msi` を呼び得るが、GIC を先に初期化しておけば、reset 後のまっさらな GIC に対する遅れてきたアサート/デアサートは次のブートの通常動作の一部として冪等に処理される。逆順（デバイス → GIC）でも `hv_gic_reset` が内部状態をすべて消すため実害はないが、順序を文書として固定しておかないと将来の拡張で事故になる。

### 手順 4: vCPU の初期化（各所有スレッド上で）

バリアの解放後、各 vCPU スレッドは自分の `vcpu` に対して:

- vCPU0: `reset(to: entryPC, x0: firmwareMode ? 0 : dtbAddress)`。entryPC は firmwareMode では 0（main.swift:2046、2342-2343 と同じ）。
- vCPU ≥ 1: `Control` の phase を一括して off へ戻し、`waitForStart(index)`（main.swift:2354）へ再突入。つまり「リセット直後は二次 CPU が全員 OFF で、PSCI CPU_ON で起こされる」という初回ブートと同じ形に戻す。

この方式は vCPU を destroy/recreate しない。根拠は hv_gic.h:40-43（topology は running 後に固定、destroy は teardown のみ）。MPIDR も `hv_vcpu_set_sys_reg` で一回だけ設定され（main.swift:2285-2287）、書き直す必要がない。

### 手順 5: RAM の扱い

- RAM はゼロ化しない。前のブートの FAT/PE イメージ等の残骸があっても、edk2 はそれに依存しない（SEC が要求するのは DTB だけ）。
- firmwareMode のときだけ DTB を再コピーする（手順 3 の 2）。`deviceTree` のバイト列は `main()` スコープで保持しておく。
- kernel モード（`--kernel`）では DTB はレジスタ経由（x0）で渡るため再コピーは不要。kernel モードをウォームリセットに載せるかどうかは未確定事項 #3。

### 手順 6: 周辺スレッドの同期

- **stdin スレッド**（main.swift:2064-2066）: 止めない。PL011 と USB キーボードへバイトを渡し続ける。リセット区間に入った入力は PL011 の `receiveFIFO` に積まれ、reset で一度空になるため、reset 後に届いた分は次のブートの入力になる。競合は PL011 内部のロックで直列化され安全。
- **ディスク / ネットワークの専用スレッドは存在しない**: `startThread`（main.swift:576-586）の使用箇所は vCPU スレッド（main.swift:2054）と stdin スレッド（main.swift:2064）だけ。VirtioBlock・NVMe は MMIO ハンドラ内で同期処理を完結させ、USBNCM の `receive(frame:)`（USBNCM.swift:757）を呼ぶ入力経路も現状ない。したがって「リセット中に走る I/O スレッド」は stdin のみであり、バリアの設計対象は vCPU 群と stdin の 2 種で尽きる。
- **スクリーンショット/SIGUSR1**（main.swift:2072-2078）: ゲスト RAM を直接参照する。リセット区間では `screenshot.consume()` を破棄して `writeFrame` をスキップする（RamFB の `storedConfig` が reset で nil になるため、区間途中での書き出しは未定義になる）。

### 手順 7: 再開

`main()` のオーケストレーションループは、リセット要求でプロセスを終えず、手順 3〜6 を実行してレジスタを初期化する「再開指示」を `Control` に出し、待機ループに戻る。退出条件（`control.shouldExit` / `signalReceived`、main.swift:2070）はそのまま生きる。vCPU スレッドは再び `hv_vcpu_run` に入る（vCPU0 は PC=0 から、二次は park）。

### 最小 API 設計

`main.swift` は手続き型であり、現時点で `Machine` クラスは存在しない。V4e ではクラス抽出ではなく、リセット調整だけを担う最小の面を持たせる:

```swift
/// V4e: ウォームリセットの調整。実体は既存の Control + dataAbortLock の上に載る薄い層。
enum MachineReset {
    /// handleHVC の SYSTEM_RESET から呼ぶ。全 vCPU を run loop の出口へ追い出す。
    static func request()                        // Control.resetRequested = true; kickAllVCpus()

    /// main() のオーケストレーションループから呼ぶ。全 vCPU 停止を待ち、
    /// GIC・デバイス・DTB を初期化し（dataAbortLock の下）、vCPU に再開指示を出す。
    static func perform(devices: Devices, deviceTree: [UInt8], dtbAddress: UInt64)

    /// vCPU スレッド側: バリアで待ち、再開指示とともに自分の vCPU を reset(to:x0:) する
    /// （vCPU0 のみ。二次は waitForStart へ戻る）。
    static func awaitRestart(index: Int) -> Bool // false ならスレッドを終える（shouldExit）
}
```

この 3 点が `RunOutcome.resetRequested` と `Control` の拡張と合わせて V4e の全 API である。各デバイスの `reset()` はデバイスモデル自身の公開メソッド（既存の USB 系 `reset()` と同じ形）であり、`MachineReset` には含めない。

## 危険

1. **MMIO 実行中 vs リセットの競合**。`dataAbortLock` を取らずにデバイス reset をかけると、MMIO ハンドラと reset が交错する。対策: 「全 vCPU がバリアに到着するまで reset を開始しない」＋「reset は `dataAbortLock` の下で行う」の 2 重の防御（手順 2・3）。
2. **stdin スレッドと PL011 reset の競合**。stdin スレッドは `readStandardInput`（main.swift:2184-2221）で PL011 への書き込みを続けている。PL011 内部ロックで直列化されるが、`raiseInterrupt` ハンドラの `hv_gic_set_spi` 呼び出しが GIC reset の前後を跨ぎ得る。対策: GIC を先に reset する（手順 3 の原則）、PL011 `reset()` の最後に必ず `raiseInterruptHandler(false)` を呼び、割込ラインを確実に下げる。
3. **停止直前の MSI 発射**。バリア直前に完了した MMIO が PCI `raiseSPI` や NVMe/xHCI の MSI コールバックで `hv_gic_send_msi` を発射済みの場合がある。`hv_gic_reset()` が内部状態をすべて消すため、次のブートには持ち越されない。逆に「デバイス → GIC」の順で reset すると、reset 後の GIC にデバイス側のデアサートが届くだけ（無害）だが、判断を固定するため GIC 先とする。
4. **hv_vcpu_destroy しないこと**。destroy/recreate は topology 変更扱いになり得て hv_gic.h:40-43 に抵触する。register-write 方式（既存 `reset(to:x0:)`）を採る。この結果、「リセット後の vCPU に前ブートの HVF 内部状態（例: トラップ設定）が残るリスク」は既存の CPU_ON 経路と同等であり、Linux の CPU off/on で実績がある。
5. **vars フラッシュのコマンド途中での中断**。書き込みコマンド途中（`bufferedData` 収集中など）にリセットが来ても、confirm 前に `state` を `.readMode` へ戻すだけなら内容に触れない（`storage` への書き込みは confirm を要する）。`reportedReadArrayMode` の通知は飛ぶ可能性があるため、`VarsFlashMapping` は通知引数を信用せず state を再読みする既存設計（v4-flash-direct-map.md）を維持する。
6. **SMBIOS UUID の一貫性**。UUID は startup で 1 回だけ生成され（main.swift:1857-1865）、ウォームリセット後は同じ値が返る。SMBIOS 仕様では UUID は「システム識別」として不変が正しく、大筋問題ない。Windows が SID/UUID の再識別で混乱しないかはテストで観察する（未確定事項 #1）。
7. **DTB 再コピーの失念**。firmwareMode で再コピーを忘れると、SEC が前ブートの残骸を DTB として読み、起動しない。テスト（複数回連続リセット）で必ず検出する。
8. **vtimer mask**。VTIMER_ACTIVATED は mask を自動的に立てるため、`reset(to:x0:)` 内の `hv_vcpu_set_vtimer_mask(false)`（main.swift:2337-2339）を省略すると最初のタイマー割込が届かない。既存の CPU_ON 経路と同じ実装を使うため回帰しないが、単体テスト相当の確認対象である。
9. **RAM 零クリアをしないこと**。前ブートのメモリ内容が次のブートに見えるのは仕様（QEMU と同じ）。edk2 は RAM の初期値に特定の値を期待しない。ゼロクリアを行うと巨大 RAM で一時停止が長くなるだけで、正しさに寄与しない。

## テスト

### 単体テスト（Tests/VMMCoreTests/）

- `PL011Tests`: reset() 後、FIFO 空・IMSC=0、`transmitInterruptLatched` が idle アサートに戻ること、割込ライン false 通知が飛ぶこと。
- `PL031Tests`: reset() 後、レジスタと割込ラッチが 0 に戻ること（時刻源 `now` は継続）。
- `FwCfgTests`: reset() 後、selector=Signature・dataOffset=0・DMA アドレス上半分 0 であること、DMA 転送を最初からやり直せること。
- `RamFBTests`（+ `FwCfgTests`）: `etc/ramfb` ゼロクリア後、`storedConfig=nil` であること、再 configure が冪等であること。
- `CFIFlashTests`: コマンド途中（programReady/bufferedData/eraseReady）で reset し、`.readMode` に戻ること、内容が変化しないこと（内容を変えられるのは confirm を要する書き込み経路だけであること）。
- `PCITests`: BAR プローブ後に reset() で BAR が 0 に戻ること、再プローブが機能すること。
- `VirtioPCITests`: 公開 reset() の後、deviceStatus=0 からドライバが再度 negotiate できること。
- `NVMeTests` / `XHCITests`: 公開 reset() の後、admin キュー再作成 / HCRST 相当の再有効化が機能すること。
- `USBKeyboardTests` 等: 既存 `reset()` が呼べることの確認のみ。
- `ControlTests`（vmm ターゲット側）: `MachineReset.request()` → 全 vCPU バリア → `perform` の遷移が 1 回の要求で 1 回だけ走ること、`shouldExit` 中の reset 要求が無視されること。

### 統合テスト（VM 実行）

検証軸: 「edk2 シェルの `reset` コマンド」や「UEFI Boot Manager の ResetSystem」で実際の SYSTEM_RESET を起こし:

1. リセット後のブートで edk2 が BDS まで到達すること（シリアルログで確認）。
2. リセット直前に UEFI 変数を書き、再起動後にその変数が読めること（`VariableStore` の pwrite+fsync 経路。main.swift:893-929）。
3. リセットを連続 3 回以上繰り返しても破綻しないこと（v4-design.md の V4e 達成条件）。
4. Windows 11 ARM64 セットアップのインストール中再起動（実際のワークロード）を 1 サイクル通せること。
5. 従来モード（`--no-reboot` 相当、リセットで VMM を終了）が機能すること（CI 用）。dtb 再コピー、vars 保持の検証はこのテストでもカバーする。

## 未確定事項

1. **SMBIOS UUID を再生成するか**（main.swift:1857-1865）。現状は startup 時に 1 回だけ生成。ウォームリセットを「同じ機械の再起動」と見るなら UUID 固定が正しく（実機は NVRAM に保持する）、コールドリセット相当と見るなら毎回生成になる。→ 方針: 固定（再生成しない）。Windows が識別情報の不変性を要求するインストール事例があるかをテストで観察する。
2. **`MMIOStatistics` をリセットでクリアするか**。セッション全体指向（現状の teardown summary）とブート毎指向の二択。→ 方針: リセット境界で `clear()` する。
3. **kernel モード（`--kernel`）での SYSTEM_RESET**。Linux 直接起動でも同じウォームリセットに載せるか、従来どおり `.stop` にするか。→ 方針: 同じ経路に載せる（テスト 3 を Linux でも回せるようになる。ただし DTB 再コピーは不要）。
4. **`--no-reboot` オプションの形状**。QEMU の `-no-reboot` 相当（リセット要求を受けたらステータス 0 で終了）を CI 用に残すかどうか。名前は既存オプション群（`--no-acpi`）と同じ命名規則に従い `--no-reboot` とする。デフォルトは V4e のウォームリセット。
5. **SYSTEM_RESET2（0xC400_0012）を足すか**。現在の PSCI_FEATURES 応答（main.swift:2753-2765）は SYSTEM_RESET2 を NOT_SUPPORTED として案内しており、edk2 ArmPsciResetSystemLib は SYSTEM_RESET（0x8400_0009）を使う。Windows/edk2 は SYSTEM_RESET で十分なため V4e では追加しない。PSCI 1.1 を要求するゲストが現れたときに再検討。
6. **リセットの連発**。ファームウェアのバグ等で SYSTEM_RESET が連続した場合、VMM 側は状態を積まない設計なのでリークの余地はない。HVF 側（`hv_gic_reset` の内部状態）はカーネルの保証に委ねる。「N 回連続で stop に落とす」ガードは入れない。テスト 3（連続 3 回）が壊れなければ十分。
7. **screenshot のスキップ判定**。SIGUSR1 フラグが立ったままリセット区間に入った場合の扱い。→ 方針: リセット区間では単に破棄（手順 6）。

## 実装と確認（2026-11-18）

`Sources/vmm/main.swift`（組み立て）と、純粋な部分を置く新規 `Sources/VMMCore/WarmReset.swift`、そのテスト `Tests/VMMCoreTests/WarmResetTests.swift` で実装した。各デバイスの `reset()` は既にコミット済みのものをそのまま呼び、デバイスモデルには手を入れていない。

### 設計から変えた点

1. **`RunOutcome.reset` の名前**。設計の `resetRequested` ではなく `reset` にした（列挙子なので短く。`Control.resetRequested` はフラグ名として残した）。

2. **`MachineReset` という 3 つの static 関数は作らなかった**。`main.swift` の `Control` に warm reset 用の状態（要求フラグ・バリア・epoch）を持たせ、オーケストレーションループが直接呼ぶ形にした。設計の `MachineReset.request()` / `perform()` / `awaitRestart()` は、それぞれ `Control.requestReset()` / `performWarmReset(...)` / `Control.awaitResetBarrier(_:)` に相当する。理由は 2 つ:

   - `perform()` が受け取る `Devices` は `main.swift` の private 型で、`MachineReset` を別ファイルに置くと `Devices` ごと公開する必要がある。設計の「純粋な部分だけ VMMCore に出す」に従い、**判断だけ**を `WarmReset`（順序）と `WarmResetLoopGuard`（安全装置）として VMMCore に置き、HVF 呼び出しを含む手続きは `main.swift` に残した。
   - 設計の `awaitRestart(index:) -> Bool` は「バリアで待つ」と「再開指示」を 1 つの関数に詰めているが、vCPU 側は「バリア → 自分の vCPU を初期化 → 再突入」という 3 段で、`Bool` 1 つでは表現できない（誰がレジスタを書くかが呼び出し側に残る）。`Control.awaitResetBarrier(_:) -> Bool` を待機だけにし、レジスタ初期化は `runVirtualCPU` が持つ既存のローカル関数 `reset(to:x0:)` をそのまま vCPU スレッド上で呼ぶ形にした（設計の手順 4 の意図どおり）。

3. **バリアを epoch 制にした**。設計どおりの「到着カウンタ＋再開指示」だけだと、ある vCPU が前のバリアを出た直後に次の SYSTEM_RESET が来た場合に、その vCPU が新しいバリアへ二重に数えられ得る。`resetEpoch` を `requestReset()` ごとに進め、vCPU は「自分がまだ入っていない epoch のときだけ到着を数える」ようにした。副次的に、GPU のないファームウェアが連続リセットを要求しても取りこぼさない。

4. **バリア待ちを条件変数ではなくポーリングにした**。`waitForResetArrivals()`（条件変数）だと、SIGINT を受けた vCPU がバリアに到着せず、オーケストレータが永久に待つ。`resetBarrierSatisfied` を 1 ms 間隔で見る形にし、待っている間に `shouldExit` / `signalReceived` を確認できるようにした。

5. **`--kernel` モードでは DTB だけでなくカーネルと initrd も再コピーする**（設計の「DTB だけ」からの変更。実測で必要と判明）。最初の実装は設計どおり DTB のみ再コピーしたところ、Linux の `reboot -f` でリセット後に `PC=0x200`（VBAR=0 のベクタ）で命令アボートした。原因は、Linux が起動中に Image の init セクションを解放して再利用するため、リセットベクタ（`0x4020_0000`）の中身が前のブートの残骸になっていること。QEMU の `-kernel` も毎回ローダーがイメージを書き直すので、同じ挙動に合わせて `BootImages`（DTB・カーネル・initrd）を `main()` で保持し、リセット時に書き戻す。firmware モードはコードフラッシュが RX マップされたホストメモリなので再コピー不要（設計どおり）。

6. **リセット回数の安全装置**は設計の未確定事項 #6 が「ガードは入れない」だったが、依頼の指示（10 秒以内に 5 回で終了）を優先した。`WarmResetLoopGuard`（既定 window 10 秒・limit 4、つまり 5 回目を拒否）とし、拒否したときは `[v4e] warm reset refused: ...` を出して終了コード 1 で止める。CI 用の `--no-reboot` は従来どおり終了コード 0。

7. **`ParkOutcome` を新設**。`waitForStart` の戻り値を `(entry, context)?` から `ParkOutcome`（`.start` / `.reset` / `.exit`）に変え、park 中の vCPU もリセットのバリアへ行けるようにした。

### 手順（実装の順序）

`WarmReset.steps` がそのまま実行順:

`gic` → `deviceTree`（＋kernel/initrd）→ `pl011` → `rtc` → `fwCfg`（`reset()` と `clearFile("etc/ramfb")`）→ `ramFB` → `pciHost` → `virtioBlock` → `nvme` → `xhci`（USB 各デバイスも）→ `varsFlash` → `varsMapping`（`install()`）→ `statistics`（`MMIOStatistics.clear()`）。

オーケストレータは `dataAbortLock` の下でこれを行い、`control.resetPhases()`（二次 vCPU を全員 OFF へ）→ `control.finishReset()`（バリア解放）の順で再開させる。vCPU 0 は `reset(to: entryPC, x0:)` でリセットベクタ／カーネルエントリから、二次 vCPU は `waitForStart` に戻る。

### 単体テスト

`Tests/VMMCoreTests/WarmResetTests.swift`（7 件）:

- 順序: `gic` が先頭、`statistics` が末尾、全ステップがちょうど 1 回、GIC が全デバイスより前、全デバイスがフラッシュより前、フラッシュ → マップ → 統計の順、DTB が GIC の後・フラッシュの前
- 安全装置: 窓内 4 回は許可・5 回目で拒否、窓より広い間隔なら通る、左端（ちょうど 1 窓後）は窓外、独自 window/limit、既定値が「10 秒・5 回目で停止」

`swift test` の最終行: `✔ Test run with 792 tests in 48 suites passed after 2.012 seconds.`

### 実機での確認

すべて `./run-firmware.sh` / `./run.sh` 経由。`pgrep -f` / `pkill -f` は使っていない。

**(a) edk2 からの SYSTEM_RESET（firmware モード、`--cpus 2`）**

UEFI シェルが AAVMF に無いため、`/tmp/v4e-reset/reset.c` にテスト専用の UEFI アプリを書いた（リポジトリ外）。`GetVariable`/`SetVariable` で自前の変数 `V4eBoots` を読み書きし、`RT->ResetSystem(EfiResetWarm)` を呼ぶ。ESP を `BOOTAA64.EFI` としてディスクに入れ、`--disk-readonly` で起動:

```
v4e: no variable yet
boot=1
v4e: variable written, resetting
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xbfcb0804 (resetting)
[v4e] warm reset #1
[v4e] vCPU 0: restarted at PC=0x0 (reset vector)
UEFI firmware (version ... )
BdsDxe: starting Boot0002 "UEFI Misc Device" from PciRoot(0x0)/Pci(0x1,0x0)
v4e: variable read back
boot=2
```

同じログで `warm reset #5` の後まで `boot=6` まで連続し、`boot=N` が単調に増える＝**vars フラッシュの内容がリセットを跨いで保持されている**。`--cpus 2` でも成立（`vCPU 1: MPIDR=0x80000001 waiting for PSCI CPU_ON` のまま、毎回 vCPU 0 だけが再開）。

**(b) Linux の `reboot`（firmware モード、Alpine、`--cpus 2`）**

`/tmp/v4e-reset/linux-run.sh` が FIFO 経由で `busybox reboot -f` を 2 回打つ:

```
[   10.376552] reboot: Restarting system
[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0xbfcb0804 (resetting)
[v4e] warm reset #1
[v4e] vCPU 0: restarted at PC=0x0 (reset vector)
UEFI firmware ...
[    0.000000] Linux version 6.18.60-0-virt ...
...
[   28.523919] reboot: Restarting system
[v4e] warm reset #2
[    0.000000] Linux version 6.18.60-0-virt ...
```

3 回の Linux 起動（初回＋2 回のリブート）がすべて `Linux version` から始まり、各回 `CPU1: Booted secondary processor` と `smp: Brought up 1 node, 2 CPUs` が出る＝二次 vCPU が PSCI OFF に戻って CPU_ON で起き直せている。スクリプトの記録: `final: boots=3 resets=2`。

**(c) kernel モード（`./run.sh`、`--cpus 2`）**

同じ 2 回の `busybox reboot -f` で `boots=3 resets=2`。ログは `[v4e] vCPU 0: restarted at PC=0x40200000 (kernel entry)`。DTB は x0 で渡り直す。

**(d) ループの安全装置**

確認のため一時的に `WarmResetLoopGuard(window: 60 s, limit: 2)` にして同じ edk2 アプリを回し、`[v4e] warm reset refused: 3 resets within 60 s, treating this as a reset loop and stopping the VMM` の後に終了コード 1 で止まることを見た。その後、既定値に戻してビルドし直している（現在のツリーは既定値）。

**(e) `--no-reboot`**

同じ edk2 アプリで `[v2] vCPU 0: PSCI SYSTEM_RESET at pc=0x7fcb0804 (reset requested; stopping)` の 1 行だけで終了、終了コード 0（V3 と同じ）。NVMe・xHCI・USB CD-ROM・USB 入力・virtio-blk を全部付けた構成でも同じ。

**(f) `--screenshot` とリセット**

リセットを跨いで SIGUSR1 を 2 回送ると `screenshot 1` / `screenshot 2` が書け、リセット区間中の要求は破棄される。終了時に `screenshot: 3 frame(s) written`。

**(g) MMIO 統計**

`--trace-mmio-stats` で、リセットを 5 回跨いだ実行の終了時サマリが `388 accesses to 76 distinct addresses`（リセット前の累積 6431 / 901 ではなく、最後のブート区間ぶん）になっていることを確認（`--no-reboot` の 1 ブート実行は `6431 accesses to 901 distinct addresses`）。`clear()` が境界で効いている。

**プロセス残骸**: すべての実行後に `pgrep -x vmm` が空（終了コード 1）。

### 未確認の点

- **Windows 11 ARM64 セットアップの実ワークロード**（設計のテスト 4）。ISO と 64 GiB の NVMe イメージは `/tmp` にあるが、インストール中の再起動まで通すのは今回の時間内では行っていない。edk2 → Linux の 2 回連続リブートが通ったこと、`etc/ramfb` と NVMe/xHCI の `reset()` を呼ぶ経路が動いていることまでの確認。
- **`hv_gic_reset()` 後の MSI**。NVMe/xHCI の MSI-X はリセットで `reset()` により無効化され、次のブートでドライバが再設定する。edk2 のブートでは MSI を実際に発火させる場面が無かったため、「リセット直後に古い MSI が飛んでくる」ケースは観測していない（設計の危険 3 は `hv_gic_reset()` が内部状態を消すことに依拠）。
- **`etc/ramfb` の再設定**。edk2 の QemuRamfbDxe がリセット後に `etc/ramfb` を書き直すことは `--screenshot` のフレーム数で確認したが、実際に絵が出ているか（画素の中身）は目視していない。
- **SMBIOS UUID の不変性**（設計の未確定事項 #1）。1 回だけ生成して保持する実装のまま。Windows 側の挙動は未確認。
