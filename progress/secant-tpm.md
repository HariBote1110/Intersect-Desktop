# Secant の仮想 TPM 2.0

## 目的

Windows 11 のインストールを LabConfig の回避なしで通す（Parallels と同じ手軽さ）。あわせて BitLocker・Windows Hello が TPM を使えるようにする。

## 決定（2026-11-28）

- **TPM の中身は、公式の参照実装 ms-tpm-20-ref をソースごと同梱してビルドする**（ユーザー決定）。Swift での全自作と libtpms は採らない。
  - 版: タグ `v1.83r1`（commit ee21db0a、TPM 2.0 Library 1.83）。ライセンスは BSD（2 条項）で、本体の GPL-3.0 と両立する。
  - 暗号は OpenSSL を使う。要件は 3.0.10 以上で、edk2 に入っている OpenSSL 3.5.7（Apache-2.0）で足りる。
  - 公式のビルド手順は macOS に対応していない。必要なソースは自前の手順でまとめる。
- **接続方式は CRB**。TIS（FIFO）は使わない。
  - 理由 1: Microsoft の TPM2 ACPI プロファイルで、TIS（Start Method 6）は「非準拠」扱い。
  - 理由 2: Windows ARM64 は TIS で TPM を初期化できないという報告がある（QEMU issue 830）。QEMU も Windows ARM 向けに CRB の sysbus 装置を足した。
  - 理由 3: Microsoft 自身の ARM 仮想機（Project Mu）も CRB を使う。
  - CRB は一つのバッファで送受信するので、FIFO より作りやすい。
- **ファームウェアの検出の仕組み**（edk2-stable202608 で確認）
  - DTB に compatible `"tcg,tpm-tis-mmio"` のノードがあると、PlatformPeiLib が PcdTpmBaseAddress を設定する（PlatformPeiLib.c:224）。名前は TIS でも、ここは見つけるための目印にすぎない。
  - 接続方式は、Tpm2GetPtpInterface が INTERFACE_ID レジスタを読んで自動で決める（Tpm2Ptp.c:411）。CRB と答えれば CRB として使う。
  - ビルドは `-D TPM2_ENABLE=TRUE` にする。Tcg2Pei・Tcg2Dxe・Tcg2Config・QEMU 版の PPI ライブラリが入る。
  - **ACPI の TPM2 表と DSDT の装置（`_HID MSFT0101`）は Secant が作る。** ArmVirt のビルドには Tcg2Acpi が入っておらず、ファームウェアは何も足さない。
  - PPI（fw_cfg の `etc/tpm/config`）は、無くても起動は続く。PPI の操作が失敗するだけ。Windows は `_DSM` のエラーを記録するので、後の段階で最小の `_DSM` を用意する。
- **番地**: 0x0C00_0000 から 0x5000 バイト（未割り当て）。redistributor の上限検査（0x0C00_0000）を足す。

## 段階

| 段階 | 内容 | 終わりの条件 |
| :--- | :--- | :--- |
| T1 | ms-tpm-20-ref を取得し、macOS でライブラリとして作る方法を決める。暗号の分担（OpenSSL を全部使うか、ハッシュなどは CommonCrypto を使うか）、プラットフォーム側の関数（NV・時計・乱数・locality・取り消し）、入口（`_TPM_Init`、`TPM_Manufacture`、`ExecuteCommand`）を洗い出す | 研究ノートに手順を書き、ホスト上で `TPM2_Startup` と `TPM2_GetRandom` が通る |
| T2 ✅ | Swift から呼べる TPM エンジン（SecantTPM）を作る。製造、起動、命令の実行、NV 状態の保存と読み込み（バンドルの `secant/tpm-state.bin`） | 単体テストで Startup・GetCapability・PCR_Extend・CreatePrimary が通り、保存後に読み直しても状態が残る |
| T3 ✅ | CRB の MMIO 装置、DTB のノード、ACPI の TPM2 表と DSDT の `TPM0`（MSFT0101）を作る | ファームウェアが TPM を見つけ、計測付きの起動が終わる（Tcg2Dxe のログで確認） |
| T4 | ファームウェアを `TPM2_ENABLE=TRUE` で作り直す。最小の PPI（`_DSM`）を用意する | Windows の tpm.msc で「TPM は使用する準備ができています」と出る |
| T5 ✅ | Windows 11 のインストールを ISO から回避なしで通す | 「この PC では Windows 11 を実行できません」が出ない |
| T6 | アプリへの組み込み。TPM の状態を VM と一緒に扱う（スナップショット・複製・削除） | 複製した VM の TPM の扱いを決め、テストで確認する |

