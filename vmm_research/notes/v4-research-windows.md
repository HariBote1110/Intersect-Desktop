# 調査記録（原文）: V4 — Windows 11 ARM64 の ACPI・MSI・デバイス・SMP・既知の問題

GLM 5.3 による 2026-11-17 の調査（英語のまま保存）。§1〜3 は報告が途中で切れたため出力から復元した。設計への要約は v4-design.md。

**Primary sources relied on.** Apple SDK headers (`Hypervisor.framework/Headers/hv_gic.h`, `hv_gic_config.h`, `hv_gic_parameters.h`, `hv_gic_types.h`, `hv_vm_config.h`, `hv_vcpu.h`, macOS 15.0+ API set); Microsoft Learn ("ACPI System Description Tables", "Summary of ACPI Support in Windows", "Hardware Requirements for SoC-based Platforms", "Windows 11 requirements – Virtual machine support"); Arm Base Boot Requirements (SBBR) DEN0044G §8; ACPI 6.5 Spec §5.2.12.x; QEMU sources (`hw/arm/virt-acpi-build.c`, `hw/arm/virt.c`, `hw/pci-host/gpex-acpi.c`, `include/hw/arm/bsa.h`); QEMU mailing lists/patchew (2025-07 timer series, 2025-09/11 GICv2m-for-HVF series); Connor McGarr, "Windows ARM64 Internals: Pardon The Interruption!" (2026-01-02); mustafaakin.dev (Windows-on-tart); UTM issue tracker; Vogtinator's Win11-ARM-on-QEMU guide.

---

## 0. Delivery mechanism note: ACPI reaches Windows through edk2 via fw_cfg

Stock ArmVirtQemu does **not** generate ACPI itself. It reads `etc/table-loader` (fw_cfg), executes `ALLOC`/`ADD_POINTER` commands to relocate and patch the table blobs the VMM supplies, installs them, and publishes the RSDP through the `EFI_ACPI_Table` EFI configuration table. The kernel HAL chain is therefore: EFI system table → ACPI RSDP → XSDT (McGarr; Microsoft "ACPI System Description Tables"; edk2 `OvmfPkg/AcpiPlatformDxe` + `QemuFwCfgLib`).

Consequences for V4: a **minimal fw_cfg with DMA** (MMIO interface, e.g. at 0x0902_0000 in QEMU's map; selector/data/DMA registers per the QEMU fw_cfg DMA spec) is a hard prerequisite, serving: `etc/acpi/table-loader`, `etc/acpi/rsdp`, and — if you choose ramfb — `etc/ramfb` (the same fw_cfg then also gives you GOP, see §3). (V3 notes already identify this; confirmed.)

---

## 1. ACPI tables required by Windows 11 ARM64

Windows ARM64 effectively **requires ACPI**: `nt!HalpInitializeInterrupts` → `nt!HalpGic3Discover` parses the MADT ("APIC") and registers the controller as `InterruptControllerGicV3` (McGarr, 2026-01-02). Windows locates the RSDP via UEFI and prefers the XSDT (Microsoft, "ACPI System Description Tables").

### 1.1 Strictly required to reach the first Setup screen

| Table | Requirement basis | Key content for our platform |
|---|---|---|
| **RSDP** (v2) | MS ACPI System Description Tables; SBBR §8.3.1.1 | `RsdtAddress` = 0, valid 64-bit `XsdtAddress`; signature "RSDT "→"XSDT" check, OEM fields |
| **XSDT** | SBBR §8.3.1.2 | 64-bit pointers to all tables; 64-bit addresses in all tables (SBBR) |
| **FADT** | MS SoC ACPI guide; SBBR §8.3.1.3 | Rev ≥ 5.1. `Flags` (offset 112) bit 20 `HW_REDUCED_ACPI` = 1 (mandatory; sleep/SCI/GPE fields then ignored). **ARM Boot Architecture Flags at offset 129**: bit 0 `PSCI_COMPLIANT` = 1, bit 1 `PSCI_USE_HVC` = 1 (we use HVC). `Preferred_PM_Profile` (offset 45): any valid profile (e.g. 0 "Unspecified"/3 "Desktop"). Hypervisor ID optional |
| **DSDT** | SBBR §8.3.1.4; MS SoC guide | See §1.3 |
| **MADT** ("APIC") | MS SoC guide ("Windows includes inbox support for the GIC and GICD"); ACPI 6.5 §5.2.12.14–.18 | Rev ≥ 4 (ACPI 6.0, needed for GICD `GIC Version` byte and ITS/MSI structures). See §1.2 |
| **GTDT** | SBBR §8.3.1.6; ACPI 6.5 §5.2.24 | Rev 3 (ACPI 6.0). Entries for EL1 timers: virtual timer **GSIV 27**, NS-EL1 physical **GSIV 30** (secure EL1 29, EL2 26/28 → 0 since guest has no EL2). Flags: level-triggered active-high, Always-on bit on the EL1 entries (match QEMU; exact flag bit values should be re-checked against ACPI 6.5 §5.2.24 when implementing — **UNVERIFIED bit encoding detail**). Physical base = 0 (system-register interface). No watchdog platform-timer entries required |
| **MCFG** | Required because Windows gets ECAM from MCFG on ARM64 (no CF8 port; PCI Firmware Spec + ACPI §5.2.6.2; SBBR lists MCFG as required on SBSA Base systems) | Rev 1: Base Address **0x3F00_0000**, Segment 0, Start bus 0, End bus **15** (our 16 MiB ECAM = 1 MiB/bus). DSDT `_CBA` must match |

### 1.2 MADT sub-structures (GICv3) — exact fields

- **GICC** (type 0xB, length 80 with Power Efficiency Class per ACPI 6.3+, or 76 for the 6.1/6.2 layout; **either is accepted by Windows** — Hyper-V ships rev 4; QEMU uses 80-byte entries): per vCPU — ACPI Processor UID `i` (must equal the DSDT `ACPI0007` object `_UID`), Flags bit 0 Enabled (bit 1 Online Capable optional), Parking Protocol Version **0** and Parked Address **0** (PSCI-compliant platform), **Performance Interrupt (PMU PPI) GSIV = 23** (QEMU `VIRTUAL_PMU_IRQ`; Windows on a physical WoA machine shows "Perf Interrupt GSI 0x17" = 23 — McGarr), Physical Base Address = 0 (GICv3 has no memory-mapped CPU interface), GICV = 0, GICH = 0, VGIC Maintenance Interrupt = 0 (no guest virtualization), GICR Base Address = 0 (described by the GICR structure instead), **MPIDR** = the exact `MPIDR_EL1` value the VMM set in HVF (see §4), Power Efficiency Class = 0.
- **GICD** (type 0xC, length 24): GIC ID 0, Physical Base **0x0800_0000**, System Vector Base 0, **GIC Version = 3**.
- **GICR** (type 0xE, length 16): Discovery Range Base **0x0A00_0000**, Discovery Range Length = **0x20000 × N vCPUs** (HVF: "each redistributor is two 64 KiB frames per vCPU", contiguous — `hv_gic_get_redistributor_size`/`_region_size`; QEMU likewise `GICV3_REDIST_SIZE = 0x20000`). For 2 vCPUs: 0x40000.
- **MSI controller: exactly one of** — GIC ITS (type 0xF, length 20: GIC ITS ID, Physical Base Address) **or** GICv2m **GIC MSI Frame (type 0xD, length 24)**: GIC MSI Frame ID, Physical Base Address = the HVF MSI region base, Flags = 1 ("SPI Count/SPI Base valid"), SPI Count, SPI Base. **An ITS entry is NOT needed** — see §2. Windows accepts both; Hyper-V itself exposes a GICv2m MSI Frame (not ITS) to the WoA root partition (McGarr `!mapic` dump: MSI Frame at 0xeffe8000, SpiCount 0x24, SpiBase 0x39d). Note the **SPI Base field is expressed as a GSIV/INTID (i.e., includes the +32 offset)**: QEMU computes it as `irqmap[VIRT_GIC_V2M] + ARM_SPI_BASE` = 48+32 = 80, and Hyper-V's 0x39d (=925) confirms an INTID-scale value.

### 1.3 DSDT contents (per-CPU devices, serial, PCIe host bridge)

Follow QEMU `virt`'s DSDT (`hw/arm/virt-acpi-build.c build_dsdt`):

- **CPU nodes** `C000…C00n-1`: `_HID "ACPI0007"`, `_UID i` matching GICC Processor UID.
- **UART `COM0`**: `_HID "ARMH0011"`, `_CRS` = Memory32Fixed(0x0900_0000, 0x1000) + Interrupt(ResourceConsumer, Level, ActiveHigh, Exclusive){**33**} (SPI 1 → INTID 33). Windows has no in-box PL011 driver, so this node is inert to Windows, but it is cheap and matches DBG2/SPCR conventions.
- **PCI0 host bridge**: `_HID "PNP0A08"`, `_CID "PNP0A03"`, `_UID 0`, **`_SEG 0`**, **`_BBN 0`**, `_CCA 1`, **`_CBA` = 0x3F00_0000** (consistent with MCFG), `_CRS` = the 32-bit MMIO window (0x1000_0000–0x3EFF_FFFF; QWord or DWord memory) — declare the ECAM region (0x3F00_0000–0x3FFF_FFFF) **outside** the bridge's windows via a `PNP0C02` resource consumer (QEMU's `RES0`), otherwise Windows' BAR allocator will assign device BARs into ECAM.
- **`_PRT` for legacy INTx**: required if any device may run in INTx mode. QEMU's swizzle: for slot `s`, pin `p` (0=INTA…3=INTD): `irq = 3 + ((p + s) % 4)`, i.e. GSIs 35–38 (SPIs 3–6 → INTIDs 35–38). Implement as four `PNP0C0F` link devices (LNKA…LNKD, `_CRS` = Interrupt GSI 35/36/37/38) referenced by `_PRT`, as `gpex-acpi.c` does.
- **`_OSC`**: minimal per PCI Firmware Spec 3.0 handshake (`_OSC` method with the PCI UUID, accepting capability negotiation). Windows boots without it, but include it for consistency with QEMU.
- Optional: power button (`PNP0C0C`), GED (`ACPI0013`), TPM (`MSFT0101` + TPM2 table) — none needed for Setup.

