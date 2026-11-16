# V0: Hypervisor.framework で vCPU を 1 つ動かす

## 目的 / 仮説

HVF で VM を作り、ゲストメモリを割り当て、vCPU 1 つで数命令を実行し、MMIO 書き込み（データアボート）と HVC の VM exit を捕まえられる。ad-hoc 署名 + `com.apple.security.hypervisor` entitlement で動く。

## 環境

- ホスト: Apple Silicon Mac、macOS 26.6.2、Xcode 26.5、Swift 6.3.2
- コード: `vmm_research/tools/v0/`（main.swift 204 行、DeepSeek V4.1 Flash が作成）

## 手順

```bash
cd vmm_research/tools/v0 && ./run.sh
```

ゲスト物理 0x4000_0000 に 2 MiB を割り当て、`movz x0,#0x1234` / `movz x1,#0x900,lsl#16` / `str w0,[x1]` / `hvc #0` / `b .` を置いて実行。

## 結果

```
data abort (EC=0x24):
  esr=0x93800046 isv=1 wnr=1 srt=x0 sas=2
  far=0x9000000 ipa=0x9000000
  mmio access: address=0x9000000 write, 4 bytes
  source register x0=0x1234 (raw 0x1234)
  resuming at PC=0x4000000c
HVC (EC=0x16): imm=0x0 pc=0x40000010 esr=0x5a000000
```

| 項目 | 結果 |
| :--- | :--- |
| ad-hoc 署名 + entitlement で HVF が使える | 可 |
| マップしていない IPA への書き込みが EC 0x24 で exit し、ISV=1 で命令を解読せずに MMIO を処理できる | 可 |
| データアボート後は VMM が PC を 4 進める必要がある | 確認（0x40000008 → 0x4000000c） |
| HVC の exit では PC が既に次の命令（0x40000010）を指している | 確認。HVC/PSCI 処理では PC を進めない |

## 結論

仮説は採用。V1 に進める。

### GIC について（SDK ヘッダの調査）

- macOS 15.0 以降、HVF が GICv3 をデバイスとして提供する（`hv_gic.h` ほか 5 ヘッダ、`hv_gic_*` 35 関数、すべて `API_AVAILABLE(macos(15.0))`）。distributor / redistributor / MSI 領域 / ICC・ICH・ICV レジスタまで含む。**GIC のソフトウェア実装は不要**。
- `hv_gic_create` は `hv_vm_create` の後、どの vCPU よりも前に呼ぶ。MSI は MSI 領域のベースと INTID 範囲の両方を設定したときだけ有効（Windows の PCIe MSI に使える見込み）。
- 物理タイマ（`CNTP_*`）は GIC デバイスを作った VM でのみ使える。
- GIC のバージョン指定は無い（GICv3 固定）。

## 次の一手 / 未検証事項

- V1: Linux arm64 カーネル（Image）+ DTB + initramfs、PL011 UART、HVF の GIC、仮想タイマ、PSCI（HVC）で、UART にシェルのプロンプトを出す。
- 外部バイナリ（カーネル・initramfs）の入手元を決める（Debian / Alpine の arm64 netboot カーネル + busybox initramfs など）。
