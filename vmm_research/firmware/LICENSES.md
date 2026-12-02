# SECANT_EFI.fd のライセンス

`SECANT_EFI.fd` は edk2-stable202608（ArmVirtQemu, AArch64, RELEASE, CLANGDWARF）を
`tools/firmware/build-edk2.sh` でビルドしたイメージである。ビルドの記録は `BUILD-INFO.txt`。

## イメージに入っているもの

| 部品 | 版・出所 | ライセンス | 本文 |
| --- | --- | --- | --- |
| edk2（MdePkg、MdeModulePkg、OvmfPkg、ArmPkg、ArmVirtPkg など） | edk2-stable202608 | BSD-2-Clause-Patent | `licenses/edk2-License.txt` |
| OpenSSL（CryptoPkg の BaseCryptLib 経由。Secure Boot の署名確認） | submodule 8cf17aa | Apache License 2.0 | `licenses/openssl-LICENSE.txt` |
| libfdt（MdePkg の BaseFdtLib。FdtClientDxe が使う） | submodule cfff805 | BSD-2-Clause（libfdt は GPL-2.0 の選択も可能。ここでは BSD-2-Clause を選ぶ） | `licenses/libfdt-BSD-2-Clause.txt` |
| TPM 2.0（TcgTpmPkg。TPM2_ENABLE=TRUE でビルドするため、イメージに入るものとして扱う） | edk2-stable202608 の TcgTpmPkg、TPM ライブラリ（submodule bc29a21） | edk2 の部分は BSD-2-Clause-Patent。TPM 参照実装（ms-tpm-20-ref v1.83r1、commit ee21db0a）は BSD-2-Clause | `licenses/edk2-License.txt`、`licenses/ms-tpm-20-ref-LICENSE.txt` |

## イメージに入っていないもの（ビルドの対象だが、リンクされていない）

- Brotli（MdeModulePkg/Library/BrotliCustomDecompressLib）: 圧縮の展開は edk2 の既定の LZMA／Tiano を使い、Brotli は入らない。
- oniguruma（MdeModulePkg/Universal/RegularExpressionDxe）: モジュールは無い。
- jansson、libspdm、mbedtls: イメージには入らない（BUILD-INFO.txt の submodule 一覧にあるが、リンクされていない）。
- cmocka、googletest、subhook（UnitTestFrameworkPkg）: テスト用。入らない。

TPM2_ENABLE=TRUE は `BUILD-INFO.txt` の build 行と `build-edk2.sh` の両方に書かれているため、TPM の部品はイメージに入るものとして扱う。イメージ内のモジュールは edk2 のマップファイルでは確認していない（未確認）。

`BUILD-INFO.txt` の build 行のとおり、ビルドのフラグに変更を加えたら、このファイルも見直すこと。

これらの本文は Intersect Desktop の `Packaging/Licenses/`（アプリ内の「Licences」画面と `Contents/Resources/Licenses`）にも入る。
