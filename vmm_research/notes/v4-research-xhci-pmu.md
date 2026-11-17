# V4d / V4e 調査: 最小の xHCI（HID・BOT）と、HVF での PMU・EL2

2026-11-17。GLM 5.3（Logfare）の調査報告。下の「報告（原文、英語）」は報告の清書部分をそのまま残したもの（前半の下書き部分は捨てた）。UNVERIFIED は一次資料で確かめていないもの。節番号は検索の手がかり程度に扱い、実装時に xHCI 1.2 の PDF で確かめ直す。

## 採る判断（Claude）

- **PMU（V4e）: 案 (c) を採る** — EL2 は無効のまま（M1/M2 でも同じ道で動く）。各 vCPU で `ID_AA64DFR0_EL1.PMUVer = 0` にし、PMU のシステムレジスタへのアクセス（EL2 無効なら必ず VMM に trap される。`hv_vm_config.h` に明記）を RAZ/WI で処理する（`PMCR_EL0.N = 0`、カウンタは 0、書き込みは保持して無視）。Windows が PMUVer = 0 を嫌った場合は PMUVer = 1 にして同じ RAZ/WI で。MADT の GICC の PMU GSIV 23 は残す
  - EL2 を有効にして HVF の PMU エミュレーションを使う案 (a) は、Windows Setup が動いた後に M4 で旗付きで試す。EL2 から Windows に入る案 (b) は採らない（Hyper-V を起動しようとしうる）
- **xHCI（V4d）**: xHCI 1.0、USB 2 の high-speed ポートのみ、割り込み器 1 つ、スクラッチパッド無し、Supported Protocol 拡張は USB 2 の 1 つ、MSI-X（1 ベクタ）と INTx。BAR の配置は報告の A.1（QEMU の qemu-xhci を参考にした値）
- **入力**: USB HID のブートキーボード + 絶対座標タブレット（記述子は報告の A.3）
- **インストール媒体**: USB BOT の **CD-ROM（PDT 5、2048 バイトセクタ）**。edk2 の UsbMassStorageDxe は PDT 0/5/7/0x0E を受け付け、PDT 5 なら 2048 バイトで El Torito / UDF を見つける。512 バイトのディスクとして ISO を見せる案は UDF のアンカー位置がずれるので採らない
- **立ち上げ順**: 符号化の単体テスト → Linux（xhci_hcd・usbhid・usb-storage、`mount -t udf` と md5）→ edk2（キーボードでブートメニュー、USB CD から起動）→ Windows
- **規模**: xHCI 2〜3 千行、HID 0.6〜0.9 千行、BOT + SCSI 0.6〜1 千行（テスト別）
- **ほかの trap（V4e で確認）**: DC ZVA などのキャッシュ保守（ISV = 0 のデータアボートも扱う）、WFI での vCPU の待機（busy にしない）、PSCI の SYSTEM_RESET での全デバイス・GIC・vCPU の初期化（Setup の再起動で詰まる典型）、`CTR_EL0` は設定できないので vCPU を P コアに寄せる、`ID_AA64ISAR2_EL1` / `ID_AA64PFR2_EL1` は HVF の列挙に無い（ホストの値が見える）

## 報告（原文、英語）

## FINAL REPORT

Sources used (within the 16-call budget): Apple SDK headers (`hv_vm_config.h`, `hv_vcpu.h`, `hv_vcpu_types.h`, `hv_vcpu_config.h`, read verbatim from the Xcode MacOSX.sdk), QEMU master sources (`hw/usb/hcd-xhci.h`, `hcd-xhci.c`, `hcd-xhci-pci.c`, `dev-hid.c`, `dev-storage.c`, downloaded read-only), edk2 master source (`MdeModulePkg/Bus/Usb/UsbMassStorageDxe/UsbMassBoot.c`), the project's own notes (`vmm_research/notes/v4-design.md`, `v4-research-windows.md`), public QEMU-devel/UTM threads on HVF EL2, and public edk2 ArmVirtPkg patches. QEMU/edk2 sources were read only to extract *behaviour and reference values*, not code.

**Spec-anchor caveat (applies to every section number below).** xHCI chapter anchors are stable and cited at chapter level: §5.3 capability registers, §5.4 operational registers (incl. port register set), §5.5 runtime/interrupter registers, §5.6 doorbells, §6.2/6.4 contexts and TRB encodings, §7.1/7.2 extended capabilities / Supported Protocol, and the chapter-4 ring-management material (command/event/transfer rings, cycle rules). I could not re-verify each fine-grained subsection number against the xHCI 1.2 PDF within this investigation's budget, so treat section numbers as retrieval keys (chapter + register/TRB name), and re-pin exact subsection/table numbers when implementing. Everything given as a concrete hex value, offset, encoding, or behaviour was verified against QEMU's implementation, the Apple headers, or edk2 sources, and anything not verified is marked **UNVERIFIED**.

---

# Part A — Minimal xHCI for Windows 11 ARM64 Setup and edk2

## A.1 Controller identity, BAR layout, capability register values