### 1.4 Optional / conditional tables

| Table | Verdict |
|---|---|
| **SPCR** | **Not required.** On Windows ARM64 the PL011 has no driver: even a correct SPCR yields no COM port ("Windows on Arm has a different model for serial ports", Vogtinator). Emit if you want firmware/EMS conventions; harmless |
| **DBG2** | Not required to boot Setup (Microsoft's SoC doc "requires a debug port" for SoC platforms, i.e. for KD; nothing in Setup reads it). Optional |
| **IORT** | Needed **only for the ITS route** (ITS Group node type 0x00 + PCI Root Complex node type 0x02 with an ID mapping RC→ITS; that is how QEMU describes MSI on `its=on`). With a GICv2m MSI Frame, MSI is described by MADT alone. Windows has always had IORT on real WoA hardware; QEMU emits a degenerate single-RC IORT even with `its=off`, so **recommend emitting a minimal IORT (one Root Complex node, no ID mappings)** — **UNVERIFIED** whether Windows tolerates a missing IORT; the QEMU-shaped minimal one is the tested shape |
| **PPTT** | **Optional for boot.** Windows 11 ARM64 was installed on QEMU `virt` before it emitted PPTT (QEMU added PPTT in 6.2, 2022). Needed only for cache/topology info. (Inference from version history — **UNVERIFIED** by direct test) |
| **SRAT/SLIT/HMAT** | NUMA only. Skip for 2–4 vCPUs |
| **TPM2** | Only if you expose a CRB TPM 2.0 (swtpm) to pass Setup's TPM scan without registry bypasses |
| **WDAT + SBSA watchdog** | **Not required** (only affects bugcheck/reboot policy). Windows Setup does not need a watchdog |
| **BGRT, CSRT, FPDT** | Not required |

Microsoft references: "ACPI System Description Tables" and "Summary of ACPI Support in Windows" (learn.microsoft.com/windows-hardware/drivers/bringup/…); "Hardware Requirements for SoC-based Platforms" (HW-reduced model); SBBR (DEN0044G) §8.3.1 mandatory list (RSDP/XSDT/FADT/DSDT/MADT/GTDT; MCFG/SPCR/DBG2/PPTT/IORT are outside the mandatory set).

---

## 2. Interrupts for PCIe devices: INTx vs MSI, QEMU's mechanism, and the HVF API

### 2.1 Do in-box NVMe (stornvme) and xHCI (usbxhci) work INTx-only?

- **xHCI**: yes — the xHCI architecture supports line-based interrupts, and Windows' in-box `usbxhci` handles them. The `_PRT`/PNP0C0F link devices in QEMU's DSDT exist precisely for INTx fallback and Windows boots Windows-on-QEMU configurations that use it. Driver-by-driver ARM64 confirmation: **UNVERIFIED** (no public Microsoft statement found), but there is also **no documented MSI requirement** for usbxhci.
- **NVMe**: the NVM Express architecture mandates MSI/MSI-X (INTx is not a required capability for NVMe controllers), so **plan on providing MSI** if you expose NVMe. Whether `stornvme` actually starts an INTx-only NVMe device: **UNVERIFIED** (no source-level confirmation either way; do not rely on it).
- **Windows on ARM does not require MSI as a platform property**: the HAL supports GIC SPI "lines" via `_PRT`. Microsoft's own virtual GIC for WoA guests/roots offers no ITS — it presents GICv3 + GICv2m MSI Frame (McGarr), i.e. message-based SPIs.
- **Practical recommendation**: configure MSI (v2m) anyway — it costs two config calls in HVF (§2.3), keeps NVMe unambiguous, and leaves INTx as fallback for virtio devices.

### 2.2 How QEMU `virt` provides MSI to Windows on ARM

Two mechanisms, selected by the new QEMU 11.x `msi=` tristate (`hw/arm/virt.c`, 2025-09/11 series, qemu-arm lists):

1. **GICv3 ITS** (`its=on`, default on KVM): MADT **GIC ITS entry (type 0xF)** at 0x0808_0000 **plus IORT** with an ITS Group node and a PCI Root Complex node whose ID mapping points at the ITS. Guest MSI address = ITS `GITS_TRANSLATER` (+0x10040), data = event ID (LPI). Windows drives this route (WoA-on-KVM installs).
2. **GICv2m MSI Frame**: MADT **type 0xD** entry, frame at 0x0802_0000, SPI base 80 (INTID), 64 SPIs. Since QEMU 11.1 this is the **default for HVF with the hardware vGIC and for WHPX**, because Apple's GIC has no ITS: `hw/arm/virt.c` errors out with "ITS not supported on HVF when using the hardware vGIC" if you force `msi=its` (qemu-arm 2025-11 thread, "hw/arm: virt: cleanly fail on attempt to use the platform vGIC together with ITS").

### 2.3 Exact macOS Hypervisor.framework MSI API (macOS 15.0+, verified against SDK headers)

HVF's GIC MSI is **GICv2m-style, not ITS**: message-based **SPIs** through a small MMIO "GICM" frame. No LPIs, no translation tables. The API:

- `hv_gic_config_create()` → config object.
- `hv_gic_config_set_distributor_base(config, 0x08000000)`; `hv_gic_config_set_redistributor_base(config, 0x0A000000)` (region holds redistributors for **all** vCPUs; size/alignment from `hv_gic_get_redistributor_region_size` / `_redistributor_base_alignment`).
- `hv_gic_config_set_msi_region_base(config, addr)` — guest physical base of the MSI frame, aligned per `hv_gic_get_msi_region_base_alignment`; size from `hv_gic_get_msi_region_size` (**UNVERIFIED runtime values; query them at runtime**). Place it anywhere in the MMIO hole, e.g. 0x0802_0000 to match QEMU's map.
- `hv_gic_config_set_msi_interrupt_range(config, msi_intid_base, msi_intid_count)` — INTID range reserved for MSIs, must lie inside `hv_gic_get_spi_interrupt_range()` and not collide with wired SPIs. E.g. base 80, count 64 (mirrors QEMU: INTIDs 80–143).
- `hv_gic_create(config)` — after VM creation, **before any vCPU is created**.
- The region exposes GICv2m-compatible registers (enum `hv_gic_msi_reg` in `hv_gic_types.h`): **`GICM_TYPER` at offset 0x0008** and **`GICM_SET_SPI_NSR` at offset 0x0040**. That is exactly the ARM GICv2m register layout (`MSI_TYPER`, `SET_SPI`).
- Guest semantics: device MSI address = frame base + 0x40, data = (target INTID − SPI base). The guest OS derives these from the MADT MSI Frame entry (and/or GICM_TYPER — **UNVERIFIED which Windows reads; provide both consistent**).
- Host-side helpers: `hv_gic_send_msi(address, intid)` ("Use the address of `HV_GIC_REG_GICM_SET_SPI_NSR` in the MSI frame"), `hv_gic_get/set_msi_reg`, `hv_gic_set_spi(intid, level)` for wired SPIs (rejected inside the MSI range), `hv_gic_get_intid(HV_GIC_INT_…)` for the framework-reserved INTIDs (23 PMU, 25 maintenance, 26 EL2 phys timer, 27 EL1 virt timer, 30 EL1 phys timer).
- Header contract: "GIC MSI support is only provided if both an MSI region base address is configured and an MSI interrupt range is set."

### 2.4 Does Windows ARM64 support GICv2m MSI Frames via ACPI MADT type 0xD?

**Yes.** Two independent confirmations: (a) a WinDbg `!mapic` dump of a physical Windows-on-ARM machine (Surface Pro, Hyper-V root partition, OEMID `VRTUAL`) shows the MADT contains GICD(v3) + GICC + GICR + a **GIC MSI Frame (type 0xD)** and **no ITS entry** — the running kernel's HAL consumes it (McGarr, 2026-01-02); (b) QEMU 11.x added the v2m-for-HVF/WHPX default specifically so Windows boots with the in-kernel vGIC (qemu-arm 2025-09/11 series). **Recommended V4 design: HVF MSI frame + MADT type 0xD entry; no ITS, no IORT ID mappings (emit a minimal IORT for safety).**

---

## 3. Devices Windows 11 ARM64 Setup needs (in-box drivers)

| Subsystem | Requirement | Notes |
|---|---|---|
| **Display** | **GOP framebuffer from UEFI is sufficient for Setup** and even for the installed OS's basic display. Windows boots via the EFI framebuffer ("Microsoft Basic Display Driver"); without any framebuffer the VM dies ~3.5 s in ("Windows doesn't boot blind" — mustafaakin, Windows-on-tart). Two options with stock ArmVirtQemu: **ramfb** (fw_cfg file `etc/ramfb`, `QemuRamfbDxe` — comes free with the fw_cfg you build for ACPI) or **virtio-gpu-pci** (ArmVirtQemu ships `VirtioGpuDxe`, so the firmware provides GOP; Windows later gets 3D only via the virtio-gpu driver, which is not needed for Setup). QEMU `virt` has no QXL; use ≥1024×768 for comfortable Setup resolution. **UNVERIFIED** whether the Alpine `aavmf` build includes VirtioGpuDxe — check the FV; ramfb is the safe route |
| **Input** | **xHCI + USB HID**. Windows ARM64 has in-box `usbxhci`, `hidusb/kbdhid/mouhid`. No PS/2 exists on ARM64 Windows (and QEMU `virt` has no i8042). Emulate `qemu-xhci` + `usb-kbd` + **`usb-tablet`** (absolute pointer is needed for a usable OOBE/mouse; relative-only mice are painful). **virtio-input is not an alternative** for Setup: it needs the virtio-win input driver (**UNVERIFIED** whether recent virtio-win ships an ARM64 input driver; historically it does not) |
| **Disk** | **NVMe namespace** (`stornvme`, in-box, Windows-standard). virtio-blk needs viostor (virtio-win ARM64 builds exist since 0.1.164) — workable but adds a driver step to Setup (driver-load via "Load driver") |
| **Install media** | USB mass-storage BOT on the xHCI controller (in-box `usbstor`; Windows ARM64 ISO contents, incl. UDF, read fine — this is the standard QEMU/UTM recipe; UTM logs show BdsDxe booting "UEFI QEMU QEMU USB HARDDRIVE"), or **a second NVMe namespace** holding the ISO contents (WinPE can run `setup.exe` from any volume). CD-over-USB-BOT (`usb-storage` cd) also works with `usbstor` |
| **TPM 2.0** | Setup's compatibility scan hard-blocks without it. Either expose a CRB TPM 2.0 (swtpm; `tpm-crb`, TPM2 table + `_HID "MSFT0101"`) or bypass via registry `HKLM\SYSTEM\Setup\LabConfig` `BypassTPMCheck=1`, `BypassSecureBootCheck=1`, `BypassRAMCheck=1` (Shift+F10 → regedit). Verified working on ARM64 (Vogtinator; UTM docs). Note Secure Boot needs only to be *capable*; stock ArmVirtQemu (non-SB) passes the check |
| **RTC** | **UEFI runtime `GetTime` (PL031-backed) is enough for Setup**: the loader seeds the clock from firmware time. Windows will not read PL031 after boot (no ACPI device is needed; QEMU `virt` exposes none and Windows works). For nicer OS-level wall-clock behaviour, optionally add an ACPI000E "Time and Alarm" device — not needed for V4 |
| **SBSA watchdog** | **Not needed** (§1.4). Windows Setup does not require a watchdog |
| **CPU count** | **≥ 2 vCPUs**: Windows 11's stated minimum is "2 or more cores", and Microsoft's VM requirements page repeats it; with 1 vCPU Setup fails the CPU check (a `BypassCPUCheck` exists, but 2 vCPUs is trivial). Also give ≥4 GB RAM (or `BypassRAMCheck`) and ≥64 GB disk |
| **Network** | Not needed for the first Setup screen. Needed to finish OOBE: Home always requires internet+MSA; since build 25931 apparently OOBE generally requires a network connection (Vogtinator). Plan virtio-net + NetKVM (virtio-win ARM64) or `OOBE\BYPASSNRO` |

---

## 4. Multi-CPU on HVF (PSCI CPU_ON)

**Contract.** Windows starts secondaries with PSCI `CPU_ON` (function ID `0xC4000003` via HVC, because FADT `PSCI_USE_HVC`). Caller: x1 = target MPIDR (must match the GICC MPIDR in MADT), x2 = entry point, x3 = context ID. The VMM:

1. **Create every vCPU up front, at VM init, each from its own dedicated host thread.** HVF: `hv_vcpu_create` must be called on the thread that runs it; "once the virtual machine vcpus are running, its topology is considered final. Destroy vcpus only when you are tearing down" (`hv_gic
(continuing §4 from the cut-off)

1. **Create every vCPU up front, at VM init, each from its own dedicated host thread.** `hv_gic_create()` must be called after `hv_vm_create` but **before any vCPU exists**; "once the virtual machine vcpus are running, its topology is considered final. Destroy vcpus only when you are tearing down the virtual machine" (`hv_gic.h`). One `hv_vcpu_t` per host thread; every later call on it (`hv_vcpu_run`, redistributor/ICC accessors) must come from that same owning thread.
2. **Set `MPIDR_EL1` before first run, before anything GIC-related.** `hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, mpidr)`. The redistributor→vCPU binding is affinity-based: `hv_gic_get_redistributor_base(vcpu, &addr)` is only valid "after the affinity of the given vCPU has been set in its MPIDR_EL1" (`hv_gic.h`). Use simple unique values (Aff0 = 0..N−1, Aff1 = 0, Aff3 = 0 — Aff3 lives in bits [39:32], must be 0), and put **exactly these values** in the MADT GICC entries. Windows passes its own target MPIDR in `CPU_ON` x1 and expects a match.
3. **Publish a GICR range that matches reality.** HVF places one redistributor per vCPU contiguously — "two 64 kilobyte frames per vCPU" (`hv_gic_parameters.h`), i.e. 0x20000 each — inside the region you configured at 0x0A00_0000. MADT GICR Discovery Range Length = 0x20000 × N. Our 32 MiB region is plenty (up to 256 vCPUs).
4. **PSCI CPU_ON state machine.** Function ID `0xC4000003` (HVC, 64-bit convention). Args: x1 = target MPIDR, x2 = entry PA, x3 = context_id. On receipt: mark the vCPU "on", set PC = x2, **x0 = x3 (context_id lands in x0 of the woken core)**, PSTATE = EL1h with DAIF masked, then release the parked thread. Return codes (PSCI 0.2): SUCCESS 0, NOT_SUPPORTED −1, ALREADY_ON −2, DENIED −3, INVALID_PARAMETERS −4. CPU_ON targeting the boot CPU or an already-on core → −2; unknown MPIDR → −4. Persist the returned per-vCPU state so `MIGRATE_INFO_TYPE`/`PSCI_FEATURES` and repeated ON behave.
5. **Parking model for "off" and idle.** HVF has no powered-off state: create the thread at boot but keep it blocked on a condition variable until first CPU_ON. For a turned-off secondary (Windows rarely uses CPU_OFF except halt/shutdown), park again and refuse further `hv_vcpu_run`.
6. **WFI must actually block, or you burn a host core.** `hv_vcpu_run` returns a WFI exit; the naive "just continue" loop pegs a host thread at ~100% (exactly the signature seen in UTM #7648: one vCPU at 99.5% while wedged). Park the thread on the condvar and wake it when: a device raises an SPI targeting it (`hv_gic_set_spi` path), an MSI lands (v2m frame), an SGI is sent, or the vtimer fires (`HV_EXIT_REASON_VTIMER_ACTIVATED`; after this exit the timer is auto-masked and you must call `hv_vcpu_set_vtimer_mask` appropriately before re-running — `hv_vcpu.h`). Note `hv_vcpu_set_pending_interrupt` is expected to be called **before every `hv_vcpu_run`** (`hv_vcpu.h`); with the GIC device, SPI/LPI delivery goes through the vGIC, and per-vCPU wake logic remains the VMM's job.
7. **Pitfalls.**
   - Migrating a vCPU across host threads is illegal — pin each thread (and on big.LITTLE Apple Silicon, pin to P-cores so ID/MIDR values don't vary between vCPUs; heterogeneous hosts breaking Windows boot is documented on RK3588 KVM). **UNVERIFIED** whether HVF presents a stable virtualized MIDR regardless of host core.
   - MADT GICC order should be UID 0,1,2…; SBBR recommends ordering by cluster, but for a flat 2–4 vCPU VM any consistent order works.
   - Keep the boot CPU out of `CPU_ON`'s on-list at start; only secondaries start parked.
   - The vtimer is per-vCPU (`hv_vcpu_set_vtimer_offset`); make sure all vCPUs see a consistent counter base, and don't clear another vCPU's timer mask from a foreign thread.

---

## 5. Known practical issues running Windows 11 ARM on QEMU+HVF (that our VMM will also hit)

1. **Generic-timer frequency.** QEMU's HVF backend read the host `CNTFRQ_EL0` too late and built timers at the wrong frequency — "timer running at 24 MHz but QEMU timer at 1 GHz, ~70× slower" on M1 — fixed by the 2025-07/2026-01 series (`target/arm/hvf/hvf.c`, patchew `20260112103034.65310-1-philmd@linaro.org`). On Apple M3/M4 there is a separate wart: host apps can see a *scaled* 1 GHz counter while VMs get the raw frequency (`target/arm: hvf: add timer frequency note`, qemu-devel 2025-07). For our VMM: the guest reads `CNTFRQ_EL0` and the vtimer ticks at whatever HVF gives — do not assume 62.5 MHz or 1 GHz anywhere in VMM code; derive every host-side timeout from the same source, and let GTDT/ACPI carry no frequency (ACPI has none — Windows reads the register). **UNVERIFIED** whether `CNTFRQ_EL0` is guest-writable under HVF via `hv_vcpu_set_sys_reg`; if not, the host value is what Windows sees (any consistent value boots).
2. **PMU.** This is the big one. Per `hv_vm_config.h`: with **EL2 disabled**, every guest PMU register access traps out to the VMM ("Trapped MSR, MRS, or System Instruction" exits) — a VMM that ignores or UNDEFs them hangs Windows: on Apple Virtualization.framework, Windows ARM64 without PMU emulation "sits with one vCPU at 100% forever" until the private `_setPerformanceMonitoringUnitEmulationEnabled(true)` API is enabled (mustafaakin, Windows-on-tart). With **EL2 enabled**, HVF itself emulates the PMU according to `ID_AA64DFR0_EL1.PMUVer` (PMUVer 0/invalid → UNDEF injected to guest; valid → framework-emulated; the ID register is writable via `hv_vcpu_set_sys_reg`). Options for V4: (a) enable EL2 in the VM config and set a valid PMUVer, or (b) keep EL2 off and emulate a minimal PMU in the trap handler (counters read 0, PMU PPI 23 wired via `hv_gic_get_intid(HV_GIC_INT_PERFORMANCE_MONITOR)`). Windows demonstrably reads the GICC "Perf Interrupt" GSIV 23 (McGarr's `!mapic`: Perf Interrupt GSI 0x17), so keep that field nonzero and consistent. Which option QEMU/HVF currently uses for `-cpu host,pmu=on`: **UNVERIFIED**.
3. **System-register / cache-maintenance traps.** Guests issue DC ZVA, DC IVAC/CIVAC at EL1; mishandled traps under HVF have produced QEMU assertion crashes (`Assertion failed: (isv), function hv_vcpu_exec` — UTM #6919, host-side; also a purple-screen host panic report on M2) and the QEMU 11.1.3 `hvf_arch_init_vcpu` assertion with `-cpu cortex-a57`. Decide policy up front: satisfy, inject UNDEF, or advance PC past each trapped instruction, and log every unhandled system register (the V3 exit taxonomy already distinguishes data aborts/HVC/system registers — extend the system-register path with a decode table).
4. **ID registers.** HVF surfaces host feature registers; a bare VMM should sanitize them per vCPU (`hv_vcpu_set_sys_reg` on `ID_AA64PFR0/1`, `ID_AA64DFR0`, `ID_AA64ISAR0/1`, `MIDR_EL1`, `CTR_EL0`…): hide SVE/SME (no vector support in HVF guests anyway), decide PMUVer, and make them **identical across vCPUs**. Windows feature probes at boot; inconsistent values across processors are a known real-machine failure class. Exact set Windows tolerates: **UNVERIFIED** (empirically: hide what you don't emulate).
5. **HVF maturity for Windows specifically.** QEMU+HVF could not boot Windows 11 ARM at all until ~8.0 (qemu issue #797). Current open failures that likely apply to any minimal VMM on the same substrate: install hangs at "starting BootXXXX" on the first guest-initiated reboot (UTM #7850, M4 Max / QEMU 10.0/11.1.3, reproducible across media/GPU/TPM permutations; identical symptom reported on aarch64 KVM — dockur/windows #1548 — so this one is probably a warm-reset/edk2 interaction rather than hvf-specific), and "Windows 11 ARM VM hangs on restart" (UTM #7648, serial shows the *next* firmware boot dying before any BdsDxe output, one vCPU spinning). Practical implication for V4: treat **warm reset (EFI `ResetSystem` → PSCI SYSTEM_RESET)** as first-class from day one — full re-init of the GIC (`hv_gic_reset`), vCPUs, timers, and devices — rather than the V3 "exit the process" behaviour, or Windows Setup's phase-2 reboot will wedge.
6. **Windows-side gotchas with no VMM fix.** PL011 is unusable as a Windows COM port (no in-box driver; SPCR won't help; FTDI-serial is the community workaround — Vogtinator). OOBE since build 25931 wants a network to finish. virtio-blk/viostor works but is the slowest storage path (~1 GB/s vs several GB/s for Linux guests on the same device on tart). Windows 11 Home wants internet + MSA. All ARM64 ISOs need the ARM64 build of the media.
7. **Scale up the boring knobs.** V3 runs 128 MiB of RAM; Windows 11 wants **≥4 GB** (Setup enforces 4 GB unless bypassed) and ≥64 GB disk. 2 vCPUs minimum (§3). Expect the CFI-flash data-abort storm from V3 to be irrelevant at that scale, but plan for Windows Setup's much heavier MMIO/ECAM traffic — implement BAR caching in the PCIe model, not passthrough reads per access.

---

## 6. V4 build order implied by all of the above

1. fw_cfg (MMIO + DMA) → `etc/table-loader` + blobs (RSDP/XSDT/FADT/DSDT/MADT/GTDT/MCFG + optional SPCR/DBG2/minimal IORT) → confirm Windows-loader-visible RSDP via edk2 (same stock ArmVirtQemu binary; no firmware rebuild).
2. GIC MSI config (region + INTID range) + MADT type 0xD; keep wired SPIs 1–2 (PL011/PL031) and PCIe INTx GSIs 35–38 out of the MSI range.
3. PMU decision (EL2 + PMUVer, or trap-handler emulation) — do this *before* the first Windows boot attempt, or you will waste days on a 100%-CPU hang.
4. Multi-CPU: per-thread vCPUs, MPIDR discipline, parked-thread CPU_ON, blocking WFI.
5. ramfb (`etc/ramfb`) for GOP.
6. xHCI + usb-kbd + usb-tablet + usb-storage (or NVMe namespace #2) for media; NVMe namespace #1 for the target disk.
7. TPM2 table + swtpm CRB *or* document the LabConfig bypass as the default path.
8. Warm reset (SYSTEM_RESET → full device/vCPU/GIC re-init) — required to survive Setup's mid-install reboot, per UTM #7648/#7850.

### Consolidated UNVERIFIED list (everything marked inline, collected)

- Exact GTDT trigger/Always-on flag bit encodings for the EL1 entries (re-check ACPI 6.5 §5.2.24 at implementation time).
- Whether Windows reads GICM_TYPER or only the MADT MSI Frame fields for v2m (provide both, consistent).
- Whether Windows tolerates a fully absent IORT (QEMU's degenerate one-RC IORT is the tested shape).
- PPTT strictly optional (inferred from QEMU version history; not directly tested on Windows 11 ARM64).
- Whether `stornvme` starts an INTx-only NVMe controller (architecture says MSI/MSI-X mandatory for NVMe; plan on MSI).
- Driver-by-driver ARM64 INTx regression data for `usbxhci`/`usbstor` (boot evidence only).
- Whether the Alpine `aavmf` FV includes VirtioGpuDxe (ramfb path recommended regardless).
- Whether virtio-win ships an ARM64 virtio-input driver (irrelevant if you use USB HID).
- Whether `CNTFRQ_EL0` is guest-writable under HVF; whether HVF presents a stable MIDR across host core types.
- Which PMU route (EL2 emulation vs manual trap handling) QEMU/HVF currently uses for Windows guests.
- The exact set of ID/feature register values Windows 11 ARM64 requires vs merely reads.
- HVF MSI region size/alignment values (query at runtime via `hv_gic_get_msi_region_size`/`_base_alignment`; no published constants).
- Whether any WinPE/Windows ARM64 build consumes SPCR at all.

**Key citation paths:** `Hypervisor.framework/Headers/{hv_gic.h, hv_gic_config.h, hv_gic_parameters.h, hv_gic_types.h, hv_vm_config.h, hv_vcpu.h}` (macOS 15.0+); QEMU `hw/arm/virt-acpi-build.c`, `hw/arm/virt.c`, `hw/pci-host/gpex-acpi.c`, `include/hw/arm/bsa.h`, `target/arm/hvf/hvf.c`, `hw/acpi/bios-linker-loader.c`; edk2 `OvmfPkg/AcpiPlatformDxe`; Microsoft Learn — "ACPI System Description Tables", "Summary of ACPI Support in Windows", "Hardware Requirements for SoC-based Platforms", "Windows 11 requirements"; Arm SBBR DEN0044G §8; ACPI 6.5 §5.2.12.14–.18, §5.2.24; Connor McGarr, "Windows ARM64 Internals: Pardon The Interruption!" (2026-01-02); mustafaakin.dev (Windows on tart); QEMU mailing lists 2025-07 (timer freq), 2025-09/11 (GICv2m-for-HVF/WHPX, vGIC series); UTM issues #6919, #7648, #7850; qemu issue #797; dockur/windows #1548; Vogtinator's Win11-ARM-on-QEMU guide.

(continuing §4 from the cut-off)

1. **Create every vCPU up front, at VM init, each from its own dedicated host thread.** `hv_gic_create()` must be called after `hv_vm_create` but **before any vCPU exists**; "once the virtual machine vcpus are running, its topology is considered final. Destroy vcpus only when you are tearing down the virtual machine" (`hv_gic.h`). One `hv_vcpu_t` per host thread; every later call on it (`hv_vcpu_run`, redistributor/ICC accessors) must come from that same owning thread.
2. **Set `MPIDR_EL1` before first run, before anything GIC-related.** `hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, mpidr)`. The redistributor→vCPU binding is affinity-based: `hv_gic_get_redistributor_base(vcpu, &addr)` is only valid "after the affinity of the given vCPU has been set in its MPIDR_EL1" (`hv_gic.h`). Use simple unique values (Aff0 = 0..N−1, Aff1 = 0, Aff3 = 0 — Aff3 lives in bits [39:32], must be 0), and put **exactly these values** in the MADT GICC entries. Windows passes its own target MPIDR in `CPU_ON` x1 and expects a match.
3. **Publish a GICR range that matches reality.** HVF places one redistributor per vCPU contiguously — "two 64 kilobyte frames per vCPU" (`hv_gic_parameters.h`), i.e. 0x20000 each — inside the region you configured at 0x0A00_0000. MADT GICR Discovery Range Length = 0x20000 × N. Our 32 MiB region is plenty (up to 256 vCPUs).
4. **PSCI CPU_ON state machine.** Function ID `0xC4000003` (HVC, 64-bit convention). Args: x1 = target MPIDR, x2 = entry PA, x3 = context_id. On receipt: mark the vCPU "on", set PC = x2, **x0 = x3 (context_id lands in x0 of the woken core)**, PSTATE = EL1h with DAIF masked, then release the parked thread. Return codes (PSCI 0.2): SUCCESS 0, NOT_SUPPORTED −1, ALREADY_ON −2, DENIED −3, INVALID_PARAMETERS −4. CPU_ON targeting the boot CPU or an already-on core → −2; unknown MPIDR → −4. Persist the returned per-vCPU state so `MIGRATE_INFO_TYPE`/`PSCI_FEATURES` and repeated ON behave.
5. **Parking model for "off" and idle.** HVF has no powered-off state: create the thread at boot but keep it blocked on a condition variable until first CPU_ON. For a turned-off secondary (Windows rarely uses CPU_OFF except halt/shutdown), park again and refuse further `hv_vcpu_run`.
6. **WFI must actually block, or you burn a host core.** `hv_vcpu_run` returns a WFI exit; the naive "just continue" loop pegs a host thread at ~100% (exactly the signature seen in UTM #7648: one vCPU at 99.5% while wedged). Park the thread on the condvar and wake it when: a device raises an SPI targeting it (`hv_gic_set_spi` path), an MSI lands (v2m frame), an SGI is sent, or the vtimer fires (`HV_EXIT_REASON_VTIMER_ACTIVATED`; after this exit the timer is auto-masked and you must call `hv_vcpu_set_vtimer_mask` appropriately before re-running — `hv_vcpu.h`). Note `hv_vcpu_set_pending_interrupt` is expected to be called **before every `hv_vcpu_run`** (`hv_vcpu.h`); with the GIC device, SPI/LPI delivery goes through the vGIC, and per-vCPU wake logic remains the VMM's job.
7. **Pitfalls.**
   - Migrating a vCPU across host threads is illegal — pin each thread (and on big.LITTLE Apple Silicon, pin to P-cores so ID/MIDR values don't vary between vCPUs; heterogeneous hosts breaking Windows boot is documented on RK3588 KVM). **UNVERIFIED** whether HVF presents a stable virtualized MIDR regardless of host core.
   - MADT GICC order should be UID 0,1,2…; SBBR recommends ordering by cluster, but for a flat 2–4 vCPU VM any consistent order works.
   - Keep the boot CPU out of `CPU_ON`'s on-list at start; only secondaries start parked.
   - The vtimer is per-vCPU (`hv_vcpu_set_vtimer_offset`); make sure all vCPUs see a consistent counter base, and don't clear another vCPU's timer mask from a foreign thread.

---

## 5. Known practical issues running Windows 11 ARM on QEMU+HVF (that our VMM will also hit)

1. **Generic-timer frequency.** QEMU's HVF backend read the host `CNTFRQ_EL0` too late and built timers at the wrong frequency — "timer running at 24 MHz but QEMU timer at 1 GHz, ~70× slower" on M1 — fixed by the 2025-07/2026-01 series (`target/arm/hvf/hvf.c`, patchew `20260112103034.65310-1-philmd@linaro.org`). On Apple M3/M4 there is a separate wart: host apps can see a *scaled* 1 GHz counter while VMs get the raw frequency (`target/arm: hvf: add timer frequency note`, qemu-devel 2025-07). For our VMM: the guest reads `CNTFRQ_EL0` and the vtimer ticks at whatever HVF gives — do not assume 62.5 MHz or 1 GHz anywhere in VMM code; derive every host-side timeout from the same source, and let GTDT/ACPI carry no frequency (ACPI has none — Windows reads the register). **UNVERIFIED** whether `CNTFRQ_EL0` is guest-writable under HVF via `hv_vcpu_set_sys_reg`; if not, the host value is what Windows sees (any consistent value boots).
2. **PMU.** This is the big one. Per `hv_vm_config.h`: with **EL2 disabled**, every guest PMU register access traps out to the VMM ("Trapped MSR, MRS, or System Instruction" exits) — a VMM that ignores or UNDEFs them hangs Windows: on Apple Virtualization.framework, Windows ARM64 without PMU emulation "sits with one vCPU at 100% forever" until the private `_setPerformanceMonitoringUnitEmulationEnabled(true)` API is enabled (mustafaakin, Windows-on-tart). With **EL2 enabled**, HVF itself emulates the PMU according to `ID_AA64DFR0_EL1.PMUVer` (PMUVer 0/invalid → UNDEF injected to guest; valid → framework-emulated; the ID register is writable via `hv_vcpu_set_sys_reg`). Options for V4: (a) enable EL2 in the VM config and set a valid PMUVer, or (b) keep EL2 off and emulate a minimal PMU in the trap handler (counters read 0, PMU PPI 23 wired via `hv_gic_get_intid(HV_GIC_INT_PERFORMANCE_MONITOR)`). Windows demonstrably reads the GICC "Perf Interrupt" GSIV 23 (McGarr's `!mapic`: Perf Interrupt GSI 0x17), so keep that field nonzero and consistent. Which option QEMU/HVF currently uses for `-cpu host,pmu=on`: **UNVERIFIED**.
3. **System-register / cache-maintenance traps.** Guests issue DC ZVA, DC IVAC/CIVAC at EL1; mishandled traps under HVF have produced QEMU assertion crashes (`Assertion failed: (isv), function hv_vcpu_exec` — UTM #6919, host-side; also a purple-screen host panic report on M2) and the QEMU 11.1.3 `hvf_arch_init_vcpu` assertion with `-cpu cortex-a57`. Decide policy up front: satisfy, inject UNDEF, or advance PC past each trapped instruction, and log every unhandled system register (the V3 exit taxonomy already distinguishes data aborts/HVC/system registers — extend the system-register path with a decode table).
4. **ID registers.** HVF surfaces host feature registers; a bare VMM should sanitize them per vCPU (`hv_vcpu_set_sys_reg` on `ID_AA64PFR0/1`, `ID_AA64DFR0`, `ID_AA64ISAR0/1`, `MIDR_EL1`, `CTR_EL0`…): hide SVE/SME (no vector support in HVF guests anyway), decide PMUVer, and make them **identical across vCPUs**. Windows feature probes at boot; inconsistent values across processors are a known real-machine failure class. Exact set Windows tolerates: **UNVERIFIED** (empirically: hide what you don't emulate).
5. **HVF maturity for Windows specifically.** QEMU+HVF could not boot Windows 11 ARM at all until ~8.0 (qemu issue #797). Current open failures that likely apply to any minimal VMM on the same substrate: install hangs at "starting BootXXXX" on the first guest-initiated reboot (UTM #7850, M4 Max / QEMU 10.0/11.1.3, reproducible across media/GPU/TPM permutations; identical symptom reported on aarch64 KVM — dockur/windows #1548 — so this one is probably a warm-reset/edk2 interaction rather than hvf-specific), and "Windows 11 ARM VM hangs on restart" (UTM #7648, serial shows the *next* firmware boot dying before any BdsDxe output, one vCPU spinning). Practical implication for V4: treat **warm reset (EFI `ResetSystem` → PSCI SYSTEM_RESET)** as first-class from day one — full re-init of the GIC (`hv_gic_reset`), vCPUs, timers, and devices — rather than the V3 "exit the process" behaviour, or Windows Setup's phase-2 reboot will wedge.
6. **Windows-side gotchas with no VMM fix.** PL011 is unusable as a Windows COM port (no in-box driver; SPCR won't help; FTDI-serial is the community workaround — Vogtinator). OOBE since build 25931 wants a network to finish. virtio-blk/viostor works but is the slowest storage path (~1 GB/s vs several GB/s for Linux guests on the same device on tart). Windows 11 Home wants internet + MSA. All ARM64 ISOs need the ARM64 build of the media.
7. **Scale up the boring knobs.** V3 runs 128 MiB of RAM; Windows 11 wants **≥4 GB** (Setup enforces 4 GB unless bypassed) and ≥64 GB disk. 2 vCPUs minimum (§3). Expect the CFI-flash data-abort storm from V3 to be irrelevant at that scale, but plan for Windows Setup's much heavier MMIO/ECAM traffic — implement BAR caching in the PCIe model, not passthrough reads per access.

---

## 6. V4 build order implied by all of the above

1. fw_cfg (MMIO + DMA) → `etc/table-loader` + blobs (RSDP/XSDT/FADT/DSDT/MADT/GTDT/MCFG + optional SPCR/DBG2/minimal IORT) → confirm Windows-loader-visible RSDP via edk2 (same stock ArmVirtQemu binary; no firmware rebuild).
2. GIC MSI config (region + INTID range) + MADT type 0xD; keep wired SPIs 1–2 (PL011/PL031) and PCIe INTx GSIs 35–38 out of the MSI range.
3. PMU decision (EL2 + PMUVer, or trap-handler emulation) — do this *before* the first Windows boot attempt, or you will waste days on a 100%-CPU hang.
4. Multi-CPU: per-thread vCPUs, MPIDR discipline, parked-thread CPU_ON, blocking WFI.
5. ramfb (`etc/ramfb`) for GOP.
6. xHCI + usb-kbd + usb-tablet + usb-storage (or NVMe namespace #2) for media; NVMe namespace #1 for the target disk.
7. TPM2 table + swtpm CRB *or* document the LabConfig bypass as the default path.
8. Warm reset (SYSTEM_RESET → full device/vCPU/GIC re-init) — required to survive Setup's mid-install reboot, per UTM #7648/#7850.

### Consolidated UNVERIFIED list (everything marked inline, collected)

- Exact GTDT trigger/Always-on flag bit encodings for the EL1 entries (re-check ACPI 6.5 §5.2.24 at implementation time).
- Whether Windows reads GICM_TYPER or only the MADT MSI Frame fields for v2m (provide both, consistent).
- Whether Windows tolerates a fully absent IORT (QEMU's degenerate one-RC IORT is the tested shape).
- PPTT strictly optional (inferred from QEMU version history; not directly tested on Windows 11 ARM64).
- Whether `stornvme` starts an INTx-only NVMe controller (architecture says MSI/MSI-X mandatory for NVMe; plan on MSI).
- Driver-by-driver ARM64 INTx regression data for `usbxhci`/`usbstor` (boot evidence only).
- Whether the Alpine `aavmf` FV includes VirtioGpuDxe (ramfb path recommended regardless).
- Whether virtio-win ships an ARM64 virtio-input driver (irrelevant if you use USB HID).
- Whether `CNTFRQ_EL0` is guest-writable under HVF; whether HVF presents a stable MIDR across host core types.
- Which PMU route (EL2 emulation vs manual trap handling) QEMU/HVF currently uses for Windows guests.
- The exact set of ID/feature register values Windows 11 ARM64 requires vs merely reads.
- HVF MSI region size/alignment values (query at runtime via `hv_gic_get_msi_region_size`/`_base_alignment`; no published constants).
- Whether any WinPE/Windows ARM64 build consumes SPCR at all.

**Key citation paths:** `Hypervisor.framework/Headers/{hv_gic.h, hv_gic_config.h, hv_gic_parameters.h, hv_gic_types.h, hv_vm_config.h, hv_vcpu.h}` (macOS 15.0+); QEMU `hw/arm/virt-acpi-build.c`, `hw/arm/virt.c`, `hw/pci-host/gpex-acpi.c`, `include/hw/arm/bsa.h`, `target/arm/hvf/hvf.c`, `hw/acpi/bios-linker-loader.c`; edk2 `OvmfPkg/AcpiPlatformDxe`; Microsoft Learn — "ACPI System Description Tables", "Summary of ACPI Support in Windows", "Hardware Requirements for SoC-based Platforms", "Windows 11 requirements"; Arm SBBR DEN0044G §8; ACPI 6.5 §5.2.12.14–.18, §5.2.24; Connor McGarr, "Windows ARM64 Internals: Pardon The Interruption!" (2026-01-02); mustafaakin.dev (Windows on tart); QEMU mailing lists 2025-07 (timer freq), 2025-09/11 (GICv2m-for-HVF/WHPX, vGIC series); UTM issues #6919, #7648, #7850; qemu issue #797; dockur/windows #1548; Vogtinator's Win11-ARM-on-QEMU guide.