## 注意

- TPM の状態を失うと、BitLocker やデバイスの暗号化が回復キーを求める。保存は確実に（書き込みは一時ファイルに書いてから入れ替える）。
- 0 を返す未割り当ての番地にしておくと、ファームウェアが「TPM あり」と誤判定するおそれがある。装置を置かないときは DTB のノードも出さない。
- QEMU のソースは仕組みの理解のために読んでよいが、写さない（GPLv2 のファイルがある）。

## T2 の結果（2026-11-28）

- 参照実装のソースは変えず、NVMem.c と Entropy.c を外してグルー（`tools/tpm/secant_tpm_glue.c`）に替えた。NV はメモリだけ、乱数は arc4random_buf。
- `Vendor/SecantTPMCore.xcframework`（11 MB、arm64）。`build-secant-tpm-core.sh` で再現できる（ZERO_AR_DATE=1 で同じ sha256）。
- 詳細と未検証の項目は `vmm_research/notes/t2-tpm-swift-engine.md`。

## T3 の結果（2026-11-28）

- 装置: `Sources/SecantCore/TPMCRBDevice.swift`。命令の実行は `executor` の関数で渡すので、SecantCore は SecantTPM に依存しない。
- 番地: 0x0C00_0000、0x5000 バイト（5 つの locality）。`tpmPlacementProblem` で redistributor の上限を検査する。
- レジスタは TpmPtp.h の値をそのまま使った（offset と bit は一致）。INTF_ID の下位 32 ビットは 0x010A_5811、VID 0x1014、DID 0x0001。
- 配線: `TPMHost`（`Sources/SecantMachine/TPMHost.swift`）がエンジンと状態ファイルを持つ。作成は `attachTPM`（SecantMachineBuild）、解放は `releaseResources`。命令ごとに世代が変わった時だけ保存し、解放時にも保存する。装置は `[weak host]` で持つので、解放すればエンジンも手放される。
- CLI: `secant --tpm-state <file>`。`--firmware` が必要で、`--no-acpi` とは併用できない（検証で拒否する）。
- ACPI: TPM 指定時だけ TPM2 表（revision 4、76 バイト、CRB 制御域 0x0C00_0040、開始方式 7）と `TPM0`（MSFT0101、`_STA` 0x0F、`_CRS` は 0x0C00_0000 の 0x5000）を作る。

### 仕様との違い

- **命令の長さはヘッダーから取る**: edk2 は CMD_SIZE に 0xF80（バッファ全体）を書く。参照実装の `ExecuteCommand` は、ヘッダーの commandSize と受け取った長さが違うと `TPM_RC_COMMAND_SIZE` で拒否する。そのため、ヘッダーの値が CMD_SIZE 以内なら、その長さで実行関数に渡す。
- **CMD_SIZE と RSP_SIZE は 0xF80 を既定値とし、書かれた値を読み返す**。
- **応答は 0xF80 バイトで切る**。残りの領域は 0 で埋める。
- **TPM 指定は `--firmware` と ACPI が必要**（指示に無い検証を足した）。カーネル直接起動や `--no-acpi` では TPM の意味が無いため。

