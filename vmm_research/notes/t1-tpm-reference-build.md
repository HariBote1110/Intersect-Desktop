# T1: ms-tpm-20-ref v1.83r1 を macOS arm64 でライブラリにし、ホストで Startup・GetRandom・GetCapability を通す

## 目的 / 仮説

- 目的: 公式の参照実装（TCG TPM 2.0 Library 1.83、ms-tpm-20-ref タグ v1.83r1、commit ee21db0）を、macOS arm64 で静的ライブラリとして作れるかを確かめる。ホスト上の小さな C の harness から、製造・電源投入・命令の実行が通ることを示す。
- 仮説: 公式のビルドは macOS に対応していないが、CMake の一覧と autotools の定義（`configure.ac`、`tpm_support.cmake`）から必要なソースと定義を集めれば、OpenSSL 3.5.7（edk2 同梱）を使って、ソースを変えずに静的ライブラリができる。
- 反証の条件: 参照実装のソースを変えずに、製造後の `TPM2_Startup(CLEAR)`・`TPM2_GetRandom(16)`・`TPM2_GetCapability(TPM_CAP_PCRS)` が `TPM_RC_SUCCESS` を返さない場合。

## 環境

| 項目 | 値 |
| :--- | :--- |
| ホスト | Apple silicon（arm64）、macOS 26.6.2（BuildVersion 25G83）、Darwin 25.6.0 |
| コンパイラ | Apple clang 21.0.0（clang-2100.1.1.101）、ターゲット `arm64-apple-darwin25.6.0` |
| ツール | make（/usr/bin/make）、perl（/opt/homebrew/bin/perl）。cmake（/opt/homebrew/bin/cmake）は存在するが使っていない（後述） |
| TPM | ms-tpm-20-ref v1.83r1（commit ee21db0）。`vmm_research/external/ms-tpm-20-ref-v1.83r1` は読み取り専用で、一切書いていない |
| 暗号 | OpenSSL 3.5.7（`vmm_research/external/edk2-stable202608/CryptoPkg/Library/OpensslLib/openssl`、読み取り専用。`cp -c -R` で作業用に複製） |
| 追加の取得 | なし（Homebrew の導入も、ダウンロードもしていない） |

## 手順

スクリプトは `vmm_research/tools/tpm/` にある。引数は取らず、パスは自分の場所から解決する。

```
vmm_research/tools/tpm/build-openssl.sh   # libcrypto.a を作る（約 40 秒）
vmm_research/tools/tpm/build-tpm.sh       # libsecanttpm.a と include/ を作る
vmm_research/tools/tpm/run-harness.sh     # harness をビルドし、空の NVChip で実行する
```

1. `build-openssl.sh`: `cp -c -R` で edk2 の OpenSSL を `external/openssl-3.5.7-build/src` に複製し、`./Configure darwin64-arm64-cc no-shared no-tests no-apps --prefix=<src>/install`、`make -j`、`make install_sw` を実行する。
2. `build-tpm.sh`:
   - 対象ソースは、参照実装の CMake の一覧から取る。core は `tpm/src/CMakeLists.txt` の `full_generate_tpm_sources`（core 203 件）。BigNum は `tpm/cryptolibs/TpmBigNum` の 6 件、Ossl は `BnToOsslMath.c` と `TpmToOsslSupport.c` の 2 件、Platform は `Platform/src/*.c` の 15 件。合計 226 件。
   - 既知の問題の回避として、`tools/tpm/bnossl-openssl-3.5.patch` を `external/tpm-build/overlay/Ossl/BnToOsslMath.h` に当て、overlay を `-I` の先頭に置く（後述「問題と解決」）。
   - 各ソースを `clang -std=gnu11 -O2 -g -Wall -Werror -Wformat-security -fstack-protector-all -fPIC -fno-common -Wno-error=deprecated-declarations -DHASH_LIB=Ossl -DSYM_LIB=Ossl -DMATH_LIB=TpmBigNum -DBN_MATH_LIB=Ossl` でコンパイルし、`ar rcs` と `ranlib` で `external/tpm-build/libsecanttpm.a` にまとめる。
   - 消費者用の `external/tpm-build/include/` に、`TpmConfiguration/`（`TpmBuildSwitches.h` などの 7 件）、`public/`、`platform_interface/`、`Platform/`（`prototypes/` を含む）を複製する。
