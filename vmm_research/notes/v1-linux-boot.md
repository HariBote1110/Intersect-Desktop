# V1 結果: 自作 VMM で Linux が起動した（第 1 判断点の材料）

## 目的 / 仮説

`v1-design.md` の構成（HVF + HVF の GICv3、PL011、PSCI、自作 FDT）で Alpine 3.24.4 の Linux 6.18.60 を起動し、シェルのプロンプトを出す。

## 環境

- ホスト: Apple Silicon Mac、macOS 26.6.2、Xcode 26.5、Swift 6.3.2
- ゲスト: `vmm_research/external/alpine-3.24.4-netboot/`（入手元と SHA-256 は `v1-design.md`）
- 手順: `vmm_research/tools/vmm/run.sh`

## 結果

- **起動成功**。カーネルの起動ログは約 0.21 秒（ゲスト時刻）で `Run /bin/sh as init process` まで進み、busybox のシェルが PL011 経由で入出力できた（`echo INTERSECT-OK` が返る）。
- 仮想タイマ割り込みが届いている（`read -t 5` のタイムアウトが正しく働く）。

| 項目 | 値 |
| :--- | :--- |
| コード量 | 研究コード 1,700 行（main.swift 1,061、FDT 186、DeviceTree 145、PL011 308）+ テスト 700 行 |
| 委託 | DeepSeek V4.1 Flash に 4 部品を 1 回ずつ並列委託。差し戻し 0 回 |
| Claude の切り分け往復 | 0 回（設計と検証のみ） |
| exit の内訳（39 秒） | データアボート 33,659 / HVC 7 / システムレジスタ 2 / VTIMER 0 / WFI 0 |

### 分かったこと

- **VTIMER**: `hv_vcpu_types.h` の注記どおり、`VTIMER_ACTIVATED` で HVF がマスクを立てる。HVF の GIC を使う場合 INTID 27 は GIC 側が配送するので、VMM はマスクを外すだけでよい（手動の `set_spi` は不要）。
- **redistributor の領域は 32 MiB**（`hv_gic_get_redistributor_region_size` = 0x2000000、vCPU 最大数ぶん）。設計の 0x080A_0000 では UART と重なるため、実装は 0x0901_0000 にずらして起動した。**設計側のメモリ配置を見直す**（例: redistributor を 0x0A00_0000 以降、UART より上にまとめる）。
- システムレジスタのトラップは `S2_0_C1_C3_4` の 1 種類だけ（読み 0 で問題なし）。
- Linux は EL2 が無いので `kvm: HYP mode not available`（想定どおり）。

## 結論

仮説は採用。**V1 は委託 1 回・差し戻し無しで到達した**。手間は計画時の見積もりより大幅に小さい（GIC を HVF が提供すること、Logfare への部品単位の委託が機能したことが大きい）。

## 次の一手 / 未検証事項

- アイドル時の CPU 使用率: WFI の exit が 0 回で、データアボートが 39 秒で 3 万回超。シェル待ちの間にゲストが何をしているか（UART のポーリングか、WFI を HVF が内部で処理しているか）を確認する。
- PSCI の SYSTEM_OFF を実際に通す（busybox に `poweroff` が無いので `busybox poweroff -f` 等で試す）。
- 複数 vCPU（PSCI CPU_ON）。
- V2: virtio ブロックデバイス。