### 未検証

- 実機（VM）の起動は行っていない。ファームウェアが TPM を見つけるかは T4 のファームウェア再ビルド後に確かめる。
- 保存の経路（TPMHost）は単体テストを書いていない。ホストで読み書きした結果は、CLI の検証（`--tpm-state` が `--no-acpi` と併用できないこと）までに限る。
- TPM2 表のチェックサムは loader が埋める。表の中身は単体テストで確かめた。

### 引き継ぎ

- T4: PPI（`_DSM`）と `TPM2_ENABLE=TRUE` のファームウェア。
- T5: Windows 11 の ISO からの導入。
- アプリ: `SecantLaunchPlanner` が全起動で `<bundle>/secant/tpm-state.bin` を `tpmStateURL` に渡す（ファイルが無ければ初回起動で TPM を作る）。

## ISV=0 のデータアボートの解釈（2026-11-29）

### 原因

- Windows の tpm.sys が、CRB の CTRL_CMD_SIZE（0x0C000058）へのアクセスを ISV=0 のデータアボートで行う（6 回）。
- ISV=0 では ESR から転送の内容が分からない。Secant はその命令を読まずに省略していたため、読み出しが落ち、TPM は Code 10 で失敗した。Windows Setup は TPM 2.0 を見つけられず止まる。

### 対応

- 命令を PC から取り出し、その命令の転送を、ISV=1 と同じデバイス経路で実行する。
- 純粋な部分は SecantCore にある。
  - `Stage1Walker`: stage-1 歩行（MMU off、4/16/64 KiB、ブロック・ページ、TTBR0/1 の選択、EPD、非正準アドレス）。
  - `ISV0Decoder`: LDP/STP・LDPSW、LDR/STR（符号拡張・前後インデックス・非スケール・SIMD&FP の B/H/S/D/Q）。それ以外は `unsupported`。
  - `ISV0Emulator`: 全要素の変換を先に済ませてから、読み書き、レジスタ、ベースの更新を行う。
- SecantMachine 側は `HypervisorISV0Environment`（レジスタ、SP、SIMD、ステージ 1 の制御レジスタ）と `accessDevice`（ISV=1 とエミュレーションで共有するデバイス経路）。
- 成功したら PC ごとに 1 回だけ `[v2] mmio: emulated ISV=0 ...` を記録する。失敗したら従来どおり省略し、理由（命令語・PC・アドレス）を記録する。

### 制約と注意

- SP は、EL1 で SPSel=1 のとき SP_EL1、それ以外は SP_EL0 を使う。EL2 は未対応。
- 出力アドレスは 48 ビットまで（52 ビットの OA は未対応）。
- 1 要素が 4 KiB の境界をまたぐ場合は、先頭の番地だけを変換する（未対応）。
- ロード・ペアで、ベースと同じレジスタへ書き戻す形（`ldp x0, x1, [x0], #16`）は CONSTRAINED UNPREDICTABLE のため未対応として省略する。
- ISV=0 の書き込みも実際に行うようになった。従来は省略していたため、変数ストアのバンクへの書き込みも届くようになる。
- **確認（2026-11-29）**: 同じ条件（Windows 11 26300 ARM64 ja-JP の ISO と答えメディア）で起動した。
  - `ISV=0 … skipping` は 0 件になった。`ldp w1, w8, [x10, #24]`（0x0C000058）と `ldp w1, w8, [x10, #36]`（0x0C000064）を、それぞれ 4 回解釈した。
  - Setup はハードウェアの確認を通り、約 8 分でデスクトップまで進んだ（再起動は 3 回）。
  - 途中で TPM の命令は約 2,700 回届いた（CreatePrimary・StartAuthSession・HMAC・EvictControl など）。
  - 失敗した命令は 0x18b（無い NV インデックス）、0x902、0x9a2、0x14c、Startup の 0x100。意味はまだ調べていない。