3. `run-harness.sh`: `external/tpm-build/run/` を空にしてから、`harness.c` を `-I external/tpm-build/include` でビルドし、`libsecanttpm.a` と `libcrypto.a` をリンクして、その場所で実行する。NV はカレントディレクトリの `NVChip` に書かれるので、実行場所を分けている。

### 構成の要点（参照実装のどこから取ったか）

- 定義（`tpm_support.cmake:100-104`）: `HASH_LIB=Ossl`、`SYM_LIB=Ossl`、`MATH_LIB=TpmBigNum`、`BN_MATH_LIB=Ossl`。
- `TpmConfiguration/TpmConfiguration/TpmBuildSwitches.h`: `SIMULATION=YES`（:52）、`RUNTIME_SIZE_CHECKS=YES`（:126）。
- `TpmProfile_Common.h:160`: `ACT_SUPPORT=YES`。`TpmProfile_Misc.h:32`: `NV_MEMORY_SIZE=16384`。
- `Platform/include/PlatformData.h:57-66`: `VTPM=YES`、`FILE_BACKED_NV` は既定で `VTPM`。さらに `PlatformData.h:68-71` の `SIMULATION` 分岐で `FILE_BACKED_NV` を YES に固定する。
- 公式 CMake は Linux で Ossl を扱えない（`tpm/cryptolibs/Ossl/CMakeLists.txt`: `CMake not supported on Linux yet.`）。`Makefile.am` は `src.mk` を読むが、リポジトリに `src.mk` が無い。このため、ソース一覧は CMake の一覧から取り、フラグは `configure.ac` に合わせた。
- 公式の `docs/BuildSystems/Build.OsX.md` は `-fno-common` を勧めている。`-fno-common` は手順に入れた。

## 結果

### ライブラリ

| 項目 | 値 |
| :--- | :--- |
| `libsecanttpm.a`（archive） | 3,308,272 バイト（3.2 MiB）、226 個のオブジェクト |
| セクション合計（size） | text 305,914 + data 55,911 + bss 0 = 361,825 バイト |
| `libcrypto.a`（OpenSSL 3.5.7、no-shared） | 8,661,272 バイト |
| `harness`（リンク済み、libcrypto を含む） | 4,978,904 バイト |
| コンパイル警告 | OpenSSL 3.x の非推奨 API（AES_*、SHA*_、Camellia_*、EC_POINT_*_GFp）の `-Wdeprecated-declarations` だけ。`-Wno-error` で通した。TPM 側のコードの警告は無い |
| SM2/SM3/SM4 | 無効化していない。コンパイルは通った |

### harness の出力（`run-harness.sh`、exit 0）

```
_plat__NVEnable -> 0
Size of OBJECT = 2104
Size of components in TPMT_SENSITIVE = 1384
    TPMI_ALG_PUBLIC                 2
    TPM2B_AUTH                      50
    TPM2B_DIGEST                    50
    TPMU_SENSITIVE_COMPOSITE        1282
TPM_Manufacture(FIRST_TIME) -> 0 (MANUF_OK)
power on + reset (_TPM_Init) done
Startup(CLEAR)     rsp   10 bytes  rc=0x000 TPM_RC_SUCCESS
GetRandom(16)      rsp   28 bytes  rc=0x000 TPM_RC_SUCCESS
  random bytes (16): 7f781fdd30115ee8e7c31c97c33428f3
GetCapability(PCRS) rsp   37 bytes  rc=0x000 TPM_RC_SUCCESS
  PCR banks: 3
  bank 0: SHA1   (0x0004) bitmap 3 bytes, PCRs:
  bank 1: SHA256 (0x000B) bitmap 3 bytes, PCRs: 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23
  bank 2: SHA384 (0x000C) bitmap 3 bytes, PCRs: 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23
RESULT: all commands returned TPM_RC_SUCCESS (0x000)
-rw-r--r--  ...  16384  .../external/tpm-build/run/NVChip
```