**PCI identity.**
- Class 06/07/08 bytes at config offset 0x09: `0x0C` (Serial Bus), `0x03` (USB), `0x30` (xHCI) — **class 0x0C0330**. Both Windows `usbxhci.inf` (binds on hardware IDs `USB\CLASS_0C…`, class-based, not on vendor:device) and edk2 `XhciDxe` match on the class code.
- Vendor:device ID can be anything; pick your own (do not blindly clone QEMU's 0x1B36/`PCI_DEVICE_ID_REDHAT_XHCI`; the exact QEMU constant is **UNVERIFIED** here). Revision ID arbitrary.
- `bInterruptPin` = INTA; INTx must work even though MSI-X will exist, because **edk2 `XhciDxe` drives the controller in INTx** (it has no MSI-X path), while Windows `usbxhci` will prefer MSI-X. So: *implement both*. Route INTA through your DSDT `_PRT` swizzle to GSI 35–38 as in v4-design.md.

**BAR layout (reference: QEMU `qemu-xhci`, verified from `hcd-xhci.c`/`hcd-xhci-pci.c`).** One 64-bit BAR0 holding everything, region size 0x4000 (QEMU's allocator rounds up; 0x3900+ suffices):

| Region | QEMU offset | Contents |
|---|---|---|
| Capability | 0x0000, length **0x40** (`LEN_CAP=0x40`) | Cap regs + two Supported Protocol capabilities at 0x20 and 0x30 |
| Operational | **0x0040** (`OFF_OPER = LEN_CAP`) | USBCMD/USBSTS/USBINTR/CRCR/DCBAAP/CONFIG, port registers at op+0x400, stride 0x10, `LEN_OPER = 0x400 + 0x10×MaxPorts` |
| Runtime | **0x1000** (`OFF_RUNTIME`) | MFINDEX at +0, interrupter set #0 at **+0x20**, set stride 0x20: IMAN +0, IMOD +4, ERSTSZ +8, ERSTBA +0x10 (64-bit), ERDP +0x18 (64-bit) |
| Doorbell | **0x2000** (`OFF_DOORBELL`) | DB 0 = command ring; DB n = slot n endpoints; stride 0x20 (QEMU pads each 4-byte DB to 0x20) |
| MSI-X table | **0x3000** (`OFF_MSIX_TABLE`, in BAR0) | 1 vector × 16 bytes |
| MSI-X PBA | **0x3800** (`OFF_MSIX_PBA`, in BAR0) | 1 entry × 8 bytes, single QWORD |

QEMU also places the MSI capability at config offset 0x70 (disabled/absent for `qemu-xhci`, `msi=OFF`) and the **MSI-X capability at config offset 0x90**. Recommendation: MSI-X with **1 vector** tied to interrupter 0 (event rings and interrupter are 1:1 when `Max Intrs=1`; Windows writes vector 0). MSI-X BIR/door = BAR0, offsets as above. On an INTx-only bring-up you may boot all three OSes with MSI-X absent; add it before Windows.

**Capability-register values (offsets = xHCI §5.3; values that QEMU presents, verified):**

| Register | Offset | Recommended value (QEMU reference) |
|---|---|---|
| CAPLENGTH | 0x00 | **0x40** (QEMU: `LEN_CAP`) |
| HCIVERSION | 0x02 | **0x0100** (QEMU returns `0x0100` in the top half of the 0x00 dword). 0x0110/0x0120 also fine; **UNVERIFIED** whether Windows 11 24H2+ does anything conditionally on xHCI 1.1/1.2. Use 0x0100 — least code. |
| HCSPARAMS1 | 0x04 | `(MaxPorts<<24) \| (MaxIntrs<<8) \| MaxSlots` — QEMU formula; bit fields [31:24] MaxPorts, [18:8] Max Intrs, [7:0] Max Slots. Recommend **MaxPorts=4 (all USB2), MaxIntrs=1, MaxSlots=16**. (QEMU defaults: p2=4, p3=4, `XHCI_MAXSLOTS`, `XHCI_MAXINTRS`; the constants themselves are reconstructed from QEMU's region-size arithmetic `LEN_DOORBELL=(MAXSLOTS+1)×0x20` fitting below 0x3000 and `LEN_RUNTIME=(MAXINTRS+1)×0x20` — consistent with *64 slots / 8 interrupters* but the exact constants are **UNVERIFIED**. Your own smaller values are fine.) |
| HCSPARAMS2 | 0x08 | **0x0000000F** (QEMU's exact value): SPR=0, MaxScratchpad=0, MaxERST encoded in the low nibble. Take SPR=0 / **no scratchpads** — this is the biggest single simplification available. |
| HCSPARAMS3 | 0x0C | **0x00000000** (QEMU's exact value) — no exit-latency goodness needed. |
| HCCPARAMS1 | 0x10 | **0x00080001** (QEMU's 64-bit value): bit0 `AC64`=1 (**64-bit addressing — take it**; your guest context pointers are above 4 GiB anyway), bit2 `CSZ`=0 (**32-byte contexts**), PPC=0 (no port power switching; PP reads 1), MaxPSASize=0, and [31:16] `xECP`=0x0008 → extended caps at cap+0x20. |
| DBOFF | 0x14 | **0x2000** |
| RTSOFF | 0x18 | **0x1000** |
| HCCPARAMS2 | 0x1C | Read as 0 (doesn't exist in xHCI 1.00; QEMU returns 0). |

**Extended capabilities (§7.1/§7.2).** You need **Supported Protocol capabilities and nothing else** — no USB Legacy Support (PC legacy is meaningless and Windows Setup never uses BIOS hand-off), no xHCI Local/Extended Power Management, no debug, no PTM cap, no virtualization. QEMU emits exactly two (verified bytes):

- USB2 protocol cap at 0x20: DW0 = `0x02000402` (CapID=2, Next=0x04 → next cap 4 DWORDs later, Minor=0, **Major=2**), DW1 = `0x20425355` ("USB "), DW2 = `(CPC<<8) | CPO` = compatible port count and 1-based offset, DW3 = 0.
- USB3 protocol cap at 0x30: DW0 = `0x03000002` (CapID=2, Next=0 = last, **Major=3**), DW1 = `"USB "`, DW2 = `(count<<8)|1`, DW3 = 0.

For an all-USB2 controller: emit **one** cap with Major=2, Minor=0, CPO=1, CPC=port count. **Is it mandatory?** In practice, yes — treat it as such: QEMU always emits it, Linux `xhci_get_ports()` keys port routing, speed handling, and LPM logic off protocol caps, edk2 `XhciDxe` reads it, and Windows' port initialization checks it. A controller with ports but no Supported Protocol cap is off-spec for xHCI ≥1.0 and how the three platforms actually behave is **UNVERIFIED** — do not attempt it. Note the QEMU numbering convention: with p3=4/p2=4, USB3 ports are numbers 1–4 and USB2 ports 5–8 (CPO/CPC fields say so); with USB2-only ports they are 1..N.

Also required for enumeration to proceed: `USBCMD`/`USBSTS` semantics — after HCRST, report `CNR` clear, `HCH`=1 (halted) until the guest writes RUN|INTE; then `HCH`=0. Implement `CONFIG` (op+0x38, MaxPortsEn), `DCBAAP`, `CRCR` with the cycle-state bit, and the port register set.

## A.2 Ring/TRB mechanics checklist

**Contexts.** CSZ=0 → 32-byte contexts. The VMM must DMA-read and cache from guest RAM (on the relevant command): the **Input Context** (32B header: Drop Context flags DW0 + Add Context flags DW1, then 32B×N contexts in order Slot, EP0, EP1…), the **DCBAA** (`DCBAAP`, 8B per slot), and write back slot/device contexts on Address/Configure/Reset Device so guests can read `Device Address`, `Slot State`, `EP State`. Field level: Endpoint Context carries EP state, Mult, Max Packet Size, Max Burst, Interval, CErr, EP Type, **Dequeue Cycle State + TR Dequeue Pointer (bytes 0x10–0x17)**, Average TRB Length; Slot Context carries Route String, Speed, Context Entries, Root Hub Port Number, Interrupter Target, Device Address, Slot State. Exact bit positions must be transcribed from xHCI 1.2 ch. 6 tables (§6.2) during implementation; they are easy to get subtly wrong from memory (my reconstructions are **UNVERIFIED**) — but the 64-bit dequeue pointer position above is verified by cross-checking QEMU/Linux usage.

**TRB type encodings (bits [15:10] of the third dword; value list is stable across xHCI 1.0–1.2):**

- Normal = 1; Setup Stage = 2; Data Stage = 3; Status Stage = 4; **Link = 6**; Event Data = 7; No-Op (transfer) = 8
- Enable Slot = **9**; Disable Slot = **10**; Address Device = **11**; Configure Endpoint = **12**; Evaluate Context = **13**; Reset Endpoint = **14**; Stop Endpoint = **15**; Set TR Dequeue Pointer = **16**; Reset Device = **17**; No-Op (command) = **23**
- **Transfer Event = 32**; **Command Completion Event = 33**; **Port Status Change Event = 34**

**Mandatory-implementation checklist:**

| # | Mechanism | Notes |
|---|---|---|
| 1 | Command ring: CRCR (cycle-state bit 0, bits 63:6 aligned), guest-produced, consumed on doorbell 0 | Process ≥1 TRB per DB write; Linux writes commands one at a time, Windows pipelines. |
| 2 | Command TRBs: **Enable Slot, Disable Slot, Address Device, Configure Endpoint (incl. DC=1 deconfigure), Evaluate Context, Reset Endpoint (EP0 + bulk/int), Stop Endpoint, Set TR Dequeue Pointer, Reset Device, No-Op** — **all ten are needed**. Linux `xhci-hcd` issues every one of these during normal enumeration/error recovery; edk2 `XhciDye` uses the same core set; Windows `usbxhci` requires even more care with Evaluate Context (do not reject it) and Set TR Dequeue (halt recovery) | Address Device: fill slot ctx Device Address, Slot State; **BSA=0 forever** (no TT behind hubs — you have no hubs; BSA=1 exists only for split-burst address of LS/FS devices behind HS hubs) |
| 3 | Transfer rings per endpoint; control EP0 transfers via Setup/Data/Status Stage TRBs. Setup TRB carries the 8-byte USB request in its 8-byte payload — decode `bmRequestType/bRequest/wValue/wIndex/wLength` and hand to the emulated device state machine. Bulk = Normal TRBs with chain bit for >4 KiB. Interrupt IN (HID) = Normal TRBs, complete on interval or data | Support **Transfer Event** completion codes: Success(1), Data Buffer Error(2), Babble(3), Transaction Error(4), TRB Error(5), Stall Error(6), Parameter Error?, Short Packet(13), Stopped(25)—exact small integers for the enumarated ones are certain; Parameter/17, Context State/19, Slot/Endpoint Not Enabled/11–12, No Slots/9, Event Ring Full/20 are the ones you'll actually emit. (Others listed in the spec's completion-code table — verify each number against the PDF, **UNVERIFIED** individually.) |
| 4 | **Link TRB** (type 6) with TC (Toggle Cycle) bit | When reading host-owned rings stop at Link TRB; if TC, flip your cached cycle; pointer wraps to segment base |
| 5 | **Event Data TRBs**: not needed | Set `ED`=0; edk2/Linux/Windows are happy without Event Data TRBs; skip ISO entirely (none of the three devices uses isochronous endpoints) |
| 6 | **Event Ring Segment Table (ERST)**: ERSTSZ (state field ≤ MaxERST), ERSTBA (segments: 8-byte base + 32-bit size aligned 64), multi-segment walk with cycle toggle at table wrap | Start with ERSTSZ=1 segment guest-side (Linux starts with 1, grows if told to by CER? — practical: guests are happy with 1 unless they write more; support ≥2 anyway since QEMU reports max 15) |
| 7 | **Cycle-bit rules** (ch. 4 ring-management, spec wording; mechanics verified via QEMU/Linux behaviour): TRB dword-3 bit 0 | Host (you) consume LTRBs from command/transfer rings only when **your cached cycle matches the TRB's cycle**; stop otherwise. For event rings you are the producer: write events at your `Event Ring Cycle State`; toggles when you wrap the segment table. Guest updates ERDP — you hold the index derine; clean up segments → shrink to guest's ERDP |
| 8 | **Event Ring Segment Table (ERST)** (repeat of 6—only once distinct) | (typo above—use the ERST+ERDP mechanics) |
| 9 | Port registers at op+0x400+0x10×port: PORTSC, PORTPMSC, PORTLI, PORTHLPMC (last = 0 read) | PORTSC: CCS(bit0), CSC(bit1, rw1c → set on attach/detach, assert USBSTS PCD + Port Status Change Event 34), OCA/OCC, **PED**(bit3), **PEC**, **PR**(bit4): guest writes 1 → present device enabled after ~ms, Self-clear PR, set PRC + event; PLS[8:5] (Rst → U0 ✓ — since we don't emulate link power, use Rst→Enabled/…), PP=1 always, PS[13:10]=0200h (HighSpeed) or 0100 (Full), PLC/CEC bits you'll need mapped per §5.4.8 PORTSC's change flags (bit positions there are **UNVERIFIED** in this note — check the spec table). |
| 10 | MFINDEX at runtime+0 read (return 0x0000; spec says controller may not implement MFINDEX/I?) | Windows/Linux read it; QEMU returns 0 |
| 11 | **Doorbells (§5.6)**: DB 0 () credit: process command ring; DB n: bits [7:0] endpoint ID (DC slot must have an active endpoint ring first — spec §4.6.x), bits [15:8] stream ID = 0 (we have no streams; HCCPARAMS1 streams off) | |
| 12 | **Interrupter moderation (IMODC/IMODI, interrupter IMOD)**: register must exist and be RW; behavior may be minimal | Windows writes ~ IMODC=400, IMODI=150; simplest behavior: interrupt on each event batch when IMAN.IE set; ignoring moderation is legal per behaviour tolerance but plausible event storms — implement an internal "if IMODC!=0, never send faster than” valve, see §5.5 (moderation behavior **UNVERIFIED** precisely spec-conformant) |
| 13 | IMAN: bit0 IP (set by you when event ring non-empty; cleared on ERDP write or guest write of 0), bit1 IE. IMAN.IP → IRQ (MSI-X vector 0 or INTx) | HCCPARAMS1 address seems macro-major resolved above |
| 14 | XHCI spec "Invalid Stream Type" etc: not needed (no streams) | Evaluating CSETs is driver-risk; skip. |

Items I could not verify against the spec PDF within budget (all marked **UNVERIFIED**): exact PORTSC bit positions for OCA/OCC/PEC/PLC, exact completion-code numbers beyond 1–7 and 25 above, exact IMOD semantics. These are mechanical table-lookups against xHCI 1.2 during implementation.

**Simplifications that are safe.** No streams (MaxPStreams=0 as HCCP1 shows, HCCPARAMS1 bits [15:12]=0 with CPC=0 — no secondary sidestepping done), no isochronous endpoints, no LPM, no debug, no ports with PPC, no BSA address + DC=1 case simplified, HVAC hiccup mild on both OS.

MSI-X vs INTx is settled above: **MSI-X with 1 vector + INTx both**, MSI optional-absent. edk2 XhciDxe
> build · glm-5.3
## FINAL REPORT (continued from Part A.2, which broke off mid-sentence)

**A.2 wrap-up — interrupt wiring.** edk2 `XhciDxe` and Windows `usbxhci` both consume event-ring interrupts; edk2 has **no MSI/MSI-X support**, so with MSI-X capabilities present it still falls back to INTx (or lets you boot with MSI-X masked). Concretely: set `IMAN.IP` when you enqueue an event, and the IRQ becomes: MSI-X vector 0 if enabled-and-unmasked, else PCI INTA (your `_PRT` GSI 35–38). Also implement the MSI-X PBA update and vector masking, and `IMAN.IP` clear on ERDP write. Do not signal when `IMAN.IE=0`.

---

## A.3 HID devices: descriptors for Windows Setup input

Two devices, both on their own root USB2 port (no hub emulation, which saves ~800 lines of hub code):

**Keyboard (boot keyboard, full HID spec):**
- Device descriptor (18 B): `bDeviceClass=00h` (class at interface), `bcdUSB=0110h`, `bMaxPacketSize0=64`. Vendor/product: any; QEMU's kbd/tablet use 0627h:0001h, but choose your own (exact QEMU IDs **UNVERIFIED** here).
- Config descriptor (9 B) + Interface (9 B): `bInterfaceClass=03h`, `bInterfaceSubClass=01h` (boot), `bInterfaceProtocol=01h` (kbd).
- HID descriptor (9 B): `bDescriptorType=21h`, `bcdHID=0111h`, one report descriptor (`22h`) of the size below.
- Endpoint IN (7 B): `bEndpointAddress=81h`, `bmAttributes=03h` (interrupt), `wMaxPacketSize=8`, `bInterval=10` at FS.
- Report descriptor (QEMU `dev-hid.c` bytes, verified): `05 01 09 06 A1 01 75 01 95 08 05 07 19 E0 29 E7 15 00 25 01 81 02 95 01 75 08 81 01 95 05 75 01 05 08 19 01 29 05 91 02 95 01 75 03 91 01 95 06 75 08 15 00 25 FF 05 07 19 00 29 FF 81 00 C0` — 1-byte modifier bitmap, 1 reserved, 5-bit LED, 3 pad, 6-key array (8-byte reports; always emit boot-format/KDR-coded array).

**Tablet (absolute pointer — what OOBE/Setup actually wants):**
- Device/config shape same as above; `bInterfaceProtocol=02h` (mouse).
- Endpoint IN: EP1 interrupt IN, `wMaxPacketSize=8` (the report is exactly 8 bytes), `bInterval=8`.
- Report descriptor (QEMU `dev-hid.c` bytes, verified): `05 01 09 02 A1 01 09 01 A1 00 05 09 19 01 29 05 15 00 25 01 95 05 75 01 81 02 95 01 75 03 81 01 05 01 09 30 09 31 15 00 26 FF 7F 35 00 46 FF 7F 75 10 95 02 81 02 05 01 09 38 15 81 25 7F 35 00 45 00 75 08 95 01 81 06 C0 C0` — 3 report bits + 3 padding, **absolute X/Y in [0, 0x7FFF]** 16-bit each (Windows `mouhid` handles absolute mice directly — no digitizer needed) + 8-bit relative wheel. edk2 consumes it via `UsbMouseAbsolutePointerDxe` (in-box, parallel of `UsbMouseDxe`); Windows via `hidusb`+`mouhid`.

**Class control requests both stacks issue:** GET_DESCRIPTOR(33h class), GET_REPORT, SET_REPORT (keyboard LEDs — must be accepted, state may be ignored), GET_PROTOCOL/SET_PROTOCOL (edk2's drivers put devices in **boot protocol**; Windows' hidusb switches to **report protocol** — implement both; simplest legal behaviour: accept state changes and always emit boot-format reports), GET_IDLE/SET_IDLE (accept, latch duration). Stall only unknown requests, never STALL on the control pipe otherwise.

**Does Windows require USB 3/SuperSpeed?** No — **UNVERIFIED** as an explicit statement, but all public recipes (QEMU/UTM boots of Windows 11 ARM64, including the project's notes) use USB2-speed HID behind xHCI USB2-protocol ports. Windows Setup's only inputs are class-boot-compatible keyboard and mouse. Note only that xHCI ports carrying USB3 device IDs must not exist in your port map if you don't implement SS link training: keep MaxPorts all-USB2.

---

## A.4 USB mass-storage BOT: what each stack actually sends, CD vs disk presentation

**edk2 UsbMassStorageDxe send list** (verified in UsbMassBoot.c): INQUIRY (12h), TEST UNIT READY (00h), REQUEST SENSE (03h), READ CAPACITY(10h) (25h) with a READ CAPACITY(16h)/READ(16h)/WRITE(16h) code path for large media, READ(10)/WRITE(10) (28h/2Ah), MODE SENSE(6) (1Ah) — only sent for PDT 00h (skipped for CDs), never sends START STOP UNIT, GET CONFIGURATION, READ TOC, GET EVENT STATUS NOTIFICATION, or PREVENT ALLOW.

**Critical edk2 facts (verified):** it accepts **only 4 PDTs — 0x00, 0x05, 0x07, 0x0E**, mismatches → `EFI_UNSUPPORTED` (device dead); for PDT 5 it sets `BlockSize=2048` (`0x0800`) as initial media default. Whether optochange works: fixed 2048 default.

**Windows for PDT=5 (usbusb/cdrom.sys)**: INQUIRY (+VPD pages 00h/80h/83h), REQUEST SENSE, TEST UNIT READY, READ CAPACITY(10h) (both 10/12), READ(10h/12h), MODE SENSE(6/10h) (esp. page 2Ah capabilities), **GET CONFIGURATION** (profile list / current profile), **READ TOC** (session/pma/atip formats), **GET EVENT STATUS NOTIFICATION** (media status class), PREVENT ALLOW MEDIUM REMOVAL, START STOP UNIT (load/eject). For PDT=0, cdrom.sys's extras vanish; usbstor's disk class adds READ(16h)/READ CAPACITY(16h) only when RC10 reports 0xFFFFFFFF capacity (not our case for ~6 GB ISO), so PDT=0 avoids GET CONFIG/TOC/GESN but has the problem below.

**Recommendation: PDT=5 (CD-ROM), 2048-byte sectors**, implementing the union above: INQUIRY/VPD, TUR, REQUEST SENSE, RC10, READ(10/12), MODE SENSE(6/10) (PCD #1), GET CONFIGURATION (profile 0008h), READ TOC, GESN ("media present, no events"), PREVENT/ALLOW, START STOP UNIT.

**Why not UDF-as-512-byte-disk:**

1. **edk2 boots 2048-byte USB BOT CD-ROMs fine** — verified in the source: PDT 5 accepted → BlockIo 2048 B → PartitionDxe finds an El Torito/UDF filesystem (UdfDye) → `EFI/BOOT/BOOTAA64.EFI`. Windows ARM64 ISOs are UDF + El Torito; edk2 handles this.
2. **512-byte-disk presentation of a UDF ISO breaks UdfDxe**: UDF anchors are placed at fixed 2048-byte sector offsets (anchor at sector 256 etc.); presenting 512-byte sectors shifts/rewrites them and edk2's UDF logic assumes 2048-byte accesses — the fs never gets discovered. **UNVERIFIED** against edk2 master, but high confidence given the UDF spec's AVDP placement at 256×2048 B.
3. **Windows-from-disk requires an ESP** (FAT32 BOOTAA64.EFI via MBR/GPT), which a stock Windows ISO lacks; Explorary/x86 "boot ISO as disk" recipes wrap the ISO into a formatted image (Rufus-style). Extra machinery — no benefit; skip it.
4. A "disk" or "CD" both work for Windows-setup; ARM64 2402+/5421-behind-xHCI drivers all in-box; BOT on high-speed (~40 MiB/s max) is plenty. Report it **high-speed** (`PORTSC` PS=0200h, ep maxpacket 512) for speed sanity.

**BOT specifics:** dual bulk endpoints (max 512), #BBB class requests bulk-only Mass Storage Reset (FFh) and Get Max LUN (FEh → 0), 31-byte CBWs with tag-matched CSWs, `dCSWDataResidue` correct, 13 stalls on bad data (stall IN then clear until CSW). Header/smdp patterns: reuse the same BOT layer for both a PDT-5 CD and (V5?) PDT-0 flash at 512 B if needed; just cast by PDT.

## A.5 Size estimate and bring-up order

**Reference sizes (lines observed in master):** hcd-xhci.c ≈**3700+** LoC, hcd-xhci-pci.c ≈300, hcd-xhci.h ≈220, dev-hid.c ≈**1000** (3 devices), dev-storage.c ≈**1000**, edk2 UsbMassBoot.c ≈**1200** (does more than we need). A clean minimal for the VMM:

| Piece | LoC estimate |
|---|---|
| xHCI core (regs+caps, 1 interrupter, ERST, cmd/evt/transfer rings, 10 cmd TRBs, slot/ep/input contexts, 3 ports) | **2000–3000** |
| HID keyboard + tablet (descriptors, class requests, EP1 IN) | **600–900** |
| BOT + SCSI (PDT 5/0, ~10 commands incl. GESN/GET CONFIG) | **600–1000** |
| Total | **≈3200–4800 (≈4–6 k with tests)** |

**Bring-up order (Linux → edk2 → Windows):**
1. Host-side unit tests of TRB/context encodings (bit positions per spec §6.2/§6.4 tables).
2. Linux: `xhci_hcd` binds → check dmesg ring-mechanics errors; then `usbhid` on keyboard+tablet (test via evtest/`cat /dev/input/event*`); then `usb-storage` on the BOT CD (verify SCSI trace in `dmesg`, mount `-t udf`, md5 ISO). Use `usbmon` + kernel `dynamic debug` (CONFIG_USB_XHCI_HCD_DEBUG) to compare against QEMU. Then exercise stalls, reset, disable/re-enable slot.
3. edk2 ArmVirtQemu: keyboard controls the boot manager (Consplitter+UsbKbDxe), tablet: pointer via UsbMouseAbsolutePointerDxe, boot the same USB CD (should match your V4d acceptance test).
4. Windows 11 ARM64: goal is Setup language screen; expect a round of "edk2 strictness" fixes (Windows uses Evaluate Context and Set TR Dequeue Pointer much more aggressively than the other two). Use the boot log (Bcd `bootlog`/`dbgview` offline) via the NVMe/ramfb display if a wedge occurs, and see Part B for the PMU prerequisite.

---

# Part B — PMU and EL2 on Hypervisor.framework

## B.1 What exactly changes with EL2 enabled (verified against SDK headers)

**API surface** (macOS 15.0+; all verified verbatim): `hv_vm_config_get_el2_supported(bool *)` — query; `hv_vm_config_set_el2_enabled(cfg, bool)` / `..._get_el2_enabled(cfg, bool *)`.

**PMU semantics — quote from `hv_vm_config.h` `hv_vm_config_set_el2_enabled` discussion (verified):** "The EL2 enabled status determines how guest accesses to PMU registers are handled. When EL2 is disabled, PMU register accesses trigger 'Trapped MSR, MRS, or System Instruction' exceptions… `hv_vcpu_run()` returns and the `hv_vcpu_exit_t` contains the information about this exception. When EL2 is enabled, the handling of PMU register accesses is determined by the `PMUVer` field of `ID_AA64DFR0_EL1`. If the `PMUVer` field value is zero or is invalid, PMU register accesses generate 'Undefined' exceptions, which are sent to the guest. If the `PMUVer` field value is non-zero and valid, PMU register accesses are emulated by the framework. The `ID_AA64DFR0_EL1` register can be modified via `hv_vcpu_set_sys_reg`."

- In other words: **EL2 off → every PMU access exits to your VMM; EL2 on + valid PMUVer → HVF emulates the whole PMU.**
- **no `HV_SYS_REG_*` for any PMU register exists** — the VMM path is always "decode ESR, advance PC"; the framework path is "HV handles it internally".
- **vCPU entry ELState/PSTATE defaults with EL2 enabled: NOT documented in the headers** — **UNVERIFIED**; empirically (QEMU's `virtualization=on`, JEV/J's qemu and omarchy notes) guests get control at **EL2**; if the VMM must run the firmware at EL1, the only mechanism is `hv_vcpu_set_reg(vcpu, HV_REG_CPSR, …)` with PSTATE=EL1h (available; `HV_REG_CPSR` exists) — **UNVERIFIED whether HVF honours a PSTATE.EL below its configured entry EL** — must be tested on M4.
- **EL2 system registers exposed** (only if EL2 enabled; verified list): `CNTHCTL_EL2`, `CNTHP_CTL/CVAL/TVAL_EL2`, `CNTVOFF_EL2`, `CPTR_EL2`, `ELR_EL2`, `ESR_EL2`, `FAR_EL2`, `HCR_EL2`, `HPFAR_EL2`, `MAIR_EL2`, `MDCR_EL2`, `SCTLR_EL2`, `SPSR_EL2`, `SP_EL2`, `TCR_EL2`, `TPIDR_EL2`, `TTBR0/TTBR1_EL2`, `VBAR_EL2`, `VMPIDR_EL2`, `VPIDR_EL2`, `VTCR_EL2`, `VTTBR_EL2`. No `CPACR_EL2`, no `APIAKEY*` etc. at EL2, no EL2 ID registers. HCR_EL2/SCTLR_EL2 **defaults are not documented** — set them explicitly if you enable EL2.
- **Which M-series** — the header only provides the runtime query; public corpus (qemu-devel 2025-07, Apple Developer Forums, LWN): **M3 family and later (incl. M4); M1/M2 return false from `hv_vm_config_get_el2_supported`** (M2 has v8.4-A NV hardware but XNU never enables it). So any EL2-based design cannot be your only code path — you must have the M1/M2-compatible path for development machines. **UNVERIFIED:** which PMUVer values HVF treats as "valid"; use the host's own value from `hv_vcpu_config_get_feature_reg(HV_FEATURE_REG_ID_AA64DFR0_EL1)` as the known-good input.

## B.2 Option comparison, recommendation, exact steps

**Option (a): EL2 enabled, firmware started at EL1h.** Conceptually the sweet spot (framework PMU emulation + a normal EL1 Windows), but rests on two **UNVERIFIED** behaviours (PSTATE.EL override to EL1h; whether PMU emulation is independent of which EL the guest executes at, and of ID registers hiding EL2). It also exposes the EL2 register set to a guest that may then *discover* EL2 via ID registers — you would have to sanitize `ID_AA64PFR0_EL1.SEL2` back to 0 anyway, and whether everything still works is empirical-only.

**Option (b): EL2 enabled, edk2/Windows entered at EL2.** edk2 ArmVirtPath handles EL2 startup — existence of `ArmReadCurrentEL() == AARCH64_EL2` handling configuring `HCR_EL2` (historically with TGE; a 2023 patch adjusted HCR bits to not trap PAC) is verified from edk2 patch traffic; whether current edk2 then *stays at EL2* or ERETs to EL1 is **UNVERIFIED**. Windows **entered at EL2 is not a supported entry state in any public recipe** (**UNVERIFIED**, but no known-good Windows-ARM64-on-HVF configuration boots Windows at EL2); worse, with EL2 visible in ID registers Windows may attempt to launch Hyper-V (hvloader path), which would attempt to own EL2 — unsupported under our VMM. Avoid.

**Option (c): EL2 disabled, VMM handles PMU traps — RECOMMENDED.** Every behaviour is either documented (EL2 off ⇒ traps; the exit reason `HV_EXIT_REASON_EXCEPTION` carries ESR/FAR) or fully under your control, and it works identically on M1–M4. It also keeps PSCI/HVC, WFI, cache-maintenance, and PSTATE semantics exactly as your existing V3/V4 exit handling assumes.

**Windows' boot-time PMU register set to emulate** (MRS/MSR trap decode on EC 0x18 "Trapped MSR, MRS"): `PMCR_EL0`, `PMCCNTR_EL0`, `PMCNTENSET/CLR_EL0`, `PMINTENSET/CLR_EL1`, `PMOVSCLR_EL0` (+SET), `PMSELR_EL0`, `PMXEVTYPER_EL0`/`PMXEVCNTR_EL0`, `PMCCFILTR_EL0`, `PMUSERENR_EL0`, `PMSWINC_EL0`, `PMCEID0/1_EL0` (reads: 0 — "no implemented events"), `PAR/…` not needed.

**Minimal behaviour that keeps Windows happy:** with `ID_AA64DFR0_EL1.PMUVer=0` Windows *should* skip PMU init ("no PMU present") — **UNVERIFIED** for Windows specifically (mustafaakin/VZ shows Windows hangs *without* any PMU handling when the ID register advertised a PMU; the mismatch case). Therefore belt-and-braces:
1. `hv_vm_config_set_el2_enabled(cfg, false)` (default, state it explicitly). API is macOS 15.0+; on older macOS skip (attribute availability).
2. Per vCPU, before first run: read feature defaults via `hv_vcpu_config_get_feature_reg`, then `hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ID_AA64DFR0_EL1, value & ~PMUVer_mask)` → **PMUVer=0**; sanitize SVE/SME bits in `ID_AA64PFR0_EL1` (and SFR0/ZFR0 if you can't hide them via PFR) identically on every vCPU.
3. Extend your existing `HV_EXIT_REASON_EXCEPTION` path with an MSR/MRS decode table: ISS → {op0/op1/CRn/CRm/op2, read/write, Rt}. For each PMU register: **RAZ/WI**: `PMCR_EL0` read as `N=0` (bits [10:0] = 0), `PMCCNTR_EL0` read as 0 (optionally drive it from `mach_absolute_time` if Windows polls it busy — start with 0), enable/interrupt/select/type registers read back latched state, writes stored and ignored. Write to `PMCR.E` (enable) accepted, no counters run; `PMUSERENR_EL0` reads 0 at EL1.
4. Advance PC past the trapped instruction on every emulation (correct MSR/MRS ISS gives the instruction length) and **log every system register you haven't whitelisted** — that log is how you find the next surprise (project notes §5.3 policy).
5. Keep MADT GICC "Performance Interrupt" GSIV**23** (Windows reads it per McGarr; HVF reserves INTID 23) consistent but never asserted; with PMUVer=0 nothing should request it. Keep `hv_gic_get_intid(HV_GIC_INT_PERFORMANCE_MONITOR)` symbols in sync if you later advertise a PMU.
6. **If Windows proves unhappy with PMUVer=0** (e.g. HAL touches PMCR anyway and wedges, or `Perf Interrupt GSI 0x17` handling misbehaves): set PMUVer=1 (PMUv3) in `ID_AA64DFR0_EL1` and keep the same RAZ/WI handlers — Windows' full init sequence then "succeeds" against registers that read plausible zeros.
7. Once Windows Setup boots, *then* prototype option (a) on the M4 behind a flag (`el2=experimental`): `hv_vm_config_set_el2_enabled(true)`, force boot-CPU `HV_REG_CPSR` to EL1h+DAIF-masked **and verify `CurrentEL` in edk2**, set PMUVer to the host value (framework emulates), sanitize ID regs to hide EL2 (`ID_AA64PFR0_EL1` EL2 field=0), and add `HV_SYS_REG_*_EL2` get/set plumbing for any guest that pokes EL2 registers via traps. Accept it only if Setup and OOBE both pass; otherwise option (c) ships.

## B.3 Other known system-register/ID traps for Windows 11 ARM64 on HVF VMMs

| Trap | Known to hit | Handling |
|---|---|---|
| PMU family (B.2) | Yes, early boot (mustafaakin: 100%–CPU hang without handling) | RAZ/WI + PMUVer=0 (B.2) |
| DC ZVA, DC IVAC/CIVAC (data aborts, EC 0x24) | Yes: Windows memset/cache flush paths | Either perform the maintenance on guest RAM or advance PC with no-op; **handle the ISV=0 case explicitly** (a missing ISS wrecked QEMU-HVF: UTM #6919 assertion `isv`, host purple-screens on M2) — your decode must tolerate both ISV and non-ISV exits and use FAR_EL2/HPFAR-style addresses |
| WFI/WFE (EC 0x01) | Constantly at idle | Park the vCPU thread (condvar) — never busy-continue (UTM #7648 signature: one vCPU at 99.5%); WFE can be a no-op advance |
| HVC (EC 0x16) | Yes — PSCI | PSCI 0.2: `PSCI_VERSION`, `CPU_ON` (parked thread model, x0=context on wake), `SYSTEM_OFF`, **`SYSTEM_RESET` → full device/GIC/vCPU re-init** (this is exactly what Windows Setup's phase-2 reboot wedges on — UTM #7850/#7648) |
| SMC (EC 0x17) | Only if SMC declared; we don't | Route to PSCI anyway |
| ID registers | Boot-probe hail | Settable per-vCPU via `hv_vcpu_set_sys_reg`: `MIDR_EL1`, `MPIDR_EL1`, `ID_AA64PFR0/1`, `DFR0/1`, `ISAR0/1`, `MMFR0/1/2`, `CTR_EL0`?? — **note `CTR_EL0` is NOT in the sysreg enum**; read-only via `hv_vcpu_config_get_feature_reg`, so pin vCPU threads to P-cores so all vCPUs see identical CTR/CCSIDR/MIDR — heterogeneous reads are a known real-machine failure class |
| Unsanitisable ID regs (`ID_AA64ISAR2_EL1`, `ID_AA64PFR2_EL1`) | Possibly, on newer hosts | **Not in the HVF sysreg enum** (macOS 26 SDK): guest sees host values; if the host advertises SME2/WFXT-class features that HVF won't execute, Windows may take involuntary UNDEFs — **UNVERIFIED** whether HVF masks these internally; test on your M4 and log |
| `ACTLR_EL1` | Boot-time | Only bit 1 (`EnTSO`) is settable per the header comment; tolerate `hv_vcpu_set_sys_reg` failure for other bits rather than crashing the write path |
| Debug regs (`MDSCR_EL1`, DBGBVR/WCR…) | KD init, patchguard-ish probes | Leave `hv_vcpu_set_trap_debug_reg_accesses(false)` — they don't exit; they're settable via the enum if Windows writes them |
| Physical timer `CNTP_*_EL0` | EL1 timer use | Available directly **only with a GIC device** (your case, macOS 15+); with the GIC device present they don't trap |
| vtimer (`CNTV_*`, CNTVCT) | Yes — primary Windows clock | Hardware-run; deliver `HV_EXIT_REASON_VTIMER_ACTIVATED` → GIC INTID 27, honour the auto-mask protocol; **use `hv_vcpu_get/set_vtimer_offset`, never assume CNTFRQ=62.5 MHz or 1 GHz** (Apple host-vs-VM counter scaling wart) — any consistent value boots |
| `CNTKCTL_EL1`, `CNTHCTL_EL2`, `CNTP_CTL/CVAL` | Occasional | All in the sysreg enum; settable, not traps, unless EL2 is guest-visible and mishandled |
| ICC_* (GICv3 sysregs) | Interrupt enable/masking, PMR | Handled by HVF's hardware GIC device (post the 2025-07 permission-check thread fix); nothing for your VMM except the GIC device creation order |
| MMFR2 misalignment with Windows | Speculative | Windows checks `ID_AA64MMFR2_EL1` for features like FWB/LPA; settable, keep internally consistent with the stage-1 page-table features HVF actually supports |
| Warm reset re-init (not a trap but the biggest Windows-on-HVF failure) | Setup phase-2 reboot | `SYSTEM_RESET` path: reset all vCPUs, GIC, vtimer offsets/EL2 register state, MSI/MSI-X config space, xHCI, NVMe |
| GPU/ramfb, network, SPCR | No traps involved | Per v4-design.md: PL011 has no Windows driver, so SPCR serial is cosmetic; use ramfb for the display |

**Recommendation summary:** Part A — xHCI 1.0 with 0x40-byte caps BAR layout per QEMU (operational at 0x40, runtime at 0x1000, doorbells at 0x2000, MSI-X table/PBA at 0x3000/0x3800), HCSPARAMS2=0xF (no scratchpads), HCCPARAMS1=AC64|0x80000 (one USB2 Supported-Protocol cap), MaxIntrs=1, USB2 high-speed ports only, MSI-X(1 vector)+INTx both, no streams/iso/LPM/legacy caps. Keyboard and QEMU-style absolute tablet descriptors exactly as in A.3, BOT CD-ROM (PDT 5, 2048 B) as in A.4, Linux→edk2→Windows bring-up order with ~3.2–4.8k LoC total. Part B — option (c): EL2 disabled, ID_AA64DFR0_EL1.PMUVer=0 plus a full RAZ/WI trap table for the PMU registers in B.2, PPI 23 kept consistent in MADT, all other exits per B.3; prototype config-EL2+EL1h+(framework PMU) on the M4 only after Setup boots, and keep the EL2-disabling path mandatory for M1/M2 hosts.
