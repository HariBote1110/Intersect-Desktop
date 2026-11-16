# 調査: QEMU で Windows 11 ARM を動かす構成（GLM 5.3、2026-11-17）

以下は GLM 5.3 による調査レポートの原文（英語）。要点:

- `-machine virt,gic-version=3 -accel hvf -cpu host`。Homebrew の QEMU 11.1.3 は macOS 15 以降が必要
- ファームウェアは Homebrew 同梱の `edk2-aarch64-code.fd`（Secure Boot 非対応）。Setup では `BypassSecureBootCheck` だけ必要、TPM は swtpm で満たせる
- システムディスクは NVMe（ドライバ不要）、インストール用 ISO と virtio-win ISO は xhci 上の usb-storage
- 表示はインストール中 `ramfb`、viogpudo 導入後 `virtio-gpu-pci`
- クリップボードは `-display cocoa` + `qemu-vdagent`（実機未検証）。Homebrew の QEMU には SPICE サーバが無い
- 共有フォルダ: macOS 上の QEMU では virtio-fs（vhost-user）が使えない。現実的なのは SMB
- ディスクは raw（APFS クローンのスナップショットとそのまま両立）
- 未解決: M4/M5 での起動停止の報告（UTM #7850）、ARM64 版 qemu-ga が無い

---

All research is complete. Here is the verified recipe.

---

# QEMU (qemu-system-aarch64) recipe for Windows 11 ARM64 on Apple Silicon, for Intersect Desktop

Scope note: "mainline QEMU" = Homebrew `qemu` 11.1.3 formula (macOS 15+ bottles). "UTM fork" = utmapp/qemu, which adds devices mainline does not have — these are called out explicitly because they change the command line. UTM source line numbers are from `main` fetched 2026-11-17.

---

## 1. Machine and acceleration

**Arguments**

```
-machine virt,gic-version=3
-accel hvf
-cpu host
-smp 4
-m 8192
```

