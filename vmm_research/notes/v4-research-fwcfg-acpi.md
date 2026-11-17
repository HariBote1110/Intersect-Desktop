# 調査記録（原文）: V4 — fw_cfg・ACPI loader・ramfb・SMBIOS

GLM 5.3 による 2026-11-17 の調査（英語のまま保存）。設計への要約は v4-design.md。

# fw_cfg / ACPI / ramfb / SMBIOS requirements for ArmVirtQemu (edk2-stable202605) on the Intersect VMM

**Sources verified this session** (fetched, not from memory): QEMU `docs/specs/fw_cfg.rst` (v10.0.0), edk2 `OvmfPkg/Library/QemuFwCfgLib/QemuFwCfgLib.c` @ `edk2-stable202605`, edk2 `ArmVirtPkg/ArmVirtQemu.dsc` @ `edk2-stable202605`, edk2 `OvmfPkg/Include/IndustryStandard/QemuLoader.h` (master), edk2 `OvmfPkg/Library/AcpiPlatformLib/QemuFwCfgAcpi.c` (master, via search excerpts), edk2 `OvmfPkg/QemuRamfbDxe/QemuRamfb.c` (master), QEMU `hw/display/ramfb.c` (master), QEMU `hw/acpi/bios-linker-loader.c` (v8.2.2, via search excerpts), and the 2013 QEMU/edk2 design mail ("download ACPI tables from QEMU", qemu-devel msg203041). Everything not covered by these is marked **UNVERIFIED**.

---

## 1. fw_cfg MMIO as consumed by ArmVirtQemu

### Hardware interface (per QEMU `docs/specs/fw_cfg.rst`, "Arm" section)

| Register | Offset | Width | Endianness | Behaviour |
|---|---|---|---|---|
| Data | base + 0 | 8/16/32/64-bit | byte-stream ("string-preserving") | Reads return the next N bytes of the selected item; each access advances the offset by N. Past end of item: reads return 0x00. |
| Selector | base + 8 | 16-bit | **big-endian** | Write-only. Writing resets the data offset to 0. Bit14 = legacy write-enable (obsolete), bit15 = arch-specific. |
| DMA address | base + 16 | 64-bit | **big-endian** | Reads as `0x51454d5520434647` ("QEMU CFG") when DMA present. Any write triggers one operation; reads 0 at startup and after completion. Because the register is BE, the low half sits at register offset +4. |

- **DT node**: `compatible = "qemu,fw-cfg-mmio"`; `reg = <base size>` where size is 0x18 (24 bytes) on current QEMU; `dma-coherent` is added by QEMU when DMA is enabled (**UNVERIFIED**: exact node construction in `hw/arm/virt.c`; conventional QEMU Arm virt base is **0x0902_0000**, **UNVERIFIED** this session). There is no standard binding; this is a QEMU-defined node that edk2's MMIO fw_cfg library instances scan for (ArmVirtQemu.dsc @ stable202605 uses `QemuFwCfgMmioPeiLib.inf` (PEI) and `QemuFwCfgMmioDxeLib.inf` (DXE) — verified). Exact discovery mechanism (DTB scan in PEI via `PcdDeviceTreeInitialBaseAddress`, HOB/DT in DXE) is **UNVERIFIED**; the safe requirement is: emit the node with `reg` covering 0x18 bytes.
- **Signature** (selector 0x0000): 4 bytes read `"QEMU"` (0x51 0x45 0x4D 0x55). edk2 probes this for availability.
- **Feature bitmap** (selector 0x0001): 32-bit, **little-endian** (the one LE item in the device). Bit 0 = traditional interface, bit 1 = DMA. QEMU reports 3 when DMA is on.
- **File directory** (selector 0x0019): `u32 count` big-endian, then `count` entries of **64 bytes each**: `u32 size` (BE), `u16 selector` (BE), `u16 reserved`, `char name[56]` NUL-padded. File items get selectors starting at 0x0020 (`FW_CFG_FILE_FIRST`). Verified consumer code: `QemuFwCfgFindFile()` in `OvmfPkg/Library/QemuFwCfgLib/QemuFwCfgLib.c` reads count BE32, then per entry size BE32 / select BE16 / reserved / 56-byte name, `AsciiStrCmp` match, returns the byte-swapped selector and size.
- **DMA access structure** (`FWCfgDmaAccess`, 16 bytes in *guest RAM*, all fields **big-endian**): `u32 control`, `u32 length`, `u64 address` (address at struct offset 8). Control bits: bit0 ERROR (device sets on failure), bit1 READ (copy `length` bytes item→guest RAM at `address`), bit2 SKIP (advance item offset by `length`), bit3 SELECT (upper 16 bits of control = selector, same effect as writing the selector register), bit4 WRITE (copy guest RAM→item; read-only items reject with ERROR). **Completion semantics**: after the device finishes it rewrites `control` in guest memory — all bits clear on success, bit0 set on failure; the address register reads 0 at startup and after an operation. QEMU's implementation is synchronous.

