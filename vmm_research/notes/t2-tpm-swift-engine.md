# T2: Swift から呼べる TPM エンジン（SecantTPM）を作り、NV の保存と読み込みを確かめる

## 目的 / 仮説

- 目的: T1 の参照実装を、アプリの本体（Package.swift）から Swift で呼べるようにする。NV は RAM に持ち、ホストが原子的に保存・読み込みする。
- 仮説: NVChip のファイルと rand() を外せば、参照実装のソースを変えずに、メモリだけの NV で命令が通り、保存した画像を読み直すと状態が残る。
- 反証の条件: 保存した NV の画像を新しいエンジンに読ませて Startup(CLEAR) した後、NV の定義と書き込みが残らない場合。→ 残った。仮説は採用。

## 構成

| 層 | 場所 | 中身 |
| :--- | :--- | :--- |
| 参照実装 | `external/ms-tpm-20-ref-v1.83r1`（読み取り専用） | 変更なし。NVMem.c と Entropy.c は使わない |
| 差し替え | `tools/tpm/secant_tpm_glue.c` | NV をメモリだけで持つ（NVChip を使わない）。乱数は arc4random_buf。C API の実体 |
| C API | `tools/tpm/secant_tpm.h` | 関数 7 個（下表） |
| 手順 | `tools/tpm/build-secant-tpm-core.sh` | TPM（224 件）、グルー、libcrypto を libtool で一つにし、xcframework にする |
| 差分 | `tools/tpm/build-tpm.sh` | `TPM_OUT` と `TPM_SKIP_PLATFORM` を足しただけ（既定の動きは T1 と同じ） |
| 配布物 | `Vendor/SecantTPMCore.xcframework`、`SecantTPMCore-BUILD-INFO.txt`、`Vendor/licenses/` | macOS arm64 の静的ライブラリと、ビルドの記録 |
| Swift | `Sources/SecantTPM/` | `TPMEngine`、`TPMStateFile`、`TPMCommand`（内部） |
| テスト | `Tests/SecantTPMTests/` | 11 件（suite 2 つ、engine は直列） |

### サイズ

| 項目 | 値 |
| :--- | :--- |
| `libSecantTPMCore.a`（TPM 224 件 + グルー + libcrypto 3.5.7） | 11,962,840 バイト（約 11.4 MiB） |
| うち libcrypto | 8,661,272 バイト（T1 の値） |
| xcframework（`du`） | 11 MB |
| NV の画像 | 16,384 バイト（NV_MEMORY_SIZE） |

## 決定

- **NV はメモリだけ**: `NVMem.c` を外し、グルーで `_plat__NvMemoryRead/Write/Clear/Move`、`_plat__NvCommit` などを RAM 上で実装した。`_plat__NvCommit` は前回の確定の画像と比べ、変わった時だけ世代番号を増やす。ファイルは書かない。
- **乱数**: `Entropy.c` を外し、`_plat__GetEntropy` を `arc4random_buf` にした。種の処理は不要。
- **時計**: `Clock.c`（`clock_gettime(CLOCK_MONOTONIC)`）は T1 のとおり使う。
- **参照実装のファイルは直していない**: 差し替えは「ビルドの一覧から外す」と「グルーを足す」だけ。パッチは T1 の `bnossl-openssl-3.5.patch` のみ。
- **1 プロセス 1 エンジン**: `TPMEngine` は生成時に `Mutex` の旗を立て、`deinit` で下ろす。2 つ目は `alreadyInUse`。
- **直列化**: 全ての呼び出しは `NSLock` の内側で行う（参照実装は大域状態で、`_plat__RunCommand` は setjmp を使う）。
- **`powerOn` の中身**: `_plat__Signal_PowerOn`、`_plat__SetNvAvail`、`_plat__Signal_Reset`（内部で `_TPM_Init`）。NV を有効にするのは、`_TPM_Init` が NV を読む前でないといけないため。
- **`init` の中身**: NV を有効にし、製造が要るなら `TPM_Manufacture(TRUE)`、最後に NV を閉じる。製造の前に NV が準備済みでないと `TPM_Manufacture` は失敗する（`TPM_Manufacture` の `_plat__GetNvReadyState` の検査）。
- **画像の読み込み**: 画像を NV に入れてから `init` の中で製造を飛ばす。大きさが違えば C 側（`SECANT_TPM_ERR_SIZE`）でも Swift 側（`stateSizeMismatch`）でも拒否する。
- **保存は atomic**: `TPMStateFile.save` は `Data.write(options: .atomic)`（一時ファイルに書いてから入れ替え）。読み込みは無ければ nil、サイズが違えば拒否。

## C API（secant_tpm.h）

| 関数 | 返り値 |
| :--- | :--- |
| `int secant_tpm_init(const uint8_t *nv, size_t nvLen)` | 0 / ERR_SIZE(-1) / ERR_NV(-2) / ERR_MANUFACTURE(-3) |
| `int secant_tpm_power_on(void)` | 0 / ERR_NOT_READY(-4) |
| `int secant_tpm_power_off(void)` | 0 |
| `uint32_t secant_tpm_execute(uint8_t locality, cmd, cmdLen, rsp, rspCap)` | 応答の全長（電源が無い・4096 超えは 0） |
| `size_t secant_tpm_nv_size(void)` | 16384 |
| `int secant_tpm_nv_copy(uint8_t *out, size_t cap)` | 0 / -1（cap 不足） |
| `uint64_t secant_tpm_nv_generation(void)` | 確定で変わった回数 |

