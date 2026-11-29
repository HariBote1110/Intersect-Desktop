# E2a 結果: Secant で viogpu3d の KMD を virtio の初期化の最後まで進める

## 目的 / 仮説
- [gpu-3d-feasibility.md](gpu-3d-feasibility.md) の E2。virtio-gpu に 3D の機能ビット（VIRGL・RESOURCE_BLOB・CONTEXT_INIT）と Neptune の capset を出せば、viogpu-wddm v0.6 の KMD が Secant で起動する、という仮説。段階分けは `progress/secant-virtio-gpu-3d.md`。

## 環境
- ホスト: Apple M4、macOS 26.6.2。ゲスト: win-e0（Windows 11 arm64 26300、viogpu3d の oem3.inf を導入済み）。経緯は `vmm_research/external/images/win-e0/README.txt` の「段階 E2a」以降。
- Secant: main の ea65867（`--virtio-gpu-3d`）、99a5be2（起動 framebuffer の割り当てを保つ）、d94672e（`SECANT_VIRTIO_TRACE`）、f633a27（MSI-X のベクター）。
- 起動: `--virtio-gpu 1920x1080 --virtio-gpu-3d --gpu-boot-framebuffer --display-size 1920x1080`、4 vCPU、8192 MiB。

## 手順と結果（起動ごと）
| 起動 | VMM | 結果 |
|---|---|---|
| 1 | ea65867 | 起動ロゴで止まる。ゲストが BAR0 のデコードを切ったあと、外された framebuffer（0x10000000）に `DC ZVA`（pc 0xfffff80047333694）と SIMD のストアを続け、1 回ごとにトラップと 1 行のログ。vCPU 2 だけでデータアボート約 320 万回 |
| 2 | 99a5be2 | デスクトップまで約 1.5 分。デバイスは問題コード 43（CM_PROB_FAILED_POST_START）、VioGpu3D は STOPPED（1077）。VMM の記録は `commands [none]`（GPU のコマンドが 1 つも来ない） |
| 3 | d94672e、記録あり | 手続きの記録: ACK → DRIVER → 機能 0x1_0000_0019 を受理 → FEATURES_OK → `msix_config write 0x0000 read back 0xFFFF` → **FAILED（0x8B）** |
| 4 | f633a27、記録あり | `msix_config` が受理され、キュー 0・1（各 256）を有効化。num_scanouts・num_capsets（どちらも 1）を読んで **DRIVER_OK**。コマンドが届く（下表）。ただし画面は起動ロゴのまま更新されず、結果の窓は読めなかった |

起動 4 で届いたコマンド（VMM の終了時の集計、`vmm-run14-e2a2-msix-trace.log`）
| コマンド | 回数 | Secant の応答 |
|---|---|---|
| GET_DISPLAY_INFO (0x100) | 1 | OK |
| GET_CAPSET_INFO (0x108) | 1 | OK（Neptune） |
| RESOURCE_CREATE_2D / ATTACH / DETACH / UNREF | 2 / 6 / 2 / 6 | OK |
| SET_SCANOUT / RESOURCE_FLUSH | 49 / 51 | 「scanout none、0 frame(s) flushed」（届いた画面が無い） |
| RESOURCE_CREATE_3D (0x204) | 4 | ERR_UNSPEC（未実装） |
| RESOURCE_UNMAP_BLOB (0x209) | 4 | ERR_UNSPEC |
| CTX_DESTROY (0x201) | 1162 | ERR_UNSPEC。CTX_CREATE（0x200）は 1 回も来ていない |

- MSI-X の Enable は一度も立たず、割り込みは INTx で届いていた。

## 結論
- **仮説は一部支持。** 機能ビットと capset だけでは足りず、VMM の 2 つの食い違いを直して初めて、KMD が virtio の初期化を終えた（DRIVER_OK）。
  1. 起動 framebuffer: ゲストがデコードを切ったあとも、Windows の起動表示は古い framebuffer に書き続ける。外すと 1 ストアごとにトラップして止まって見える。→ 同じアドレスで、ほかの BAR が重ならない間は割り当てを保つ（99a5be2）。
  2. MSI-X のベクター: Windows の表示ドライバーは、MSI-X の Enable を立てる前に `msix_config` を書く。Secant は Enable が無いと NO_VECTOR を返していた。→ QEMU と同じく、表の範囲内なら Enable に関係なく保存して読み戻す（f633a27）。
- KMD が「起動した」かは確定していない（デバイスの状態は起動 4 では読めなかった）。ただし、DRIVER_OK のあとに表示の手続き（GET_DISPLAY_INFO、SET_SCANOUT、FLUSH）を回している。
- **画面が出ない理由（推定）:** 主画面の資源を `RESOURCE_CREATE_3D` で作ろうとして断られ、走査出力に届く 2D の画面が無い。つまり viogpu3d では、デスクトップを出すことにも 3D の資源が要る。CTX_DESTROY の 1,162 回は、断られたあとの片付けか再試行と読む（未確認）。
- E2a の範囲はここまで。この先（3D の資源・コンテキスト・SUBMIT_3D・blob）は virglrenderer を Secant につなぐ E3 の仕事になる。

## 次の一手 / 未検証事項
- E3 の前提として、外部依存の扱いを決める。virglrenderer（UTM の neptune ブランチ）、DXMT か D3DMetal、MoltenVK・ANGLE を同梱するか。Secant は外部依存を無くす方針なので、ユーザーの判断が要る。
- E2b（64 ビットの BAR と、4 GiB より上の窓、共有メモリーの capability）。blob の割り当てに要る。
- 起動 4 でのデバイスの状態（問題コード）を確かめる。画面が出ないので、結果は FAT32 の出力ディスクか共有フォルダーで取る仕組みを Secant にも用意したい（UTM では FAT32 の 2 台目のディスクで取れた）。
- CTX_DESTROY の嵐の理由を、KMD のソース（viogpu_adapter.cpp の 3D の資源の失敗時の処理）で確かめる。
