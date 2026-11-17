# Windows ゲストのバックエンドを QEMU にする

## Decision

- Windows 11 ARM ゲストは QEMU（`qemu-system-aarch64`、HVF 加速）で動かす。Linux ARM ゲストは引き続き VZ。（ユーザー決定 2026-11-17）
- 同じ VM 定義ファイル（`progress/vm-definition-schema.md`）から、`guest` に応じてバックエンドを選ぶ。`linux-arm` → VZ、`windows-arm` → QEMU。
- 性能は後から詰める。まず Windows Setup が通り、日常の操作ができることを優先する。

## Alternatives considered

- **VZ + 非公開 API**（`_setPerformanceMonitoringUnitEmulationEnabled`、自作 UEFI 表示ドライバ、DISM による独自インストーラ）: 軽いが macOS の更新で壊れうる。インストーラまで自作になる。不採用。
- **Phase A で Windows を見送る**: 完了条件の主目的（日常の Windows VM の移行）が果たせない。不採用。

## Constraints / Gotchas

- 根拠は `progress/research-windows-arm-guest.md`（Kimi 調査 + GLM 裏取り）。
- QEMU と swtpm はアプリに同梱するか、Homebrew 等の外部インストールを前提にするかが未決定（PLAN.md §10 のリリース形態と関わる）。
- ディスクは raw を基本にして APFS クローンのスナップショットをそのまま使う想定（qcow2 との比較は QEMU 構成の調査で確定させる）。

## 2026-11-17 追記: 自作 VMM をメインの目標にする

- ユーザー決定: Windows で「まともに使える」なら QEMU 路線ではなく自作 VMM をメインにする。QEMU も選べる形で残す。
- 「まともに使える」の判定は PLAN.md §3 の切り替え基準（インストール完了・起動時間・ディスクとネットワーク・アイドル時の CPU・画面と入力・連続稼働）で、QEMU と比べて行う。
- 背景: 自作 VMM の V0〜V3（HVF の vCPU、Linux の直接起動、PCIe + virtio-blk、edk2 の UEFI 起動）は、委託の差し戻しがほぼ無いまま進んだ（`vmm_research/notes/v3-uefi-boot.md`）。
- 基準を満たすまでは QEMU バックエンドが既定。QEMU 側の作業（起動単位など）は止めない。