### What edk2 actually requires (verified in `QemuFwCfgLib.c` @ stable202605)

- **Reads**: `InternalQemuFwCfgReadBytes` uses DMA (`FW_CFG_DMA_CTL_READ`) **only if** `InternalQemuFwCfgDmaIsAvailable()` and size ≤ 4 GiB; otherwise it falls back to `IoReadFifo8` on the data register — in the MMIO instances that is byte-wise MMIO reads at base+0. **DMA is optional for all read paths**, including `QemuFwCfgFindFile` and the ACPI download. Without the DMA bit, 8-bit data-register reads must be sufficient (support 8/16/32/64 anyway; stream semantics make them equivalent).
- **Writes**: `QemuFwCfgWriteBytes` uses DMA when available, else falls back to data-register writes — which QEMU (v2.4+) ignores. So for **ramfb** (which writes `etc/ramfb` through this API) you either implement DMA WRITE, or you deliberately honour data-register byte writes (an edk2-compatible deviation from QEMU). DMA is the clean path.
- **Skip**: DMA `FW_CFG_DMA_CTL_SKIP` when available, else chunked 256-byte discarded reads. SKIP support is therefore optional.
- Not required by edk2: WRITE_POINTER processing needs DMA writes only if you emit WRITE_POINTER commands (you don't need any — see §2).
- The stable202605 `QemuFwCfgLib.c` also contains a "cache" layer (`QEMU_FW_CFG_WORK_AREA`, `InternalQemuFwCfgCache*`); on a normal ArmVirtQemu boot this is inactive and the direct MMIO/DMA path is used (**UNVERIFIED**: activation conditions; irrelevant as long as the device behaves per spec).

**Minimum viable device**: signature "QEMU", BE16 selector at +8, byte-stream data at +0, correct file directory, feature bitmap (bit0 set; bit1 set if you implement DMA — recommended, since DMA turns thousands of MMIO traps into one). ramfb additionally requires the DMA register or data-register writes.

---

## 2. The ACPI linker/loader (`etc/table-loader`)

### Command record format (verified: edk2 `OvmfPkg/Include/IndustryStandard/QemuLoader.h`; QEMU `hw/acpi/bios-linker-loader.c`. Byte-parity with stable202605 **UNVERIFIED** but this format has been frozen since 2017)

Each record is **128 bytes**: `u32 Type` (**little-endian**; all command fields are LE, unlike fw_cfg proper), then a 124-byte body padded with zeros.

| Type | Name | Fields (offsets within record body, after the 4-byte Type) |
|---|---|---|
| 1 | ALLOCATE | `char File[56]` (NUL-padded), `u32 Alignment` (power of two), `u8 Zone` (1 = HIGH, 2 = FSEG) |
| 2 | ADD_POINTER | `char PointerFile[56]` (dest), `char PointeeFile[56]` (src), `u32 PointerOffset`, `u8 PointerSize` (1/2/4/8) |
| 3 | ADD_CHECKSUM | `char File[56]`, `u32 ResultOffset`, `u32 Start`, `u32 Length` |
| 4 | WRITE_POINTER | `char PointerFile[56]` (writeable fw_cfg file), `char PointeeFile[56]`, `u32 PointerOffset`, `u32 PointeeOffset`, `u8 PointerSize` |

Semantics (spec-level):
- **ALLOCATE**: download the whole named fw_cfg file into freshly allocated guest memory, aligned to `Alignment`; record its base. Zone 2 (FSEG) is an x86-ism; edk2's DxeAcpiPlatformLib maps it to "restricted to 32-bit" allocations (on AArch64 both zones mean ordinary guest RAM; **UNVERIFIED**: exact 32-bit-restriction trigger — it scans 4-byte ADD_POINTERs, so use 8-byte pointers everywhere and it never engages). Each file must be ALLOCATEd exactly once, **before** any other command references it (QEMU even prepends alloc entries for that reason).
- **ADD_POINTER**: the LE integer of `PointerSize` bytes at `PointerOffset` in PointerFile's downloaded buffer (pre-seeded with a *relative* offset into PointeeFile) is incremented by PointeeFile's allocated base. This is how pointers are absolutised.
- **ADD_CHECKSUM**: compute the ACPI 8-bit checksum over `[Start, Start+Length)` in the file's buffer (the byte at `ResultOffset` must be 0 beforehand) and store it at `ResultOffset`, so the range sums to 0 mod 256.
- **WRITE_POINTER**: firmware DMA-writes `pointee_base + PointeeOffset` into the fw_cfg file PointerFile at PointerOffset (used by QEMU to learn placement, e.g. vmgenid). **Not needed for the minimal ACPI set** — omit entirely.

### How edk2 processes it (verified: `OvmfPkg/Library/AcpiPlatformLib/QemuFwCfgAcpi.c`, master; the stable202605 DSC maps `AcpiPlatformLib|OvmfPkg/Library/AcpiPlatformLib/DxeAcpiPlatformLib.inf`, so this is the operative file. **UNVERIFIED**: byte-parity of master vs stable202605)

1. `QemuFwCfgFindFile("etc/table-loader")` — **this name is hardcoded** and the file must exist; its size must be a multiple of 128. Read the whole script into RAM.
2. First pass, in order: ALLOCATE → ADD_POINTER → ADD_CHECKSUM → WRITE_POINTER, all against the tracked blobs. Any failure aborts everything.
3. Second pass: for each ADD_POINTER, follow the **patched pointer value** (now an absolute guest address); if the byte array at that address starts with an ACPI table signature and is **not RSDT/XSDT**, install it via `EFI_ACPI_TABLE_PROTOCOL->InstallAcpiTable` (dedup via a SeenPointers collection — **UNVERIFIED** exact key, expected to be the target address). RSDT/XSDT targets are skipped: the protocol builds RSDP/XSDT itself. This confirms the design (verified in Laszlo Ersek's 2013 design mail): **edk2 rebuilds RSDP/XSDT, handles FADT→DSDT/FACS linkage and all checksums; you only supply leaf tables plus the pointer commands.** Consequences: the RSDP blob's contents and the XSDT you emit are never installed — but their ADD_POINTER structure is what drives installation, so the XSDT-entry pointers double as the table manifest.

Files that must exist: `etc/table-loader` (hardcoded), plus every file your script ALLOCATEs — by QEMU convention `etc/acpi/rsdp` and `etc/acpi/tables` (names are opaque to edk2; keep the conventions).

### Minimal command sequence for RSDP → XSDT → {FADT → DSDT, MADT, GTDT, MCFG, SPCR}

Blob layout in `etc/acpi/tables` (concatenate, keep each table 8-byte aligned; record each `off(T)`): `XSDT | FADT | DSDT | MADT | GTDT | MCFG | SPCR`. `etc/acpi/rsdp`: 36-byte RSDP v2 ("RSD PTR ", checksum 0, OEM ID, rev 2, legacy RSDT field 0, length 36, XSDT field pre-seeded with 0, byte 32 checksum 0).

```
ALLOCATE     File="etc/acpi/rsdp"              Align=16 Zone=1(HIGH)
ALLOCATE     File="etc/acpi/tables"            Align=16 Zone=1(HIGH)

ADD_POINTER  dest="etc/acpi/rsdp"   src="etc/acpi/tables"  off=24  size=8      ; RSDP.XSDT → XSDT
ADD_CHECKSUM File="etc/acpi/rsdp"   Result=32 Start=0    Len=36               ; RSDP v2 checksum

; one per leaf table, patching the XSDT entry (entries begin at XSDT+36, 8 bytes each):
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → FADT
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → DSDT
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → MADT
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → GTDT
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → MCFG
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=36+8*i  size=8  ; → SPCR

; FADT→DSDT linkage (X_DSDT, FADT+84 for rev 5.1; leave X_FIRMWARE_CTRL=0, no FACS):
ADD_POINTER  dest="etc/acpi/tables" src="etc/acpi/tables"  off=off(FADT)+84  size=8

; checksum each emitted table (its checksum byte starts 0):
ADD_CHECKSUM File="etc/acpi/tables" Result=off(T)+9 Start=off(T) Len=len(T)   ; for each of the 7 tables
```

Pre-seeded relative values: RSDP+24 = `off(XSDT)`; each patched XSDT entry = `off(T)`; FADT+84 = `off(DSDT)`. Total: 2 ALLOCATE + 8 ADD_POINTER + 8 ADD_CHECKSUM = 18 records × 128 = 2304 bytes. Notes: 8-byte pointers only (avoids 32-bit allocation restrictions and is correct for AArch64); MADT/GTDT/MCFG/SPCR body fields (GIC bases, timer frames, ECAM 0x3F00_0000 buses 0–15, PL011 0x0900_0000 INTID 1) are static — no loader patching; `PcdPciDisableBusEnumeration=TRUE` (verified in the DSC) means AcpiPlatformDxe installs tables without waiting for PCI.

---

## 3. ACPI-vs-DT switch and other fw_cfg files

- **Yes** — with ACPI supplied via fw_cfg, ArmVirt stops exposing the DT to the OS: `OvmfPkg/PlatformHasAcpiDtDxe` (verified present in the stable202605 DSC) publishes the "platform has ACPI" protocol and FdtClientDxe then withholds the `gFdtTableGuid` configuration table. The trigger is a fw_cfg probe (believed to be `QemuFwCfgFindFile("etc/acpi/rsdp")`; **UNVERIFIED** exact file probed) and can be overridden by the `ForceNoAcpi` UEFI variable → `PcdForceNoAcpi` (verified in the DSC) — leave it unset.
- Files read at boot with fw_cfg present, and whether they may be omitted:

| File / item | Reader (DSC-verified module) | Omit? |
|---|---|---|
| signature, feature bitmap, file dir | QemuFwCfgLib availability | **Required** |
| `etc/table-loader` + ALLOCATEd blobs | AcpiPlatformDxe | **Required** (for V4) |
| `etc/ramfb` (28 bytes, writeable) | QemuRamfbDxe | **Required** for display (§4) |
| `etc/smbios/smbios-anchor`, `etc/smbios/smbios-tables` | SmbiosPlatformDxe + DetectSmbiosVersionLib | **Required** for Windows (§5) |
| `bootorder` | QemuBootOrderLib (in PlatformBootManagerLibLight) | Safe to omit — absent file ⇒ BDS auto-creates boot options (your observed V3 behaviour) |
| ACPI-presence probe | PlatformHasAcpiDtDxe | Required in effect (it's the rsdp/table-loader above) |
| `etc/system-states`, `opt/ovmf/X-PciMmio64Mb` | OvmfPkg/PlatformDxe (present in DSC; **UNVERIFIED** exact file names/reads) | Safe to omit — ArmVirt's PCI MMIO windows come from the DT (`FdtPciPcdProducerLib`), and suspend-state defaults are harmless |
| `etc/boot-fail-wait` | Full x86 PlatformBootManagerLib; ArmVirt uses the Light variant (**UNVERIFIED** it reads anything) | Safe to omit |
| kernel/initrd/cmdline blobs | QemuKernelLoaderFsDxe (present in DSC) | Safe to omit — you boot from the ESP |
| `etc/edk2/https/cacerts` | TlsAuthConfigLib — **not linked**: `NETWORK_TLS_ENABLE = FALSE` (verified in DSC) | Safe (compiled out) |
| TPM fw_cfg items | TCG2 stack — `TPM2_ENABLE = FALSE` (verified) | Safe (compiled out) |

Implementation guidance: make the file directory authoritative and simply not list files you don't provide — edk2 handles `RETURN_NOT_FOUND` gracefully for every optional consumer.

---

## 4. ramfb (`etc/ramfb`)

Verified in edk2 `OvmfPkg/QemuRamfbDxe/QemuRamfb.c` (master; stable-parity **UNVERIFIED**, driver unchanged since 2018) and QEMU `hw/display/ramfb.c`:

- **File format**: exactly **28 bytes**, packed, **all fields big-endian** (edk2 `SwapBytes64/32` each): `u64 Address`, `u32 FourCC`, `u32 Flags`, `u32 Width`, `u32 Height`, `u32 Stride`. edk2 **refuses to bind if the file size ≠ 28**.
- **FourCC**: `0x34325258` = `"XR24"` = DRM_FORMAT_XRGB8888. With edk2's `PixelFormat = PixelBlueGreenRedReserved8BitPerColor`, guest memory layout is B,G,R,0 per pixel.
- **Modes**: exactly **640×480, 800×600, 1024×768**; `PixelsPerScanLine = width`, `Stride = width × 4`. The driver allocates the framebuffer itself via `AllocateReservedPages` (max 1024×768×4 = 3 MiB) — your device allocates nothing, it only records `Address` on each write.
- **Write path**: every `SetMode` does `QemuFwCfgSelectItem(etc/ramfb)` then `QemuFwCfgWriteBytes(28, &Config)` — i.e. a **DMA WRITE** when DMA is advertised, else data-register byte writes. QEMU's own ramfb device hard-requires fw_cfg DMA (`ramfb_setup` fails without `dma_enabled`, verified). Recommendation for the VMM: advertise DMA (bit 1) and implement DMA WRITE for `etc/ramfb`; on each completed 28-byte write, (re)bind the display surface to guest physical `Address` with the given geometry/stride. Any later guest writes to that RAM range are ordinary RAM accesses — poll and blit on the host side.
- **Windows Setup over the GOP**: ramfb installs a standard EFI GOP; Windows' boot environment (winload → kernel) takes the GOP framebuffer geometry/address at `ExitBootServices` and renders Setup's first screen through the Basic Display path over the linear XRGB32 framebuffer. The reserved-allocation ensures Windows doesn't hand the framebuffer back to the memory manager. Caveats (**UNVERIFIED** against actual Win11 ARM64 media): 1024×768 is adequate for Setup's language screen; the Win11 "hardware checks" (TPM 2.0, Secure Boot, 4 GiB, CPU) are independent of the display and, with `TPM2_ENABLE=FALSE` in this firmware, the TPM check will fail unless bypassed (`BypassTPMCheck` / `LabConfig` registry workarounds during Setup) — flagging because the stated goal is Setup's first screen only, which precedes those checks.

---

## 5. SMBIOS

- **Does Windows 11 ARM64 Setup require SMBIOS?** Reaching the first Setup screen without any SMBIOS tables is plausible but **UNVERIFIED**; a functioning, activatable installation needs them (Type 1 UUID/serial is used by licensing/telemetry; Setup's RAM/TPM checks use firmware protocols instead, but WinPE misbehaves on SMBIOS-less ARM64 platforms in ways I cannot verify from here). Recommendation: supply them — via edk2 it costs one fw_cfg pair.
- **Mechanism** (edk2 `OvmfPkg/SmbiosPlatformDxe/SmbiosPlatformDxe.c` + `OvmfPkg/Library/SmbiosVersionLib/DetectSmbiosVersionLib.inf`, both verified present in the ArmVirtQemu.dsc): two fw_cfg files — `etc/smbios/smbios-anchor` (an SMBIOS entry-point structure: legacy "_SM_" and/or 64-bit "_SM3_" per DSP0134) and `etc/smbios/smbios-tables` (the concatenated type structures, terminated by Type 127). The version-detect lib reads the anchor to set `PcdSmbiosVersion`; the platform driver re-publishes the tables through `EFI_SMBIOS_PROTOCOL`, and SmbiosDxe builds the final entry point. On AARCH64 the build exposes the **64-bit entry point only** (`PcdSmbiosEntryPointProvideMethod|0x2`, verified in the DSC), so build the anchor as a valid SMBIOS 3.x ("_SM3_") entry point whose structure-table length equals the size of the tables file (the address field is unused by edk2; **UNVERIFIED** whether it is validated — set it to 0 as QEMU does pre-patch).
- **Minimum useful set** (spec-level, DSP0134): Type 0 (BIOS vendor/version/date), Type 1 (System: manufacturer, product name, version, serial, UUID, SKU, family), Type 2 (Baseboard — include it even though QEMU-style lists sometimes omit it), Type 3 (Chassis), Type 4 (one enabled Processor), Type 16 (Physical Memory Array), Type 17 (Memory Device, per-DIMM size/form factor), Type 19 (Memory Array Mapped Address covering total RAM), Type 32 (System Boot Status: no error detected), Type 127 (End of Table). Types 16/17/19 should be consistent with the RAM actually presented at 0x4000_0000.

---

## Implementation checklist for the VMM (V4 scope)

1. fw_cfg MMIO block (suggest 0x0902_0000, 0x18 bytes) + DT node `compatible = "qemu,fw-cfg-mmio"`; BE16 selector at +8; byte-stream data at +0; DMA register at +16 with the "QEMU CFG" magic and full DMA READ/WRITE/SKIP/SELECT.
2. File directory exposing: `etc/table-loader`, `etc/acpi/rsdp`, `etc/acpi/tables`, `etc/ramfb` (writeable, exactly 28 bytes), `etc/smbios/smbios-anchor`, `etc/smbios/smbios-tables`.
3. ACPI blob + 18-command loader script per §2 (FADT with `PSCI_COMPLIANT`; MADT for GICv3 with GICD 0x0800_0000 / GICR 0x0A00_0000, no ITS; GTDT virtual timer EL1; MCFG ECAM 0x3F00_0000 buses 0–15; SPCR PL011 0x0900_0000 INTID 1; DSDT describing the PCI host bridge at 0x1000_0000–0x3EFF_FFFF and the devices Windows must see).
4. ramfb display window bound to the guest-physical address delivered by the DMA write; SMBIOS tables per §5.

Largest residual unknowns (all UNVERIFIED): exact fw_cfg DT discovery path in edk2's MMIO lib instances; the ACPI-presence probe file name in PlatformHasAcpiDtDxe; SeenPointers dedupe key (whether DSDT also lands in the XSDT — harmless either way); PlatformDxe's precise fw_cfg file names; whether Win11 ARM64 Setup tolerates missing SMBIOS on first screen.