- `Size of OBJECT` などの行は、コア（`tpm/src/support/TpmSizeChecks.c:80`、`RUNTIME_SIZE_CHECKS=YES`）が起動時に標準出力へ出すもの。
- 2 回目の実行（`run/` の `NVChip` を消さずに `../harness` を実行）でも、`NV image already manufactured; reusing NVChip` と出て、3 命令とも成功した。NV の状態はプロセスをまたいで残る。
- 乱数の 16 バイトは毎回違う（上の値は一回の実行の例）。SHA-512 のバンクは出ない（この構成では無効）。

### プラットフォーム関数（embedder が呼ぶ・提供する関数）

ファイルパスは `external/ms-tpm-20-ref-v1.83r1/TPMCmd/` からの相対パス。

| 関数 | 役割 | 場所 |
| :--- | :--- | :--- |
| `_plat__NVEnable(platParam, size)` | NV を開く（`NVChip` が無ければ作り、初回を示す） | `Platform/src/NVMem.c:121` |
| `_plat__NVNeedsManufacture()` | NV を製造する必要があるか | `Platform/src/NVMem.c:377` |
| `_plat__NVDisable(param, size)` | NV ファイルを閉じる（非 0 なら削除） | `Platform/src/NVMem.c:177` |
| `_plat__NvMemoryRead / Write / Clear / Move` | NV の RAM 複製への読み書き | `Platform/src/NVMem.c:234 / 281 / 298 / 316` |
| `_plat__NvGetChangedStatus` | 値が変わったか調べ、変わった時だけ書く | `Platform/src/NVMem.c:255` |
| `_plat__NvCommit()` | RAM の NV 全体（16384 B）をファイルに書く | `Platform/src/NVMem.c:337`（中身は `NvFileCommit` `:48`） |
| `_plat__GetNvReadyState()` | NV の準備状態 | `Platform/src/NVMem.c:217` |
| `_plat__SetNvAvail()` / `_plat__ClearNvAvail()` | NV の有効・無効（試験用） | `Platform/src/NVMem.c:359 / 368` |
| `_plat__Signal_PowerOn()` | 電源投入（時計の基準を取り直し、電源断フラグを立てる） | `Platform/src/PowerPlat.c:9` |
| `_plat__Signal_Reset()` | リセット。内部で `_TPM_Init()` を呼ぶ | `Platform/src/PowerPlat.c:41`（呼び出し `:49`） |
| `_plat__Signal_PowerOff()` | 電源断（NV を閉じる） | `Platform/src/PowerPlat.c:59` |
| `_plat__WasPowerLost()` | 電源断があったか（読むと消える） | `Platform/src/PowerPlat.c:32` |
| `_plat__LocalitySet(loc)` | 命令の locality を設定（命令ごとに呼ぶ） | `Platform/src/LocalityPlat.c:17` |
| `_plat__RunCommand(reqSize, req, &rspSize, &rsp)` | 命令の実行（`setjmp` で失敗を受け、`ExecuteCommand` を呼ぶ） | `Platform/src/RunCommand.c:46`（`ExecuteCommand` は `tpm/src/main/ExecCommand.c:53`） |
| `_plat__Fail()` | 致命的な失敗の出口 | `Platform/src/RunCommand.c:59` |
| `_plat__TimerReset()` / `_plat__TimerRead()` | 時計（TPM の時間の元） | `Platform/src/Clock.c:41 / 105` |
| `_plat__RealTime()` | ミリ秒の実時間（乱数の種にも使う） | `Platform/src/Clock.c:71` |
| `_plat__GetEntropy(buf, n)` | 乱数の元（**本番には使えない**、後述） | `Platform/src/Entropy.c:58` |
| `_plat__SetCancel()` / `_plat__ClearCancel()` / `_plat__IsCanceled()` | 命令の取り消し | `Platform/src/Cancel.c:24 / 32 / 15` |
| `_plat__PhysicalPresenceAsserted()` ほか | 物理存在（PP） | `Platform/src/PPPlat.c:15, 24, 32` |
| `_plat__GetUnique()` ほか | 製造時の固有値・ベンダー情報 | `Platform/src/Unique.c:29`、`Platform/src/VendorInfo.c:32-146` |
| `_plat__ACT_*`（`ACT_SUPPORT=YES` のため含まれる） | ACT（タイマーの仕組み） | `Platform/src/PlatformACT.c:113-263` |
| `TPM_Manufacture(firstTime)` | 製造（NV を初期化する。戻り値 0 が成功） | `tpm/src/support/Manufacture.c:24` |
| `TPM_TearDown()` | 再製造の前の後始末 | `tpm/src/support/Manufacture.c:132` |
| `_TPM_Init()` | 電源投入・リセットの後の初期化（`NvPowerOn`、`CryptInit`、クロックの起動） | `tpm/src/events/_TPM_Init.c:6` |
| `ExecuteCommand(...)` | 命令の本体（`_plat__RunCommand` から呼ばれる） | `tpm/src/main/ExecCommand.c:53` |

