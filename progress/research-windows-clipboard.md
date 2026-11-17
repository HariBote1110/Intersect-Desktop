# 調査: Windows ゲストのクリップボード共有（テキスト、双方向）

2026-11-17。GLM 5.3（Logfare）の調査報告を元に Claude がまとめた。UNVERIFIED は一次資料で確かめていないもの。

## Decision（案）

- **Phase A（QEMU）**: `qemu-backend.md` の構成のまま。`-chardev qemu-vdagent,clipboard=on` + `virtio-serial-pci` + `virtserialport,name=com.redhat.spice.0`、表示は `-display cocoa`
  - Homebrew の QEMU で、ホスト側のコードを書かずに macOS のペーストボードと繋がる経路は Cocoa の画面だけ（`ui/cocoa.m` がクリップボードの相手として登録し、NSPasteboard を見張る）
  - **`-display none` ではクリップボードは動かない**（ホスト側の相手がいない）。QMP からクリップボードに関わる手段も無い
- **その先（QEMU で自前の画面にしたとき、と自作 VMM）**: SPICE エージェントのプロトコル（VD_AGENT）の**ホスト側をアプリに 1 度だけ実装**する。デバイスは virtio-serial（virtio console、デバイス ID 3）のポート `com.redhat.spice.0`。QEMU ではこのポートを socket の chardev に繋いでアプリが読み書きし、自作 VMM では virtio-console を実装する。ゲスト側（Windows の spice-vdagent、Linux の spice-vdagent）は変えずに済む
- 独自のエージェントは作らない（PLAN §3）

## VD_AGENT の最小のメッセージ（テキストのみ）

すべてリトルエンディアン、詰めて並べる。

- 枠: `VDIChunkHeader { u32 port; u32 size }`。port はメッセージの**宛先側**を表し、クライアント（＝ホストのアプリ）とエージェントの間のやりとりは行きも帰りも `VDP_CLIENT_PORT`（1）。`VDP_SERVER_PORT`（2）は SPICE サーバ宛て（調査報告の「ゲスト→ホストは port 2」は誤りと判断。実装時に QEMU の ui/vdagent.c の挙動で確かめる）の中に `VDAgentMessage { u32 protocol = 1; u32 type; u64 opaque = 0; u32 size; data }`。1 チャンクのデータは 1024 バイト以下に分ける（QEMU と同じ）。受け取る側は組み立て直す（上限は 1 MiB 程度）
- `ANNOUNCE_CAPABILITIES`（6）: `{ u32 request; u32 caps[] }`。ポートが開いたらホストが request = 1 で送り、request = 1 を受けたら request = 0 で返す。ホストが名乗るのは `CLIPBOARD_BY_DEMAND`（bit 5）だけ（必要なら `MAX_CLIPBOARD` bit 10）。`CLIPBOARD`（bit 3、古い押し付け型）と `CLIPBOARD_SELECTION`（bit 6）は名乗らない
- `CLIPBOARD_GRAB`（7）: `u32 types[]`（テキストは `UTF8_TEXT` = 1）。コピーした側が所有を宣言する（中身は送らない）
- `CLIPBOARD_REQUEST`（8）: `{ u32 type }`。貼り付ける側が所有者に中身を求める
- `CLIPBOARD`（4）: `{ u32 type; data }`。所有者の答え（UTF-8）
- `CLIPBOARD_RELEASE`（9）: 中身なし。所有の放棄
- 任意: `MAX_CLIPBOARD`（11）`{ i32 max }`

## Alternatives considered

- qemu-ga: クリップボードの命令が無い。Homebrew の QEMU は `--disable-guest-agent` でそもそも入っていない
- SPICE サーバ + アプリを SPICE クライアントに: Homebrew の QEMU に spice-server が入っていない
- VNC の QEMU 独自の拡張クリップボード: 自作 VMM に持っていけない
- D-Bus 画面（`org.qemu.Display1.Clipboard`）: 外部の UI 向けに設計されているが、Homebrew 版に入っているか UNVERIFIED。Swift から D-Bus を扱うのも重い

## Constraints / Gotchas

- Windows 側は vdservice（サービス）+ vdagent.exe（ユーザーのセッション）。virtio-serial のドライバ（vioserial、ARM64 版あり）とポート名 `com.redhat.spice.0` だけが要る。QXL は要らない
- **公式の spice-vdagent（0.10.0）は x64 と x86 だけで ARM64 版が無い**。ARM64 版は UTM のゲストツールにある（署名は UNVERIFIED）。x64 版を ARM64 の Windows の x64 エミュレーションで動かせるかは UNVERIFIED
- ログオン前はホストからの貼り付けは効かない（クリップボードの見張りがユーザーのセッションで動くため）
- 実機で確かめること: `qemu-system-aarch64 -display help` に dbus があるか、UTM の ARM64 版エージェントの署名（`Get-AuthenticodeSignature`）
