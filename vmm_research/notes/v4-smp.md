# V4 準備: 複数 vCPU（SMP）

## 目的 / 仮説

Windows 11 は 2 コア以上が必要。HVF で vCPU を複数動かし、PSCI の CPU_ON で副 CPU を起こせるようにする。Linux を直接起動して `--cpus 4` で 4 CPU が立ち上がり、UEFI 起動（`--firmware`）でも Linux が全 CPU を使えることを確かめる。

## 設計

- `--cpus <n>`（1〜8、既定 1）。8 の根拠: redistributor の領域 32 MiB を 1 vCPU あたりの大きさ（`hv_gic_get_redistributor_size`）で割った数と比べ、少ない方を上限にする。起動時に確かめて、超えていればエラーにする
- vCPU ごとに専用のスレッドを持つ（`hv_vcpu_create` も `hv_vcpu_run` も、そのスレッドの中で呼ぶ必要がある）
- MPIDR_EL1: vCPU i は `0x8000_0000 | i`（Aff0 = i）。今の 1 CPU と同じ形
- 起動時は vCPU 0 だけを走らせ、他は「OFF」で待たせる（条件変数）
- PSCI（DEN 0022）:
  - `CPU_ON`（0xC400_0003 / 0x8400_0003）: x1 = 対象の MPIDR、x2 = 開始番地、x3 = context
    - 対象が OFF なら、その vCPU を PC = x2、x0 = x3、PSTATE = EL1h（DAIF はすべてマスク）で走らせ、SUCCESS(0) を返す
    - ON か ON_PENDING なら ALREADY_ON(-4)、存在しない MPIDR なら INVALID_PARAMETERS(-2)
  - `CPU_OFF`（0x8400_0002）: 呼んだ vCPU を OFF にして、次の CPU_ON まで待たせる（戻らない）
  - `AFFINITY_INFO`（0xC400_0004 / 0x8400_0004）: x1 = MPIDR、x2 = レベル（0 だけ対応）。ON = 0、OFF = 1、ON_PENDING = 2
  - `PSCI_FEATURES`: 上のものを「対応」に加える
  - `SYSTEM_OFF` / `SYSTEM_RESET`: どの vCPU から呼ばれても全 vCPU を止める（`hv_vcpus_exit` に全 vCPU を渡す）
- デバイスモデル（PL011、PL031、PCI、CFIFlash）は、データアボートの処理全体を 1 つのロックで直列化する（単純さ優先。性能は後で）
- Device Tree: `/cpus` に `cpu@<i>` を n 個（`reg` = i、`enable-method` = "psci"）。`MachineLayout` に `cpuCount: Int = 1` を足す。`cpuCount == 1` の出力は今と 1 バイトも変えない
- GIC: HVF が vCPU ごとに redistributor を割り当てる。GICR_TYPER の affinity が MPIDR と合っているか、起動ログ（Linux の `GICv3: CPU1: found redistributor 1 region`）で確かめる
- 終了時の統計（exit の内訳）は vCPU ごとに出す

## 検証

1. 直接起動 `--cpus 4`: Linux の `smp: Brought up 1 node, 4 CPUs` と、`busybox nproc` で 4 が返ること
2. `--firmware --cpus 2`: edk2 は CPU 0 だけを使い、Linux が CPU 1 を起こせること
3. アイドル時の CPU 使用率が `--cpus 1` と大きく変わらないこと（WFI は HVF が処理する）
4. `--cpus 1` の V1〜V3 の起動が今までどおり動くこと
