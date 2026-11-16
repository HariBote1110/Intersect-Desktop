# Windows on ARM ゲストにおける VZ 構成の調査レポート

対象: Intersect Desktop の Apple Virtualization.framework（VZ）上で Windows 11 ARM64 ゲストを動作させるための周辺技術調査。

---

## 1. Windows 11 ARM のインストーラ起動と TPM 2.0 / Secure Boot の要件回避

### 結論

**可（ただし回避策が必須）。** VZ には仮想 TPM が存在しないため、Windows 11 Setup のハードウェア要件を満たすことはできない。しかし、レジストリを使った検証回避や、`Autounattend.xml` による無人インストールが広く利用されている。実際に Virtualization.framework 上で Windows 11 ARM を起動させた実例も存在するが、元々 VZ は Windows を公式サポートしていない点に注意が必要。

### 根拠

- VZ は macOS と Linux のゲストを公式にサポートしている。Windows 11 は非サポートである。
  - 出典: [Apple Developer Forums — Windows 11 Support in macOS Virtualization Framework](https://developer.apple.com/forums/thread/784051)
- VZ 上であっても Windows 11 Setup は TPM / Secure Boot チェックを行うため、これらを満たせなければブロックされる。実例として、ベータ版のツールでは「TpmVersion: Hard」でハードブロックされた報告がある。
  - 出典: [Running Windows 11 and Server 2025 with macOS Virtualization.framework — Mustafa Akın](https://mustafaakin.dev/blog/windows-on-tart)
- 回避手法は主に以下の 2 通り。
  1. Windows PE 内で `regedit` を開き、`HKEY_LOCAL_MACHINE\SYSTEM\Setup\LabConfig` を新規作成し、`BypassTPMCheck`、`BypassSecureBootCheck` などを `DWORD 1` に設定する。
  2. インストールメディアに `Autounattend.xml` を配置し、同じレジストリ操作を WinPE フェーズの `RunSynchronousCommand` として自動実行する。
  - 出典: [virtio-win — Windows 11 VM installation on ARM64 with qemu](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu)
  - 出典: [raw.githubusercontent.com/memstechtips/UnattendedWinstall/main/autounattend.xml](https://raw.githubusercontent.com/memstechtips/UnattendedWinstall/main/autounattend.xml)
- VZ 上で Windows 11 ARM を動作させた実例
  - Oriel: `Autounattend.xml` で TPM / Secure Boot チェックをスキップしている（ただし当時はブートマネージャで黒画面に止まり、「実験的」としていた）。
    - 出典: [a-khalid/oriel — GitHub](https://github.com/a-khalid/oriel)
  - mustafaakin/tart Fork: Private API（PMU エミュレーション）と UEFI framebuffer ドライバを使い、無人インストールで Windows 11 ARM を動作させた報告がある。ただし、これは通常の VZ API 使用範囲では実現できない可能性がある。
    - 出典: [Running Windows 11 and Server 2025 with macOS Virtualization.framework — Mustafa Akın](https://mustafaakin.dev/blog/windows-on-tart)
- UTM は Apple Virtualization バックエンドを持つが、Windows は QEMU / Hypervisor.framework バックエンドで動作しており、`swtpm` による TPM エミュレーションや Secure Boot 対応 UEFI を利用している。
  - 出典: [UTM — Windows 11](https://docs.getutm.app/guides/windows)
  - 出典: [UTM Release v4.3.4](https://github.com/utmapp/UTM/releases/tag/v4.3.4)

### Intersect Desktop への影響

- VZ の `VZGenericPlatformConfiguration` と `VZEFIBootLoader` を使用する構成では、TPM は提供されない。そのため、インストール時にユーザーが LabConfig 回避を行うか、ISO 組み込みの `Autounattend.xml` で自動化する必要がある。
- 回避策を使わずにクリーンな Windows 11 ARM ISO からインストールしようとすると、Setup 画面で「この PC では Windows 11 を実行できません」とブロックされ進まない。
- Secure Boot に関しては、EFI 起動（`VZEFIBootLoader`）を採用しているため、設定がない以上実質的に無効な状態で進める前提となる。

---

## 2. Windows ARM64 向け VirtIO ドライバ（virtio-win）の入手先と対応デバイス

### 結論

**可。** virtio-win は ARM64 向けのドライバを公式 ISO に同梱しており、ストレージ（viostor / vioscsi）、ネットワーク（netkvm）、共有フォルダ（viofs）、シリアル（vioserial）、パネック（pvpanic）などが使える実例がある。ただし GPU（viogpu）は Display-Only ドライバ（viogpudo）にとどまり、完全な WDDM ドライバはない。

### 根拠

- 入手先
  - 安定版 ISO: <https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso>
  - 最新版 ISO: <https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/latest-virtio/virtio-win.iso>
  - 出典: [virtio-win-pkg-scripts/README.md](https://github.com/virtio-win/virtio-win-pkg-scripts/blob/master/README.md)
- ARM64 対応の実例
  - viostor: `viostor/w11/ARM64/` にある。
  - netkvm: ネットワークアダプタ用。
  - viofs: 共有ファイルシステム用（WinFsp が必要）。
  - vioserial: SPICE agent やその他の VirtIO serial 用途。
  - pvpanic: ゲストパニック検知用。
  - 出典: [github.com/virtio-win/kvm-guest-drivers-windows win11_arm64.ddf](https://github.com/virtio-win/kvm-guest-drivers-windows/blob/master/win11_arm64.ddf)
  - 出典: [Windows 11 VM installation on ARM64 with qemu — virtio-win](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu)
- ドライバ署名
  - Windows 10/11 ドライバは Microsoft attestation signature（開発用事前署名）付き。WHQL 署名は RHEL 有償サブスクリプション限定。
  - Secure Boot 有効時は Microsoft 署名ではないドライバが読み込めないケースがある。Intersect Desktop では Secure Boot を使わない想定なので実用上問題ない可能性が高い。
  - 出典: [virtio-win-pkg-scripts/README.md](https://github.com/virtio-win/virtio-win-pkg-scripts/blob/master/README.md)

### Intersect Desktop への影響

- `VZVirtioBlockDeviceConfiguration` + virtio-win `viostor/w11/ARM64` でストレージを認識させる。
- `VZVirtioNetworkDeviceConfiguration` + virtio-win `NetKVM/w11/ARM64` でネットワークを認識させる。
- 構成通りに SPICE agent 用の `VZVirtioConsoleDeviceConfiguration` を使う場合、`vioserial/w11/ARM64` も必要。
- 共有フォルダ（`VZVirtioFileSystemDeviceConfiguration`）を使う場合は `viofs/w11/ARM64` + WinFsp が必要。

---

## 3. virtio-fs を Windows ゲストで使う方法と ARM64 での可否

### 結論

**可。** virtio-fs Windows ゲストは正式に存在する。ARM64 でも WinFsp と virtio-win の viofs ドライバ + サービスにより動作する。

### 根拠

- 主な構成要素
  - WinFsp: Windows 上でユーザー空間ファイルシステムを実装するためのフレームワーク。ARM64 ネイティブ対応済み。
  - virtio-win の viofs ドライバと `virtiofs.exe` サービス。
  - 出典: [WinFsp on ARM64](https://winfsp.dev/doc/WinFsp-on-ARM64)
  - 出典: [Virtiofs: Shared file system — virtio-win Wiki](https://github.com/virtio-win/kvm-guest-drivers-windows/wiki/Virtiofs:-Shared-file-system)
  - 出典: [How to install virtiofs drivers on Windows](https://virtio-fs.gitlab.io/howto-windows.html)
- インストール手順（概要）
  1. WinFsp の MSI インストーラを実行し、「Core」機能を有効化。
  2. virtio-win ISO から `viofs/w11/ARM64` をデバイスマネージャーまたは `pnputil.exe` でインストール。
  3. `virtiofs.exe` をWindowsサービス（`VirtioFsSvc`）として登録・起動。
  4. デフォルトでは `Z:` 以下の空きドライブ文字へ自動マウントされる。
  - 出典: [How to install virtiofs drivers on Windows](https://virtio-fs.gitlab.io/howto-windows.html)
  - 出典: [Virtiofs: Shared file system — virtio-win Wiki](https://github.com/virtio-win/kvm-guest-drivers-windows/wiki/Virtiofs:-Shared-file-system)
- 制約
  - 大文字小文字の区別（`-i`）は実験的で、一部のケースで正しく動作しない可能性がある。
  - 出典: [Virtiofs: Shared file system — Known limitations](https://github.com/virtio-win/kvm-guest-drivers-windows/wiki/Virtiofs:-Shared-file-system#known-limitations)

### Intersect Desktop への影響

- `VZVirtioFileSystemDeviceConfiguration` で tag を指定して共有フォルダを作成する構成はそのまま使える。
- ただし、Windows ゲスト内では WinFsp + viofs ドライバ + サービスを自動・手動でインストールする必要がある。
- Apple Silicon → Windows ARM64 なので、WinFsp の ARM64 バイナリと virtio-win の ARM64 ビルドを使う必要がある。

---

## 4. SPICE vdagent / clipboard 共有の Windows ARM64 対応

### 結論

**不明 / 一部可と思われるが確認できていない。**

- `VZSpiceAgentPortAttachment` は Apple の API 上で clipboard 共有を有効にする仕組みであり、Linux/macOS ゲストでは既存の SPICE agent と組み合わせて動作する。
- Windows ARM64 向けの公式な SPICE vdagent バイナリは、本調査では発見できなかった。x64 用は存在するが、ARM64 版の配布・ビルド手順は不明。
- VZ の SPICE agent ポートはゲスト側に `com.redhat.spice.0` という VirtIO serial ポートを提供する。もし Windows ARM64 版の vdagent が存在すれば、同じポートを使って動作する可能性があるが、実証例なし。

### 根拠

- `VZSpiceAgentPortAttachment` の目的はホストと VM 間のクリップボード共有。
  - 出典: [Apple Developer Documentation — VZSpiceAgentPortAttachment](https://developer.apple.com/documentation/virtualization/vzspiceagentportattachment)
- Linux/macOS の話では `spice-vdagent` が必要とされている。
  - 出典: [UTM Documentation — Clipboard](https://docs.getutm.app/guest-support/sharing/clipboard/)
- Windows 用 SPICE agent
  - 公式サイトのダウンロード一覧には Windows 版 `vdagent` がある。
  - 出典: [spice-space.org — Index of /download/windows/vdagent](https://spice-space.org/download/windows/vdagent)
  - ただし ARM64 アーキテクチャ用のバイナリがここに含まれているかは不明。
- コミュニティフォーク（nefarius/vd_agent）
  - 元の freedesktop.org 版 vd_agent を維持している。x64 MSVC ビルドの説明もあるが、ARM64 ビルドの言及は本調査範囲では発見できなかった。
  - 出典: [nefarius/vd_agent — GitHub](https://github.com/nefarius/vd_agent)
- UTM リポジトリ（utmapp/vd_agent）は macOS 用安迪庫メントを含む。Windows については QEMU バックエンド時代のもので、Apple Virtualization バックエンドでの Windows 対応は別の仕組みを利用している可能性がある。
  - 出典: [utmapp/vd_agent — GitHub](https://github.com/utmapp/vd_agent)

### Intersect Desktop への影響

- `VZSpiceAgentPortAttachment` を設定しても、ゲスト側に対応する SPICE agent がなければ clipboard 共有は機能しない。
- Windows ARM64 ゲストで clipboard 共有を実現する場合、以下のいずれかが必要になる。
  1. ARM64 版 Windows SPICE vdagent の入手 / ビルド。
  2. 入手できない場合は、VirtIO serial ポートを使った自作の小さな clipboard エージェントを開発する。
- PLAN.md §3 にある「既存の公開エージェントが使える範囲では無理に自作しない」という方針は、Windows ARM64 では適用可能かどうか確認が必要。

---

## 5. VirtIO GPU の Windows ARM64 ドライバ状況

### 結論

**Display-Only ドライバ（viogpudo）は存在する。しかし完全な WDDM / GPU アクセラレーション対応ドライバは存在せず、解像度変更も限定的。** VZ の `VZVirtioGraphicsDeviceConfiguration` は VirtIO GPU デバイスを提供するが、Windows ゲストではドライバ品質に注意が必要。

### 根拠

- virtio-win には viogpu の Windows ドライバがある。x64 / ARM64 両方のビルドが確認できる。
  - 出典: [virtio-win/kvm-guest-drivers-windows viogpu/viogpu.sln](https://github.com/virtio-win/kvm-guest-drivers-windows/blob/master/viogpu/viogpu.sln)
  - 出典: [win11_arm64.ddf](https://github.com/virtio-win/kvm-guest-drivers-windows/blob/master/win11_arm64.ddf)
- Windows ARM64 で viogpudo を使った実例があるが、解像度を変更できない問題が報告されている。
  - 出典: [GitHub issue #805 — [Windows 11][aarch64] how to configure virtio-gpu](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/805)
- 完全な WDDM ドライバは存在せず、Red Hat 関係者も「Display Only Driver（DOD）のみ」と回答している。
  - 出典: [GitHub issue #1558 — Anyone has the compiled ARM64 WDDM driver for viogpu?](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1558)
- VZ 上では、Windows Boot Manager が VZ の仮想 GPU に対して書き込む際に問題が起きたという観測もある。
  - 出典: [Running Windows 11 and Server 2025 with macOS Virtualization.framework](https://mustafaakin.dev/blog/windows-on-tart)
  - 出典: [GitHub issue #1720 — viogpudo: mode change fails on a host that refuses](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1720)

### Intersect Desktop への影響

- `VZVirtioGraphicsDeviceConfiguration` を使用する場合、Windows ARM64 ゲストには virtio-win の `viogpudo` が必要。なお、インストール中はドライバがないため表示が出ない可能性がある。
- 解像度変更やフルスクリーン対応は制限が大きい。表示が出ればよいという用途では使えるが、デスクトップ利用での操作性は低い。
- GPU アクセラレーションの利用は現時点では不可能に近い。

---

## 6. 初期セットアップ補助で自動化できる範囲の提案

### 結論

**半自動化は可能。**

- Windows インストールメディアの改変なしに回避策を注入することは難しいため、ユーザーが提供した Windows 11 ARM64 ISO に対して、`Autounattend.xml` を注入した新しい ISO / ブートメディアを生成する、もしくは初回セットアップマニュアルを提示するのが現実的。
- virtio-win ドライバのインストールは、無人セットアップ中に `FirstLogonCommands` や `RunSynchronousCommand` を使って自動化できる実例がある。
- WinFsp + viofs サービスも初回ログオン時のスクリプトで自動インストール可能（サイレント MSI 実行 + `pnputil.exe` + `sc.exe` 登録）。
- SPICE clipboard は、Windows ARM64 用 agent が入手できれば自動化できる。存在しない場合は別途対応が必要。

### 根拠

- Oriel プロジェクトでは、`Autounattend.xml` を生成し、TPM/Secure Boot チェックをスキップしつつ、virtio-win のネットワークドライバを初回ログオン時にインストールする仕組みを採用している。
  - 出典: [a-khalid/oriel — GitHub](https://github.com/a-khalid/oriel)
- `Autounattend.xml` による TPM/Secure Boot 回避の例
  - 出典: [UnattendedWinstall/autounattend.xml](https://raw.githubusercontent.com/memstechtips/UnattendedWinstall/main/autounattend.xml)
- WinFsp + viofs のサイレントインストール
  - `msiexec /i WinFsp.msi /qn INSTALLLEVEL=1000` のような方法が使える。
  - `pnputil /add-driver viofs.inf /install` でドライバをインストール。
  - `sc.exe create VirtioFsSvc ...` でサービスを登録。
  - 出典: [Virtiofs: Shared file system](https://github.com/virtio-win/kvm-guest-drivers-windows/wiki/Virtiofs:-Shared-file-system)
  - 出典: [How to install virtiofs drivers on Windows](https://virtio-fs.gitlab.io/howto-windows.html)
- Mustafa Akın の tart Fork では、Windows イメージをあらかじめ構築し `tart create --from-iso` で一発インストールできるようにしている。これは「ゲスト側での作業」を事前に済ませたイメージ配布形態に近い。
  - 出典: [Running Windows 11 and Server 2025 with macOS Virtualization.framework](https://mustafaakin.dev/blog/windows-on-tart)

### 提案の範囲

PLAN.md §4「VirtIO ドライバ適用までの手順案内と半自動化」に沿い、以下を提案する。

1. **前提条件チェッカー**
   - Windows 11 ARM64 ISO と virtio-win ISO が存在することを確認する CLI / UI チェッカー。
2. **ISO 補助生成（任意）**
   - 既存 ISO に `Autounattend.xml` を追加した新規 ISO を生成するコマンドを提供。
   - ただし ISO 改変は Microsoft のライセンス条項に抵触する可能性があるため、ユーザー自身が実行する形にする。
3. **マニュアル手順の提示**
   - Setup 内で `LabConfig` を作成する手順。
   - カスタムインストール時に `viostor/w11/ARM64` をロードする手順。
   - OOBE で `OOBE\BYPASSNRO` を使う手順（Microsoft アカウント強制回避のため）。
4. **初回ログオン後の自動ドライバ適用スクリプト**
   - `FirstLogonCommands` または VM 内に置かれた PowerShell スクリプトで以下を自動化。
     - netkvm / viostor / viofs / vioserial / viogpu のドライバインストール。
     - WinFsp のインストール。
     - VirtioFsSvc の登録と起動。
     - SPICE agent が見つかればそのインストールと起動。
5. **状態確認コマンド**
   - インストール後に Device Manager のデバイス状態を表示・診断する簡易コマンド（VM 内で実行）。

---

## 未解決の疑問

- `VZEFIBootLoader` + `VZGenericPlatformConfiguration` + Windows 11 ARM64 ISO の組み合わせで、インストーラが実際に GUI を表示するまでに何が必要かは、公開情報だけでは確信できない。おそらく PMU エミュレーションのような Private API を使うケースと、単純に VirtIO GPU が表示に至らないだけのケースがあると思われるが、本プロジェクトでどこまで追うかは未決定。
- Windows ARM64 版の SPICE vdagent が存在するか、配布されているか、もし存在しなければコミュニティビルド・自己ビルドが可能かは確認できなかった。これは `VZSpiceAgentPortAttachment` を Windows で利用する上で最大の不確実要素。
- `VZSpiceAgentPortAttachment` が Windows ゲストの `com.redhat.spice.0` VirtIO serial ポートで動作することは技術的に自然だが、Apple が正式に Windows ゲストをサポートしていないため、実動作は検証が必要。
- virtio-win の viogpudo が VZ の `VZVirtioGraphicsDeviceConfiguration` に対して正しくロードし、画面が表示されるかは未確認。QEMU/KVM 上での事例しか見つけられていない。
- Windows 11 ARM64 の `OOBE\BYPASSNRO` が将来の Windows 更新で無効化されない保証はない。
- Secure Boot を使わない場合の virtio-win ドライバ署名に関する実用上の警告について、Intersect Desktop の使用シナリオで具体的に問題になるかは未検証。

---

## 裏取り（GLM 5.3、2026-11-17）

上のレポート（Kimi K2.7）を別モデルで一次情報と照合した結果。**本節が上の記述より優先する。**

| # | レポートの主張 | 判定 | 要点 |
| :--- | :--- | :--- | :--- |
| 1 | 回避策があれば VZ でインストーラが動く | **誤り** | 公開 API だけで Windows 11 ARM が起動した例は無い。Oriel（公開 API のみ）はブートマネージャで黒画面。tart の公式回答も「現状不可能」 |
| 2 | 動作例は非公開 API（PMU エミュレーション）を使う | **正しい** | `VZGenericPlatformConfiguration` の非公開メソッド `_setPerformanceMonitoringUnitEmulationEnabled:` が必須。独立した 2 プロジェクト（mustafaakin/tart フォーク、openVM）が同じ結論。加えて自作の UEFI フレームバッファドライバと、Windows Setup を使わない DISM 直適用のインストーラが必要（Setup は TPM の後、ディスク構成で失敗し、WinPE は画面も出ない） |
| 3 | ARM64 版 vdagent も VZ での実例も無い | **誤り** | UTM の Guest Tools が ARM64 版 vdagent / vdservice を配布（ただし QEMU バックエンドでの実例）。VZ では tart フォークが `VZSpiceAgentPortAttachment` + 自作エージェント（`com.redhat.spice.0` を vioserial 経由で開く）でクリップボード共有を実証 |
| 4 | viogpudo の VZ での動作は未確認 | **動作する** | virtio-win issue #1720（2026-11、macOS 27.2）で VZ 上の表示を確認。解像度変更の不具合は修正 PR が上流で審査中 |

出典: mustafaakin.dev/blog/windows-on-tart（2026-10-01）、github.com/arsh342/openvm、github.com/a-khalid/oriel、tart issue #1123、virtio-win issues #1558 / #1720、UTM issues #7681 / #7937、Apple Developer Forums thread 784051。

### Intersect Desktop への影響

- PLAN.md §4 の完了条件「日常用途の Windows ARM VM が本アプリで起動」は、**公開 API の VZ だけでは満たせない**。選択肢は (a) VZ + 非公開 API（macOS の更新で壊れうる）、(b) Windows は QEMU（HVF）バックエンドで動かす（UTM と同じ方式。swtpm で TPM も用意できる）、(c) Phase A の Windows 対応を見送る。判断はユーザー。
- Linux ARM ゲストは公開 API の VZ で問題なく動く（非公開 API は Windows のみ必要）。
