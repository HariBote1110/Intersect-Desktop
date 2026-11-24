# SECANT_EFI.fd のライセンス

`SECANT_EFI.fd` は edk2-stable202608（ArmVirtQemu, AArch64, RELEASE, CLANGDWARF）を
`tools/firmware/build-edk2.sh` でビルドしたイメージである。ビルドの記録は `BUILD-INFO.txt`。

## イメージに入っているもの

| 部品 | 版・出所 | ライセンス | 本文 |
| --- | --- | --- | --- |
| edk2（MdePkg、MdeModulePkg、OvmfPkg、ArmPkg、ArmVirtPkg など） | edk2-stable202608 | BSD-2-Clause-Patent | `licenses/edk2-License.txt` |
| OpenSSL（CryptoPkg の BaseCryptLib 経由。Secure Boot の署名確認） | submodule 8cf17aa | Apache License 2.0 | `licenses/openssl-LICENSE.txt` |
| libfdt（MdePkg の BaseFdtLib。FdtClientDxe が使う） | submodule cfff805 | BSD-2-Clause（libfdt は GPL-2.0 の選択も可能。ここでは BSD-2-Clause を選ぶ） | `licenses/libfdt-BSD-2-Clause.txt` |

## イメージに入っていないもの（ビルドの対象だが、リンクされていない）

- Brotli（MdeModulePkg/Library/BrotliCustomDecompressLib）: 圧縮の展開は edk2 の既定の LZMA／Tiano を使い、Brotli は入らない。
- oniguruma（MdeModulePkg/Universal/RegularExpressionDxe）: モジュールは無い。
- jansson、libspdm、mbedtls、TPM（TcgTpmPkg）: TPM2_ENABLE=FALSE のため入らない。
- cmocka、googletest、subhook（UnitTestFrameworkPkg）: テスト用。入らない。

`BUILD-INFO.txt` の build 行のとおり、ビルドのフラグに変更を加えたら、このファイルも見直すこと。