| Argument | Reason (one line) |
|---|---|
| `-machine virt` | The only supported board for AArch64 Windows-class guests; "the recommended board type if you simply want to run a guest" (QEMU virt docs). |
| `gic-version=3` | GICv2 caps the machine at 8 CPUs; UTM appends `gic-version=3` for **all** aarch64 VMs with the comment "required for > 8 CPUs, improves performance regardless". |
| `highmem` (leave default = on) | Default `on` for 64-bit CPUs; RAM above the 32-bit hole needs it. UTM only forces `highmem=off` on macOS < 12.4 (M1 Max kernel panic), and comments "default highmem value is fine here" on 12.4+. Not needed for 8 GiB but harmless. |
| `virtualization=on` **not** needed | UTM adds it only for TCG ("required to boot Windows ARM on TCG"); with HVF it is not passed. |
| `-accel hvf` | Hypervisor.framework gives near-native same-arch virtualization. Note: Homebrew **disables HVF on arm64 macOS ≤ Sonoma** ("The arm64 HVF backend needs the macOS 15 SDK for its EL2 sysregs and vGIC"), so this recipe requires macOS 15+ when using the Homebrew build. |
| `-cpu host` | UTM passes `-cpu host` whenever the hypervisor is enabled on ARM64 hosts (`cpuArguments`). Passing a TCG-style model under HVF can even assert: `-cpu cortex-a57 -accel hvf` aborts in `hvf_arch_init_vcpu` on QEMU 11.1.3 (UTM #7850, Nov 2026 comment). |

**HVF memory/IPA limits (the 36-bit caveat).** Apple Silicon HVF exposes a 36-bit IPA space by default; because RAM on `virt` starts at 1 GiB, this caps guest RAM at ~63–64 GiB. The old failure mode was an opaque `HV_BAD_ARGUMENT` (QEMU issue 797 was reported with `highmem=off` + 4 GiB, i.e. the 6.2.0-era boot bug). Since QEMU 9.2 (Danny Canter/Apple, merged Aug 2024), QEMU requests a 40-bit IPA on macOS 15+ where the host supports it, enabling > 63 GiB VMs, and otherwise fails with the clear message `"-accel hvf: Addressing limited to 36 bits, but memory exceeds it by N bytes"`. **For 8192 MiB this is a non-issue**; just don't try > 63 GiB on hosts without 40-bit IPA. QEMU 10.0+ also has an `ipa-granule-size` accel property (UTM passes `ipa-granule-size=0x1000` only when Vulkan/Venus is enabled); do not pass it — one UTM report (#7843, iPadOS) suggests explicit IPA-size configuration is a source of `HV_UNSUPPORTED` aborts on older kernels.

**What UTM actually passes (source + lines).** `Configuration/UTMQemuConfiguration+Arguments.swift`, `main`:

- `machineArguments` (lines 607–637): emits `-machine <target>,<machineProperties>` then `-accel hvf[,tso=on][,ipa-granule-size=0x1000]` when the hypervisor is used. Key snippet:
  ```swift
  f("-machine")
  system.target
  f(machineProperties)
  if isHypervisorUsed {
      f("-accel")
      "hvf"
  ```
- `machineProperties` (lines 639–682), `virt` branch (lines 657–672):
  ```swift
  if target == "virt" || target.hasPrefix("virt-") && !architecture.hasPrefix("riscv") {
      if #available(macOS 12.4, iOS 15.5, *, *) {
          // default highmem value is fine here
      } else { ... "highmem", value: "off" }
      // required to boot Windows ARM on TCG
      if system.architecture == .aarch64 && !isHypervisorUsed {
          properties = properties.appendingDefaultPropertyName("virtualization", value: "on")
      }
      // required for > 8 CPUs, improves performance regardless
      if system.architecture == .aarch64 {
          properties = properties.appendingDefaultPropertyName("gic-version", value: "3")
      }
  }
  ```
- `cpuArguments` (lines 468–486): on ARM64 hosts with hypervisor: `f("-cpu"); f("host")` (the `#else` of the x86_64 Intel-CPU branch). SMP is `cpus=,sockets=1,cores=,threads=` (lines 510–516).
- A real UTM 5.0.5 Windows 11 ARM64 launch is preserved verbatim in issue #7850: `-cpu host -smp cpus=6,sockets=1,cores=6,threads=1 -machine virt,gic-version=3 -accel hvf` — confirming exactly this shape in production.

Sources: [QEMU virt docs](https://www.qemu.org/docs/master/system/arm/virt.html) · [UTM UTMQemuConfiguration+Arguments.swift](https://github.com/utmapp/UTM/blob/main/Configuration/UTMQemuConfiguration%2BArguments.swift) · [HVF 40-bit IPA patch (patchew)](https://patchew.org/QEMU/20240828111552.93482-1-danny._5Fcanter@apple.com/) · [QEMU issue 797](https://gitlab.com/qemu-project/qemu/-/issues/797) · [UTM #7843](https://github.com/utmapp/UTM/issues/7843) · [UTM #7850](https://github.com/utmapp/UTM/issues/7850) · [Homebrew qemu formula](https://github.com/Homebrew/homebrew-core/blob/master/Formula/q/qemu.rb)

---

## 2. Firmware (UEFI)

**Arguments**

```
-drive if=pflash,format=raw,readonly=on,unit=0,file=/opt/homebrew/share/qemu/edk2-aarch64-code.fd
-drive if=pflash,format=raw,unit=1,file=<bundle>/efi_vars.fd
```

| Piece | Reason (one line) |
|---|---|
| `edk2-aarch64-code.fd` (Homebrew) | QEMU ships a combined edk2 AArch64 firmware, installed to the data dir; the QEMU descriptor `60-edk2-aarch64.json` maps it to `virt-*` machines with `nvram-template: edk2-aarch64-vars.fd`. Homebrew puts it at `/opt/homebrew/share/qemu/edk2-aarch64-code.fd` (mentioned verbatim in the Vogtinator gist macOS tips). |
| Vars file = a **per-VM copy** of `edk2-aarch64-vars.fd` | UEFI variables (boot entries, resolution) persist only with a writable unit=1 pflash; using `-bios` instead loses settings every boot (confirmed by the gist author's follow-up: "If you use a writable pflash with separate variable storage instead of plain -bios, the settings change will be persistent"). UTM does exactly this copy-on-create (`saveData` copies `edk2-arm-vars.fd` template → `efi_vars.fd`, chmod 644) and passes `-drive if=pflash,unit=1,file.filename=…/efi_vars.fd` (Arguments lines 705–710; template logic in `UTMQemuConfigurationQEMU.swift`). |
| `file.locking=off` on unit 0 | UTM passes `file.locking=off,readonly=on` for the code pflash; macOS `flock` quirks are why UTM historically disables locking. Optional but harmless. |

**Secure Boot.** Windows 11 setup checks Secure Boot *capability* (and TPM). Two verified paths:

1. **No Secure Boot (recommended for Phase A):** mainline QEMU does **not** ship a Secure-Boot AArch64 firmware — `pc-bios/meson.build` lists only `edk2-aarch64-code.fd`/`-vars.fd` (the `-secure-` variant exists only for x86_64: `edk2-x86_64-secure-code.fd`). Bypass in Setup with `HKLM\SYSTEM\Setup\LabConfig` → `BypassSecureBootCheck=1` (DWORD). The official virtio-win guide lists this as the one "Must" bypass; `BypassTPMCheck`, `BypassCPUCheck`, `BypassRAMCheck`, `BypassStorageCheck` only if the error persists.
2. **Real Secure Boot:** UTM's fork ships `edk2-aarch64-secure-code.fd` (UTM selects `secure = isSecureBootUsed ? "-secure" : ""` and its real Win11 launches show `edk2-aarch64-secure-code.fd` when `TPMDevice=true`, UTM #7850). UTM also preloads Secure Boot keys into fresh vars ("only machines with Secure Boot support ship variables with the keys preloaded"). If we want real Secure Boot we must build/obtain such a firmware ourselves. **unverified:** I could not confirm a ready-made, current AArch64 Secure-Boot edk2 build for QEMU from any distro package (Debian's `qemu-efi-aarch64` ships non-secure `QEMU_EFI.fd`; Fedora dropped "testonly secboot builds" per the edk2-aarch64 changelog).

Sources: [QEMU pc-bios/meson.build](https://gitlab.com/qemu-project/qemu/-/blob/master/pc-bios/meson.build) · [60-edk2-aarch64.json](https://raw.githubusercontent.com/qemu/qemu/master/pc-bios/descriptors/60-edk2-aarch64.json) · [UTM UTMQemuConfigurationQEMU.swift](https://github.com/utmapp/UTM/blob/main/Configuration/UTMQemuConfigurationQEMU.swift) · [virtio-win KB: Windows 11 VM installation on ARM64 with qemu](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu) · [Vogtinator gist](https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd) · [UTM #7850](https://github.com/utmapp/UTM/issues/7850)

---

## 3. TPM 2.0 (swtpm)

**swtpm side (start before QEMU; the app owns the lifecycle)**

```
mkdir -p <bundle>/tpm
swtpm socket \
  --tpm2 \
  --tpmstate dir=<bundle>/tpm \
  --ctrl type=unixio,path=<bundle>/swtpm.sock,terminate \
  --log level=20
```

**QEMU side (mainline)**

```
-chardev socket,id=chrtpm,path=<bundle>/swtpm.sock
-tpmdev emulator,id=tpm0,chardev=chrtpm
-device tpm-tis-device,tpmdev=tpm0,ppi=on
```

| Piece | Reason (one line) |
|---|---|
| `--ctrl type=unixio,…,terminate` | Control channel over a Unix socket; `terminate` (documented in `swtpm(8)`: "enables the automatic termination of swtpm when the control channel connection has been lost") makes swtpm exit by itself when QEMU dies. |
| `--tpm2 --tpmstate dir=…` | TPM 2.0 with persistent state dir; exactly the invocation in QEMU's TPM docs ("The following commands start the swtpm with a UnixIO control channel over a socket interface. They do not need to be run as root."). |
| `-device tpm-tis-device` | The sysbus TIS device is the mainline frontend for the `virt` machine (QEMU TPM docs: "the latter [sysbus] can be instantiated in the Arm virt machine"). |
| **not** `tpm-crb-device` | UTM passes `tpm-crb-device` for `virt` targets (`tpmArguments` lines 1390–1392: `if system.target.rawValue.hasPrefix("virt") { "tpm-crb-device" }`), but that device (`tpm_crb_sysbus.c`) **exists only in the utmapp/qemu fork** — mainline `hw/tpm/` has no such file. With Homebrew QEMU you must use `tpm-tis-device`. |
| `ppi=on` | QEMU docs (added 2025–2026): "Without PPI, guest operating systems such as Windows 11 ARM64 will log errors when attempting to query TPM Physical Presence capabilities via the ACPI _DSM method." Default is on; being explicit is free insurance. |

**Lifecycle (who starts/stops swtpm).** UTM's model, verified in source: the app starts swtpm *before* launching QEMU and stops it when QEMU stops — `Services/UTMQemuVirtualMachine.swift` lines 379–385:

```swift
// start TPM
if await config.qemu.hasTPMDevice {
    let swtpm = UTMSWTPM()
    swtpm.ctrlSocketUrl = await config.swtpmSocketURL
    swtpm.dataUrl = await config.qemu.tpmDataURL
    try await swtpm.start()
    self.swtpm = swtpm
}
```

and lines 858–859 in `qemuVMDidStop`: `swtpm?.stop(); swtpm = nil`. `Services/UTMSWTPM.swift` builds the argv (`--ctrl type=unixio,path=…,terminate`, `--tpmstate backend-uri=file://…`, `--tpm2`), deletes a stale socket, then polls up to 15 × 1 s for the socket file to appear before starting QEMU. UTM runs swtpm as an in-process dylib (`swtpm_main`); for Intersect a normal child process is equivalent. Because of `terminate`, a crashed QEMU does not leak a swtpm process, but the app should still reap it on stop. Homebrew has `swtpm` (v0.10.2) as a formula.

Sources: [QEMU TPM Device spec](https://www.qemu.org/docs/master/specs/tpm.html) · [swtpm(8)](https://github.com/stefanberger/swtpm/blob/master/man/man8/swtpm.pod) · [UTM UTMSWTPM.swift](https://github.com/utmapp/UTM/blob/main/Services/UTMSWTPM.swift) · [UTM UTMQemuVirtualMachine.swift](https://github.com/utmapp/UTM/blob/main/Services/UTMQemuVirtualMachine.swift) · [utmapp/qemu hw/tpm (fork-only tpm_crb_sysbus.c)](https://github.com/utmapp/qemu) · [Homebrew swtpm](https://github.com/Homebrew/homebrew-core/blob/master/Formula/s/swtpm.rb)

---

## 4. Storage during install

**What Windows Setup sees without extra drivers:** NVMe (`stornvme`) and USB mass storage (`usbstor`) are in-box on Windows 11 ARM64. virtio-blk is **not** — `viostor` must be loaded from the virtio-win ISO (`viostor/w11/ARM64/`, per the official guide: "Click 'Load driver' → browse the virtio-win ISO → viostor/w11/ARM64/"). The ARM64 build of viostor is confirmed in `win11_arm64.ddf` (viostor, vioscsi, netkvm, vioserial, balloon, viofs, viogpudo, etc. all have `Win11\ARM64` files).

**Recommended for Intersect: NVMe system disk + both ISOs as USB storage.** This is UTM's actual production choice for Windows ARM (the wizard default; release v3.0.2 only removed NVMe for x86_64 Windows; UTM #7850/#7978 real VMs show `-device nvme,drive=…` and "NVMe 64 GB"), and it means Setup needs **zero** storage drivers:

```
-device nvme,drive=sysdisk,serial=sysdisk0,bootindex=0
-drive if=none,id=sysdisk,format=raw,file=<bundle>/disk.img,discard=unmap,detect-zeroes=unmap
-device usb-storage,drive=install,bootindex=1,removable=on
-drive if=none,id=install,media=cdrom,format=raw,file=<iso>/Win11_24H2_Arm64.iso,readonly=on
-device usb-storage,drive=viodrivers,removable=on
-drive if=none,id=viodrivers,media=cdrom,format=raw,file=<iso>/virtio-win.iso,readonly=on
```

| Piece | Reason (one line) |
|---|---|
| `nvme` for the system disk | Boots and installs with no third-party driver; UTM's default for Windows ARM; avoids the "Load driver" step entirely. |
| Install/virtio ISOs on `usb-storage` behind xhci | The virtio-win KB and Vogtinator both attach ISOs this way because WinPE has `usbstor` built in; `media=cdrom` presents them as CD drives; EDK2 can boot the "UEFI QEMU USB HARDDRIVE" entry (see BdsDxe log in #7850). |
| `bootindex` | Deterministic boot order managed by the app; UTM assigns bootindex in drive order. Give the installer `bootindex=0` during install and the disk `bootindex=0` afterwards (or just detach the installer). |
| virtio-blk after drivers | Post-install, `-device virtio-blk-pci,drive=…` is what the virtio-win KB and Vogtinator switch to; but there is no need to migrate off NVMe (UTM stays on NVMe; both support discard/trim). |

Notes: Windows 11 24H2+ has a known black-screen issue with some guest-tools graphics drivers during install (UTM docs: eject the tools ISO and reboot); 25H2 setup reportedly requires ≥ 52 GB for the system drive (gist comment, Nov 2025) — 64 GiB is safe; Windows requires ≥ 2 cores (UTM docs, "Core count").

Sources: [virtio-win KB ARM64 guide](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu) · [win11_arm64.ddf](https://github.com/virtio-win/kvm-guest-drivers-windows-/blob/master/win11_arm64.ddf) · [Vogtinator gist](https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd) · [UTM v3.0.2 release notes](https://github.com/utmapp/UTM/releases/tag/v3.0.2) · [UTM Windows 11 guide](https://docs.getutm.app/guides/windows/) · [UTM #7978](https://github.com/utmapp/UTM/issues/7978)

---

## 5. Display and input

**During install (before GPU driver):**

```
-device ramfb
```

**After installing viogpudo (`viogpu/Install/Win11/ARM64/` in the ISO):**

```
-device virtio-gpu-pci
```

**Input (both phases):**

```
-device qemu-xhci
-device usb-kbd
-device usb-tablet
```

**Display backend:**

- `-display cocoa` works on macOS — Homebrew QEMU is built `--enable-cocoa` (formula: `["--disable-gtk", "--enable-cocoa"]`), and `qemu-options.hx` documents `-display cocoa[,full-grab=…][,swap-opt-cmd=…]`. This is the simplest path but QEMU owns the window and the AppKit runloop.
- **For an embedding Swift app, VNC is the realistic mainline option**: `-display none -vnc 127.0.0.1:0` (VNC is compiled in by default; gnutls is a Homebrew dep). The app connects over the VNC protocol, renders the framebuffer, and injects input. UTM instead uses **SPICE** (`-spice unix=on,addr=…,disable-ticketing=on`), but that requires a QEMU built with spice-server — and **Homebrew core has no spice-server formula** (the qemu formula depends on `spice-protocol` as a build-time header-only dep and never passes `--enable-spice`). So: SPICE with Homebrew QEMU = **unverified-to-unavailable**; expect `-spice` to be rejected. If we want the UTM-style SPICE/agent path we must build QEMU ourselves or adopt UTM's fork.
- UTM's own Windows ARM display device is `virtio-ramfb-gl` (see #7978: "Display: virtio-ramfb-gl") — **fork-only**, with a viogpu3d guest driver. Mainline equivalents are plain `ramfb` for setup and `virtio-gpu-pci` (2D, viogpudo) after install; there is **no** WDDM-accelerated viogpu driver for ARM64 (only the display-only driver, per virtio-win issues #1558/#805; resolution changes were historically limited, fixed in newer builds ≥ 0.1.266 per the gist openQA notes).
- Why both displays during setup: virtio-gpu-pci shows the EDK2 logo but goes black until viogpudo is installed ("the first boot will take a while with a disabled display"); ramfb always shows something. Vogtinator attaches both during install and drops ramfb afterwards. To get a higher ramfb resolution, set it once in the EDK2 UI (F10 for boot menu → Device Manager) — it persists thanks to the writable vars file.
- Input detail: UTM uses `nec-usb-xhci,id=usb-bus` on `virt` plus `usb-tablet`, `usb-mouse`, `usb-kbd` (`usbArguments` lines 1077–1093); the guides use `qemu-xhci` + `usb-kbd` + `usb-tablet`. Either controller works; `usb-tablet` gives absolute pointer (no mouse capture needed).

Sources: [QEMU virt docs (no default display, virtio-gpu-pci recommended)](https://www.qemu.org/docs/master/system/arm/virt.html) · [qemu-options.hx (display cocoa)](https://gitlab.com/qemu-project/qemu/-/blob/master/qemu-options.hx) · [Homebrew qemu formula](https://github.com/Homebrew/homebrew-core/blob/master/Formula/q/qemu.rb) · [Vogtinator gist](https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd) · [virtio-win KB](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu) · [UTM #7978](https://github.com/utmapp/UTM/issues/7978) · [UTM Architecture.md](https://github.com/utmapp/UTM/blob/main/Documentation/Architecture.md)

---

## 6. Network (user-mode NAT)

```
-netdev user,id=net0
-device virtio-net-pci,netdev=net0,mac=52:54:00:xx:xx:xx   (random, per-VM)
```

| Piece | Reason (one line) |
|---|---|
| `-netdev user` | libslirp user-mode NAT = exact equivalent of the VZ NAT attachment in our VM definition; Homebrew QEMU builds `--enable-slirp`. Known limitation: `ping` does not work (libslirp), so Windows may claim "no Internet" (UTM docs, "Ping does not work"). |
| `virtio-net-pci` | The virtio-win KB and Vogtinator both use `model=virtio-net-pci` from the start; the NetKVM driver (`NetKVM/w11/ARM64`) is installed during OOBE ("Install driver" → `E:\NetKVM`) or via Device Manager after first boot. NetKVM ARM64 confirmed in `win11_arm64.ddf`. |
| custom MAC | The default QEMU MAC collides with real AutoPilot-enrolled devices, forcing a bogus domain login (Vogtinator: "The default QEMU MAC address will result in a false UUID match with some AutoPilot enrolled devices"). Generate a stable random MAC per VM. |
| e1000? | **unverified**: I found no evidence Windows 11 ARM64 ships an inbox e1000 driver, and no ARM64-on-QEMU guide uses it. Do not rely on e1000. If OOBE must be completed without network, use `OOBE\BYPASSNRO` — blocked on newer builds, where `start ms-cxh:localonly` is the replacement (UTM docs, Nov 2026 state). |
| vmnet? | UTM supports `vmnet-shared`/`vmnet-bridged` (needs entitlements + helper). For Phase A "nat" mode, `-netdev user` is the correct match to the JSON schema; keep vmnet for a future "bridged" mode. |

Sources: [virtio-win KB](https://virtio-win.github.io/Knowledge-Base/Windows-arm64-vm-using-qemu) · [Vogtinator gist](https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd) · [UTM Windows 11 guide (networking/ping/BYPASSNRO)](https://docs.getutm.app/guides/windows/) · [UTM UTMQemuConfiguration+Arguments.swift (networkArguments, vmnet vs user)](https://github.com/utmapp/UTM/blob/main/Configuration/UTMQemuConfiguration%2BArguments.swift)

---

## 7. Clipboard

**Option A (mainline QEMU, cocoa UI — no SPICE server needed):**

```
-chardev qemu-vdagent,id=vdagent,clipboard=on
-device virtserialport,chardev=vdagent,name=com.redhat.spice.0
-display cocoa
```

- `qemu-vdagent` is QEMU's own implementation of the SPICE *client* side of the vdagent protocol (patch series "ui: add vdagent implementation and clipboard support", merged for QEMU 6.0). It is compiled whenever `spice-protocol` headers are found (`ui/meson.build`: `system_ss.add(when: spice_protocol, if_true: files('vdagent.c'))`) — Homebrew QEMU has `spice-protocol` as a build dep, so this chardev should be present. **unverified at runtime** (I could not run Homebrew QEMU here to confirm `-chardev qemu-vdagent` is accepted; verify with `-chardev help`).
- The cocoa UI registers a host clipboard peer (`ui/cocoa.m` `QemuClipboardPeer cbpeer`, present since QEMU 6.1), so guest ⇄ macOS pasteboard sharing works through QEMU's internal clipboard infrastructure — no spice-server required. UTM instead uses `-chardev spicevmc,id=vdagent` (`sharingArguments`, lines ~1325–1330) because UTM's fork has a full SPICE stack.
- **Guest agent on Windows ARM64:** vdagent.exe + vdservice.exe are needed. The **only confirmed prebuilt ARM64 source is UTM's Guest Tools**: `utmapp/spice-nsis` `win-guest-tools.nsis` lines 162–164 ship `bin\vdagent_arm64\vdagent.exe` and `vdservice.exe` and install them on `IsNativeARM64`. virtio-win's own `virtio-win-guest-tools.exe` carries vdagent only for x86/x64 (its README lists `SPICE_VDAGENT_64_MSI_PATH`/`_86_`, no ARM64). The vioserial driver (`vioserial/w11/ARM64`, confirmed in the .ddf) is required for `com.redhat.spice.0`.
- With VNC instead of cocoa there is **no** host clipboard peer (the VNC clipboard extension that would advertise peer availability is a QEMU 11.2+ work-in-progress, patch dated 2026-10-30; **unverified** which release carries it).

**Option B (SPICE):** `-chardev spicevmc,id=vdagent,name=vdagent` + spice display, like UTM — requires a spice-enabled QEMU build (see §5). UTM docs confirm Windows guests get clipboard via the SPICE agent in their stack.

Sources: [qemu vdagent patch series](https://lists.gnu.org/archive/html/qemu-devel/2021-03/msg06620.html) · [ui/meson.build](https://gitlab.com/qemu-project/qemu/-/blob/master/ui/meson.build) · [ui/cocoa.m (clipboard peer)](https://gitlab.com/qemu-project/qemu/-/blob/master/ui/cocoa.m) · [utmapp/spice-nsis win-guest-tools.nsis (ARM64 vdagent)](https://github.com/utmapp/spice-nsis/blob/main/win-guest-tools.nsis) · [UTM sharingArguments](https://github.com/utmapp/UTM/blob/main/Configuration/UTMQemuConfiguration%2BArguments.swift) · [UTM clipboard docs](https://docs.getutm.app/guest-support/sharing/clipboard/)

---

## 8. Shared folders

**virtio-fs is not available on macOS QEMU hosts.** Verified at the build-system level: QEMU's `meson.build` has

```python
have_vhost_user = get_option('vhost_user') \
  .disable_auto_if(host_os != 'linux') \
  .require(host_os != 'windows', ...)
```

i.e. **vhost-user is auto-disabled unless the host OS is Linux**, and `VHOST_USER_FS` depends on `VHOST_USER` (`hw/virtio/Kconfig`). So `-device vhost-user-fs-pci` cannot be created on a Homebrew/macOS build. The separate virtiofsd daemon is also Linux-only in practice ("This program must be run as the root"; the Rust project distributes "only for x86_64 Linux-based systems"). (UTM's macOS virtio-fs works only on their Apple/VZ backend, and their docs say as much: "VirtioFS … currently only supported by the Apple backend running Linux".) There is a 2024 QEMU patch series "vhost-user: support any POSIX system (tested on macOS and FreeBSD)" — **unverified** whether it has landed; even if it has, no virtiofsd daemon exists to pair with on macOS.

**Realistic alternatives, in order:**

1. **Guest → host SMB over the slirp gateway.** With `-netdev user`, the host is reachable from the guest at `10.0.2.2`. macOS's built-in File Sharing (System Settings → General → Sharing → File Sharing) provides SMB; the guest maps `\\10.0.2.2\<share>`. No extra host software, no QEMU options. **unverified at runtime by me**, but the 10.0.2.2 = host-gateway address is a documented slirp constant (QEMU slirp docs) and this is the standard trick. This matches the app's `sharedFolders` feature the worst (host-side config is manual), but it is the only zero-dependency option.
2. **`-netdev user,smb=<hostPath>`** — QEMU spawns smbd and the guest uses `\\10.0.2.4\qemu`. Caveats: it needs an smbd binary at the path QEMU was configured with; Homebrew compiles `--smbd=/opt/homebrew/sbin/samba-dot-org-smbd` precisely because "the samba.org smbd… is incompatible with the macOS-provided version", and **no `samba-dot-org` formula exists in homebrew/core** (formula path 404 at research time) — you would need an external tap. **unverified end-to-end.**
3. **9p (`-fsdev local,… -device virtio-9p-pci`)**: compiled into Homebrew QEMU (`--enable-virtfs`), but Windows has no 9p client — not an option for Windows guests (it is what UTM offers to Linux QEMU guests as "VirtFS").
4. **SPICE WebDAV** (spice-webdavd in the guest; UTM's Windows path): needs spice-server in QEMU — same blocker as §5/§7-B. ARM64 spice-webdavd MSI exists in UTM's packaging (`spice-webdavd-arm64-latest.msi`).

Sources: [QEMU meson.build (vhost_user host_os gate)](https://gitlab.com/qemu-project/qemu/-/blob/master/meson.build) · [hw/virtio/Kconfig](https://gitlab.com/qemu-project/qemu/-/blob/master/hw/virtio/Kconfig) · [virtiofsd docs](https://virtio-fs.gitlab.io/qemu/tools/virtiofsd.html) · [vhost-user POSIX patch series](https://lists.gnu.org/archive/html/qemu-block/2024-02/msg00873.html) · [Homebrew qemu formula (smbd path)](https://github.com/Homebrew/homebrew-core/blob/master/Formula/q/qemu.rb) · [UTM directory-sharing docs](https://docs.getutm.app/guest-support/sharing/directory/) · [UTM spice-nsis](https://github.com/utmapp/spice-nsis/blob/main/win-guest-tools.nsis)

---

## 9. Serial console and QMP

**QMP (the app's control channel):**

```
-qmp unix:<bundle>/qmp.sock,server=on,wait=off
-S
```

then the app connects, sends `{"execute":"qmp_capabilities"}`, and `{"execute":"cont"}` to start the CPU.

| Piece | Reason (one line) |
|---|---|
| `-qmp unix:…,server=on,wait=off` | QEMU's machine-oriented JSON protocol; `server=on,wait=off` lets QEMU start without a connected client. UTM uses the same monitor wiring via `-chardev … -mon chardev=…,mode=control` ("UTMQemuManager provides run-time services through the QMP protocol… stopping/pausing/resuming the VM" — Architecture.md). |
| `-S` | Start paused so the app can finish setup (attach display client, etc.) before the guest boots; UTM passes `-S // startup stopped` unconditionally. |
| Control commands | `query-status` (run state), `system_powerdown` (graceful ACPI shutdown — on `virt` this is wired to the power button via the `gpio-key` device and `acpi_send_event(ACPI_POWER_DOWN_STATUS)` in `hw/arm/virt.c`), `system_reset`, `quit`. Windows responds to the ACPI power button normally. |
| Guest agent caveat | UTM normally also runs qemu-ga over a virtserialport, but **there is no ARM64 Windows qemu-ga build in virtio-win** (`win11_arm64.ddf` has no guest-agent section; UTM's NSIS installs `qemu-ga-x86_64.msi`/`i386` only). Treat QMP as the only control channel; `system_powerdown` + Windows' own shutdown is the graceful path. **unverified:** whether any third party ships an ARM64 qemu-ga. |

**Serial console:**

```
-serial file:<bundle>/serial.log        # PL011 UART → firmware/EDK2 logs
# or, for the app to read: -chardev socket,id=ser0,path=<bundle>/serial.sock,server=on,wait=off -serial chardev:ser0
```

- The `virt` machine's UART is a PL011. EDK2 and early boot write there, so `serial.log` is valuable for diagnosing "hangs at starting BootXXXX" (#7850's BdsDxe traces came from exactly this).
- **Windows itself cannot use the PL011 as a COM port**: "Windows on Arm has a different model for serial ports, the usual methods to access them no longer work. However, FTDI ported the old serial port bus to Arm and it works with the `usb-serial` device" (Vogtinator). A Windows-visible COM port therefore needs `-device usb-serial,chardev=…` plus the FTDI VCP driver in the guest. For the JSON schema's `serialConsole` flag on Windows guests, log-to-file is the honest interpretation; **unverified** whether we need anything more.

Sources: [UTM Architecture.md (QMP)](https://github.com/utmapp/UTM/blob/main/Documentation/Architecture.md) · [UTM generatedArguments (-S)](https://github.com/utmapp/UTM/blob/main/Configuration/UTMQemuConfiguration%2BArguments.swift) · [hw/arm/virt.c (gpio-key powerdown)](https://gitlab.com/qemu-project/qemu/-/blob/master/hw/arm/virt.c) · [Vogtinator gist (openQA/serial section)](https://gist.github.com/Vogtinator/293c4f90c5e92838f7e72610725905fd) · [win11_arm64.ddf (no qemu-ga)](https://github.com/virtio-win/kvm-guest-drivers-windows-/blob/master/win11_arm64.ddf)

---

## Consolidated example (4 CPUs, 8192 MiB, 64 GiB raw disk, NAT, TPM, installer ISO + virtio-win ISO)

Assumes: macOS 15+ on Apple Silicon, Homebrew `qemu` (11.1.3) and `swtpm`, official Windows 11 ARM64 ISO, virtio-win ISO, mainline devices only.

```bash
# 0. one-time per VM
cp /opt/homebrew/share/qemu/edk2-aarch64-vars.fd  <bundle>/efi_vars.fd
qemu-img create -f raw <bundle>/disk.img 64G
mkdir -p <bundle>/tpm

# 1. TPM daemon (app starts this before QEMU)
swtpm socket \
  --tpm2 \
  --tpmstate dir=<bundle>/tpm \
  --ctrl type=unixio,path=<bundle>/swtpm.sock,terminate \
  --log level=20

# 2. QEMU (install phase)
qemu-system-aarch64 \
  -name "win11" -uuid <stable-uuid> \
  -nodefaults \
  -machine virt,gic-version=3 \
  -accel hvf -cpu host \
  -smp 4 -m 8192 \
  -drive if=pflash,format=raw,readonly=on,unit=0,file=/opt/homebrew/share/qemu/edk2-aarch64-code.fd \
  -drive if=pflash,format=raw,unit=1,file=<bundle>/efi_vars.fd \
  -chardev socket,id=chrtpm,path=<bundle>/swtpm.sock \
  -tpmdev emulator,id=tpm0,chardev=chrtpm \
  -device tpm-tis-device,tpmdev=tpm0,ppi=on \
  -device nvme,drive=sysdisk,serial=sysdisk0,bootindex=0 \
  -drive if=none,id=sysdisk,format=raw,file=<bundle>/disk.img,discard=unmap,detect-zeroes=unmap \
  -device qemu-xhci \
  -device usb-kbd -device usb-tablet \
  -device usb-storage,drive=install,bootindex=1,removable=on \
  -drive if=none,id=install,media=cdrom,format=raw,file=<iso>/Win11_24H2_Arm64.iso,readonly=on \
  -device usb-storage,drive=viodrivers,removable=on \
  -drive if=none,id=viodrivers,media=cdrom,format=raw,file=<iso>/virtio-win.iso,readonly=on \
  -device ramfb \
  -display cocoa \
  -netdev user,id=net0 \
  -device virtio-net-pci,netdev=net0,mac=52:54:00:xx:xx:xx \
  -qmp unix:<bundle>/qmp.sock,server=on,wait=off \
  -serial file:<bundle>/serial.log \
  -S
# app: connect to qmp.sock → qmp_capabilities → cont

# 3. post-install changes (same command, three edits)
#    a. detach the installer usb-storage (keep virtio-win ISO until all drivers are in)
#    b. replace "-device ramfb" with "-device virtio-gpu-pci"  (after viogpudo install)
#    c. optionally add: -chardev qemu-vdagent,id=vdagent,clipboard=on \
#          -device virtserialport,chardev=vdagent,name=com.redhat.spice.0
```

Inside Setup (once): `Shift+F10` → `regedit` → `HKLM\SYSTEM\Setup\LabConfig` → `BypassSecureBootCheck=1` (DWORD) — with the non-secure Homebrew firmware this one bypass is required; the swtpm TPM satisfies the TPM check without any bypass. OOBE without network: `OOBE\BYPASSNRO` or, on builds where it is blocked, `start ms-cxh:localonly`. Install NetKVM from `E:\NetKVM\w11\ARM64`, the display driver from `E:\viogpudo\w11\ARM64`.

---

## Raw vs qcow2

**Use raw.** Reasoning:

1. **Snapshots are the app's own feature, not qcow2's.** `VMSnapshotManager` (progress/vm-snapshots.md) implements snapshots as APFS `clonefile(2)` copies of the disk file, taken at VM stop. `clonefile` operates on any regular file, so it works for qcow2 too — but with qcow2 you would be stacking two copy-on-write layers (qcow2 clusters on top of APFS extents) with no benefit, since we deliberately do not use qcow2's internal snapshots.
2. **Thin provisioning still works.** `qemu-img create -f raw disk.img 64G` produces a sparse file; combined with `discard=unmap,detect-zeroes=unmap` (both supported by nvme and virtio-blk), guest TRIMs punch holes so the host file only holds live data. You lose qcow2's `zlib` compression, but for a Windows system disk that is negligible.
3. **Performance and fragility.** Raw avoids qcow2 metadata I/O and any qcow2 version/feature drift between the bundled QEMU and external tools; HVF guests are I/O-sensitive. Windows 25H2 setup demands ≥ 52 GB, and 64 GiB raw is not a real space cost when sparse.
4. **Consistency with the schema.** `disks[].sizeGiB` maps to a byte-exact sparse raw file — `truncate`/`qemu-img create -f raw` — matching `VMSnapshotManager`'s clone-on-create/clone-on-restore flow (including the `.restoring` temp name + `rename(2)` dance, which is format-agnostic).

qcow2 would only win if we later want QEMU-level internal snapshots, `qemu-img convert` compaction, or importing third-party images — note UTM itself uses qcow2 for Windows ARM VMs (#7978: converted VMDK → qcow2), so accepting qcow2 on *import* while using raw as the native format is a reasonable future extension.

---

## Caveats worth carrying into the implementation plan

- **M4/M5 host risk (2026, open):** UTM #7850 documents Windows ARM64 hanging at `BdsDxe: starting BootXXXX` on M4-class Macs across QEMU 10/11, HVF/TCG, and multiple firmware/media combinations, instrumented as a masked-IRQ WFI wedge in early boot; UTM's maintainer states fresh 25H2/26H1 media boot fine, and other M4 users succeed. Treat "Windows ARM64 boots on every Apple Silicon" as unverified until tested on M4/M5 hardware.
- **Homebrew QEMU has no SPICE server** (no spice formula in core) → no `-spice`, no `spicevmc` chardev, no WebDAV sharing. The vdagent/cocoa clipboard path in §7 avoids this, but is runtime-unverified.
- **`tpm-crb-device` and `virtio-ramfb-gl` are UTM-fork-only**; mainline equivalents are `tpm-tis-device` and `ramfb`/`virtio-gpu-pci`.
- **Entitlements:** launching QEMU as a child that uses `-accel hvf` needs the `com.apple.security.hypervisor` entitlement in the launching app (or the QEMU binary signed/ad-hoc with it); UTM handles this via its QEMUHelper/XPC bootstrap (Architecture.md). This is a packaging decision for PLAN.md §10 (bundle vs Homebrew), still open per progress/windows-backend-decision.md.