時計と乱数の入手先:

- 時計: `Clock.c:82-88`（`_MSC_VER` 以外）で `clock_gettime(CLOCK_MONOTONIC, ...)` を使う。macOS でもそのまま動いた。`HARDWARE_CLOCK` の分岐は `Clock.c:107`。
- 乱数: `Entropy.c:58` の `_plat__GetEntropy` は `rand()` を使う。種は `srand((unsigned)_plat__RealTime() ^ getpid())`（`Entropy.c:84`）。**予測可能で、暗号用の乱数ではない。**

### 起動の順序（harness、Simulator の `TPMCmds.c:235-265` と `TPMCmdp.c:17-35` に合わせた）

1. `_plat__NVEnable(NULL, 0)`
2. `_plat__NVNeedsManufacture()` が真なら `TPM_Manufacture(MANUF_FIRST_TIME)`（戻り値 `MANUF_OK`=0）
3. `_plat__NVDisable(NULL, 0)`（ファイルを閉じ、中身は残す）
4. `_plat__Signal_PowerOn()` → `_plat__Signal_Reset()`（内部で `_TPM_Init`）
5. 命令ごとに `_plat__LocalitySet(0)` → `_plat__RunCommand(...)`

命令の組み立ては、TPM_ST_NO_SESSIONS（0x8001）のヘッダー（tag 2、size 4、commandCode 4、すべてビッグエンディアン）:

- Startup(CLEAR): 12 バイト（cc 0x144、startupType 0x0000）
- GetRandom(16): 12 バイト（cc 0x17B、bytesRequested 16）
- GetCapability(PCRS): 22 バイト（cc 0x17A、capability 5（TPM_CAP_PCRS）、property 0、propertyCount 1）

## 結論

- **採用（仮説どおり）**: 参照実装のソースを変えずに（overlay で 1 件の検査だけ緩めて）、macOS arm64 で静的ライブラリにでき、ホストで製造・電源投入・Startup・GetRandom・GetCapability が `TPM_RC_SUCCESS` で通った。NV は `NVChip`（16384 B）に残り、2 回目の起動でも再利用された。
- **棄却された仮説**: なし。ただし「公式 CMake で作れる」という前提は棄却（Linux の Ossl は未対応）。ソース一覧と定義は CMake と autotools の定義から取った。
- ライブラリの構成は、暗号 Ossl（hash・sym・bignum）と TpmBigNum（math）で、SIMULATION を含む参照の既定値のまま。

## 問題と解決

