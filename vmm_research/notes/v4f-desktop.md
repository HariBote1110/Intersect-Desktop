# V4f: Windows 11 arm64 が OOBE を越えてデスクトップに着いた（作業 Q3・H3）

## 目的
- インストールのあと、OOBE をローカルアカウントで越え、デスクトップまで進む。
- デスクトップで、足りないもの（ドライバー・画面・ネットワーク）を洗い出す。

ユーザーの許可（2026-11-23）:
- VM の中だけのローカルアカウント `secant` を作る。パスワードは空にする。
- ネットワークにはつながない。
- プライバシーの設定は最小にする。

## 環境
- VMM: main 0f67311。xHCI の Slot State の確認、`--control-fifo`、`--usb-net` を含む。
- ゲスト: 4 vCPU、4096 MiB、NVMe 64 GiB
- 作業者:
  - Qwen4 Max: インストールと、OOBE の最初の試み
  - Haiku 5.5: OOBE からあと

## 手順と結果
- インストール（Q3）:
  - 「インストール」から OOBE まで約 7 分半。warm reset は 2 回で、エラーは 0 件。
  - 原本は win-oobe-base-*。
- OOBE（H3）:
  1. Shift+F10 で cmd が開く。ただし入力は後ろの OOBE の窓に行く。`--control-fifo` で cmd の窓を `click` すると、入力が届いた。
  2. `start ms-cxh:localonly` で、ローカルユーザー作成の画面が出た（26300 でも使えた）。`secant` を作り、パスワードは空にした。
  3. プライバシーの設定は、位置情報・デバイスの検索・手書き入力・パーソナライズをオフ、診断データは「必須のみ」にした。
  4. デスクトップに着いた。原本は win-desktop-base-*。
- デスクトップで調べたこと:
  - `ver`: 10.0.26300.9457
  - 問題のあるデバイス: なし（`pnputil /enum-devices /problem`）。PnP 44 台は、すべて OK。
  - 画面: 800×600。Win32_VideoController は 0 件で、ファームウェアの GOP（ramfb）の上に描いているだけ。
  - 終わり方: `shutdown /s /t 0` で約 20 秒後に PSCI SYSTEM_OFF が来て、VMM が自分で終わった。
  - 2 回目の起動: 約 50 秒でデスクトップ。サインインの画面は出なかった。
- ネットワーク（2 回目の起動、`--usb-net`）:
  - 「UsbNcm Host Device」は Error。Problem Code は 10（開始できない）で、ProblemStatus は 0xC0000483。
  - IP は無く、ping・nslookup・curl はどれも失敗した。

## 結論
- **Windows 11 arm64 は、自作の VMM（Secant Engine）でデスクトップまで動く。** 入力・ディスク・再起動・電源断も動く。
- まともに使うために残っているもの:
  1. ネットワーク: Windows の UsbNcm が、VMM の NCM のデバイスの開始に失敗する。原因が VMM 側か、ドライバー側の要求かは、まだ切り分けていない。
  2. 画面: 800×600 に固定されている。表示のドライバーが無い。
  3. 性能・共有フォルダ・クリップボード: まだ測っていない。

## 原本の置き場
- vmm_research/external/images/win-oobe-base-*
- vmm_research/external/images/win-desktop-base-*
- どちらも書き込み禁止で、git の管理の外。