## Swift API

- `TPMEngine`（`public final class`、`@unchecked Sendable`）
  - `init(state: Data?) throws`、`static let nvImageSize`
  - `powerOn() throws`、`powerOff()`
  - `execute(_:locality:) -> [UInt8]`（応答は最大 4096）
  - `stateGeneration: UInt64`、`stateImage() -> Data`
- `TPMEngineError`: `alreadyInUse`、`stateSizeMismatch(expected:actual:)`、`initialisationFailed(code:)`、`powerOnFailed(code:)`
- `TPMStateFile`（`public struct`）: `init(url:)`、`load() throws -> Data?`、`save(_:) throws`

## テスト（11 件、全て通過）

suite `SecantTPM engine`（`.serialized`）:

1. `startupSucceedsOnFreshEngine`: 製造 → 電源投入 → Startup(CLEAR) が成功。
2. `getRandomReturnsRequestedBytesAndVaries`: GetRandom(16) が 16 バイト返し、2 回で違う。
3. `getCapabilityListsSHA256PCRBank`: GetCapability(PCRS) に SHA-256 のバンク（0x000B）がある。
4. `pcrExtendThenReadMatchesSHA256Chain`: PCR 16 に SHA-256 で extend し、PCR_Read の値が `SHA256(32 個の 0 ‖ digest)` と一致（CryptoKit で計算、値は埋め込まない）。
5. `nvDataSurvivesSaveAndLoad`: NV_DefineSpace・NV_Write → `stateImage` → 新しいエンジンに読ませる → Startup → NV_Read で同じデータ。
6. `stateGenerationRisesWhenNVChanges`: NV の定義で世代番号が増える。
7. `secondEngineIsRejectedWhileFirstIsAlive`: 同時に 2 つ目は `alreadyInUse`。
8. `wrongSizeImageIsRejected`: 10 バイトの画像は `stateSizeMismatch`。

suite `SecantTPM state file`:

9. `loadReturnsNilWhenFileIsMissing`
10. `saveThenLoadRoundTripsTheImage`（一時ディレクトリ）
11. `loadRejectsFileOfWrongSize`

NV の索引は `0x0100_0100`（オーナーの読み書き、空の認証）。命令は TPM_ST_NO_SESSIONS か、パスワードのセッション（空）付きの TPM_ST_SESSIONS。

## 検証の出力

```
$ vmm_research/tools/tpm/build-secant-tpm-core.sh
build-secant-tpm-core: .../Vendor/SecantTPMCore.xcframework
11M  Vendor/SecantTPMCore.xcframework
(再実行の sha256 は同一: 6f160516cc65bc3fe67b577f9adddb40f9dacb664ff2241c4167a74b96498b21)

$ swift build
Build complete!

$ swift test --filter SecantTPMTests
✔ Test run with 11 tests in 2 suites passed

$ swift test 2>&1 | tail -3
✔ Test run with 2053 tests in 217 suites passed after 14.353 seconds.
```

## 問題と解決

1. **グルーの `assert` が未宣言**: `<assert.h>` を足した。
2. **アーカイブが毎回違う**: `ar` の時刻が入るため、`ZERO_AR_DATE=1` を付けた。2 回連続で同じ sha256 になる。
3. **`TPM_Manufacture` は NV の準備が要る**: `_plat__NVEnable` のあとに呼ぶ（T1 の harness と同じ順）。

## 未検証 / T3 への引き継ぎ

- **arm64 だけ**: x86_64 のスライスは作っていない。Intel の Mac では SwiftPM が解決できない。
- **`SIMULATION=YES` のまま**: 参照の既定値。`_plat__SetTpmFirmwareHash` などの試験用の関数が入っている。製品用の定義は T3・T4 で決める。
- **未検証の経路**: 失敗モード（`_plat__Fail`）、`TPM_TearDown` と再製造、ACT、SM2・SM3・SM4、Startup(STATE)、PP。
- **保存の耐久性**: `.atomic` は一時ファイルの書き込みと入れ替えまで。`fsync` は呼んでいない。電源断に備えるなら T6 で検討する。
- **乱数**: `arc4random_buf` を使う。参照実装のデバッグ用 RNG（`USE_DEBUG_RNG`）は使わない。
- **大域状態**: 1 プロセス 1 エンジン。VM を増やすなら補助プロセス（Secant の方針どおり）。
- **ファームウェア側**: CRB の MMIO・ACPI の TPM2 表・DTB のノードは T3。この段階では TPM を外から見る経路は無い。
- **TPM の状態の扱い**: `init(state:)` の画像は、呼び出し側が正しい版かを保証する仕組みを持たない（ヘッダーや版の検査は無い）。T6 の VM との束ね方で決める。
