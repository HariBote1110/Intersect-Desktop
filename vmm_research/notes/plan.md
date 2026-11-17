# 自作 VMM 研究計画（実験トラック V）

## 目的 / 仮説

QEMU の代わりに、Hypervisor.framework（HVF）の上に自作の VMM を書き、Windows 11 ARM ゲストを起動できるか、どれくらいの手間で届くかを見極める。

- 仮説: 段階を区切れば、各段階は Logfare ワーカーへの委託で実装でき、Claude は仕様・検証・切り分けに専念できる
- 反証となる結果: 段階 V1（Linux 起動）や V3（UEFI 起動）で、切り分けに時間がかかり続けて先に進めない

2026-11-17 更新: ユーザー決定により、Windows で「まともに使える」なら自作 VMM をメインにし、QEMU は選べる形で残す（切り替え基準は PLAN.md §3）。基準を満たすまでは本線（Windows は QEMU、Linux は VZ）を止めない。

## 段階と判断基準

| 段階 | 到達目標 | 判断 |
| :--- | :--- | :--- |
| V0 | HVF で VM を作り、メモリを割り当て、vCPU 1 つで数命令を実行し、MMIO 書き込み（データアボート）と HVC の VM exit を捕まえられる | 通らなければ entitlement・署名・OS 制約を記録して中止 |
| V1 | 自作 VMM で Linux arm64 カーネル（Image + DTB + initramfs）が起動し、PL011 UART にシェルのプロンプトが出る。GICv3 は HVF の GIC API（macOS 15 以降）を使えるか確認する | **第 1 判断点**: 実装量と切り分けに要した手間を記録し、続行か中止かをユーザーと決める |
| V2 | virtio（mmio か PCI）のブロックデバイスでルートファイルシステムを読める | |
| V3 | edk2（QEMU virt 用ビルド）を流用して UEFI シェルまで起動する（QEMU virt と同じメモリ配置と fw_cfg を用意する） | **第 2 判断点**: Windows に必要な残り（ACPI・XHCI・NVMe・ramfb・TPM）の見積もりと合わせて判断 |
| V4 | Windows 11 ARM の Setup の最初の画面が出る | |
| V5 | Windows のインストールが終わり、デスクトップで日常操作ができる | PLAN.md §3 の切り替え基準で QEMU と比べる |

中止した場合の選択肢（ユーザー決定 2026-11-17）: QEMU を別プロセスで使い続ける。必要ならプロジェクトのライセンスを GPL v2 に変えて QEMU の組み込みも検討する。

## 進め方の決まり

- 研究コードは `vmm_research/` 内の独立した SwiftPM パッケージに置く。本線のパッケージには入れない（昇格は `/development` の TDD でやり直す）。
- **クリーンルーム**: QEMU・crosvm・cloud-hypervisor などは仕組みの理解のために読んでよいが、コードは写さない。特に QEMU には GPLv2 のみのファイルがあり、GPL-3.0 の本プロジェクトとは混ぜられない。根拠にした仕様（Arm ARM、GIC 仕様、Device Tree、virtio 仕様、UEFI/ACPI 仕様、Apple のドキュメント）をノートに書く。
- テスト用のカーネル・initramfs・ファームウェアなどの外部バイナリは `external/` に置く（git 管理外）。入手元とバージョンをノートに書く。
- HVF の利用には `com.apple.security.hypervisor` entitlement が必要。研究用バイナリは ad-hoc 署名（`codesign -s - --entitlements`）で付与する。
- 各段階の結果は `notes/` に記録する（行数・ワーカーへの委託回数・切り分けに要した往復回数も残す。第 1・第 2 判断点の材料にする）。

## 環境

- ホスト: Apple Silicon Mac、macOS 26.6.2、Xcode 26.5、Swift 6.3.2