1. **`BnToOsslMath.h` が「Untested OpenSSL version」で止まった**: OpenSSL の `>= 3.1.0` を弾く検査（`tpm/cryptolibs/Ossl/include/Ossl/BnToOsslMath.h:20-23`）。`struct bignum_st` の定義を 3.0 まで確かめたもので、3.1 以降は未検証という意味。edk2 の OpenSSL 3.5.7 の `crypto/bn/bn_local.h:240-251` を見ると、フィールド（`d`、`top`、`dmax`、`neg`、`flags`）と順序は参照の定義と同じ。そこで検査の閾値を 3.6（`0x30600000L`）に上げるパッチを `tools/tpm/bnossl-openssl-3.5.patch` に作り、`build-tpm.sh` が `external/tpm-build/overlay/Ossl/BnToOsslMath.h` に当てて、その overlay を `-I` の先頭に置いた。参照ツリーのファイルは書いていない。**3.6 以降に上げるときは、この構造体を必ず確かめ直すこと。**
2. **OpenSSL 3.x の非推奨 API の警告**: AES、SHA、Camellia、EC_POINT の旧 API。`configure.ac` の `-Wno-error=deprecated-declarations` と同じ扱いにした。ソースは変えていない。
3. **harness の定数名の衝突**: `ALG_SHA1` などは参照の `TpmProfile_Common.h:118-122` の機能スイッチ（`ALG_YES` / `ALG_NO`）と同名だった。harness 側を `H_ALG_SHA*` に改名した。
4. **公式 CMake の Linux 非対応と `src.mk` の欠落**: 上記「構成の要点」のとおり、ソース一覧は CMake の一覧から取った。
5. **Platform の CMake は `WIN32` と `_LIB` を定義する**（`Platform/CMakeLists.txt`）。これは MSVC 向けなので、ビルドでは定義していない。Platform のソースに `WIN32` の分岐は無い。

## 次の一手 / 未検証事項

T2（Swift から呼べる SecantTPM）に向けて、次が必要。

1. **NV の保存先**: `NVMem.c:22` の `s_NvFilePath` は `"NVChip"` 固定で、カレントディレクトリに書く。バンドルの `secant/tpm-state.bin` に変えるには、パスを設定できるようにする必要がある（chdir は不可。プロセス内に複数の TPM を置けないなら影響は少ない）。パッチで対応するか、Platform 側を置き換える。
2. **NV の書き込みは原子的でない**: `NvFileCommit`（`NVMem.c:48`）は `fseek(0)` から全体を書く。T2 では一時ファイルに書いてから `rename` で入れ替える。`_plat__NvCommit`（`NVMem.c:337`）の中でやるか、ラッパーで包む。
3. **乱数を置き換える**: `_plat__GetEntropy`（`Entropy.c:58`）は `rand()` で、暗号用に使えない。`getentropy` か `arc4random_buf` に差し替える（Platform 側の差し替え）。
4. **大域状態**: TPM の状態は大域変数にあり、1 プロセスに 1 インスタンスしか置けない（複数の VM を同時に動かすには、プロセスを分けるか、状態の退避が必要）。T2 で方針を決める。
5. **命令の並行実行**: `_plat__RunCommand` は `setjmp` を使うので、同じ TPM に対して同時に呼ばない（直列化する）。
6. **`SIMULATION=YES` の扱い**: 参照の既定値のまま（`_plat__SetTpmFirmwareHash` などシミュレーション用の関数が入る）。製品向けの構成にするかは T3 までに決める。`Size of OBJECT` などの起動時の出力は、`RUNTIME_SIZE_CHECKS` を切れば止まる。
7. **未検証**: `ACT` の動作、`_plat__Fail` の経路（失敗モード）、`TPM_TearDown` と再製造、ビッグエンディアンの扱い（arm64 は little endian のまま使った）、SM2/SM3/SM4 の動作。
8. **cmake について**: `/opt/homebrew/bin/cmake` は存在するが、公式の CMake は Linux の Ossl に対応していないため使わなかった。
