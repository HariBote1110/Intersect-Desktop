# V4d 設計: xHCI + USB HID キーボード・タブレット + BOT CD-ROM

2026-11-17。GLM 5.3（Logfare）が書いた設計の下書きを Claude が読み、次の 3 点を直して採用した（本文中に "reviewer's change" と書いた箇所）。本文は英語のまま（実装の作業者への指示として使う）。UNVERIFIED は実装時に xHCI 1.2 の PDF などで確かめる。

- バルク IN でデータが無いとき（`noData`）もスタールさせず TD を保留する（CBW を処理する前に IN の TD が積まれても壊れないように）
- キーボードの報告は 1 つの枠ではなく最大 32 個の FIFO（押して離すのが届く前に重なっても失わない）。タブレットはボタンが同じで wheel が 0 の動きだけをまとめる
- §1.4 の「SCSI はリトルエンディアン」の誤記を直した（SCSI のフィールドはビッグエンディアン。§6 は元から正しい）

実装の分け方: 共有の型（`USBDevice.swift`）を先に置き、その後 4 つを並列にする — (1) `XHCIRing.swift` + `XHCIController.swift`、(2) `USBKeyboard.swift` + `USBTablet.swift`、(3) `USBBOT.swift`、(4) `SCSICDROM.swift`。`BOTMedia` / `BOTMediaResult` / `BOTStatusInfo` は (3) と (4) の両方が使うので `USBDevice.swift` に置く。

---

# V4d design: xHCI host controller with USB HID keyboard, HID absolute tablet and BOT CD-ROM

2026-11-17. Stage V4d of `vmm_research/tools/vmm` (module `VMMCore`). Written from
`vmm_research/notes/v4-research-xhci-pmu.md` (decisions and research), `v4-design.md`
(memory map, MSI frame, INTx routing), `v4c-nvme.md` plus `Sources/VMMCore/NVMe.swift`
and `PCI.swift` (how a PCI function with BARs, MSI-X and capabilities is modelled),
`VirtioPCI.swift`, `GuestMemory.swift`, `RamFB.swift` and the Swift Testing style
used by `Tests/VMMCoreTests`.

Clean room: everything below is designed from the xHCI 1.x / USB 2.0 / HID 1.11 /
BOT 1.0 / SPC-3 / MMC-3 specifications. QEMU and Linux sources were used **only as a
reference for values** (register values, TRB/completion-code enumerations, PORTSC bit
positions, descriptor bytes). Several adverse facts in the research note have been
re-checked against primary sources during this session and are **corrected** here:

- PORTSC bit positions were marked UNVERIFIED in the note and are now confirmed from
  Linux `drivers/usb/host/xhci-port.h`: CSC bit 17, PEC 18, WRC 19, OCC 20, PRC 21,
  PLC 22, CEC 23; CCS bit 0, PED bit 1, OCA bit 3, PR bit 4, PLS bits 8:5, PP bit 9,
  Port Speed bits 13:10 (1=full, 2=low, 3=high). The note's sketch ("CSC bit 1") was
  wrong; this document is authoritative.
- Completion codes and TRB type numbers were re-checked against QEMU `hcd-xhci.h`
  and match the note. The note's "Event Ring Full = 20" is corrected to **21**; the
  "Stopped = 25" pair is corrected to Command Aborted = 25, Stopped = 26,
  Stopped Length Invalid = 27 (the values are below).
- The note placed CONFIG at op+0x38 and that was right; but an earlier revision of
  this document then moved DCBAAP to 0x20 and CONFIG to 0x28, claiming that was the
  layout of Linux's `struct xhci_op_regs`. **That claim was wrong**: `struct
  xhci_op_regs` has DCBAAP at 0x30 and CONFIG at 0x38, which is also what xHCI 1.2
  table 5-18 specifies. The corrected operational map is: PAGE SIZE at 0x08, DNCTRL
  at 0x14, CRCR at 0x18, DCBAAP at **0x30**, CONFIG at **0x38** (with 0x0C, 0x10 and
  0x2C…0x2F reserved, and the port register sets at op+0x400).
- The USBSTS bit map in §2.2 was wrong in the same way: EINT is bit **3** (not 2),
  PCD is bit **4** (not 3), and there is no "ENE" field in USBSTS — bit 4 is PCD.
  HSE = 2, SSS/RSS/SRE = 8/9/10, CNR = 11 and HCE = 12 read zero in this model.
  The DCI numbering was also mis-stated (§2.5, §4.3): DCI = 2 × endpoint number +
  direction + 1, DCI 1 is EP0 and the **only** control endpoint (there is no DCI 2
  for EP0 IN), so EP1 OUT is DCI 2 and EP1 IN is DCI 3. Corrected in place.

Everything else marked **UNVERIFIED** is a guess that must be pinned against the
xHCI 1.2 PDF by the implementer of the file concerned. No repository file is
modified by this document; it is a plan only.

## 0. Decisions carried over from the research note

1. xHCI **1.0** (HCIVERSION 0x0100), USB 2 high-speed ports only, **one interrupter**,
   **no scratchpads**, one Supported Protocol extended capability (USB 2), MaxPorts = 4,
   MaxSlots = 16, MaxIntrs = 1, CSZ = 0 (32-byte contexts), AC64 = 1 (64-bit addressing).
2. PCI: class **0x0C0330**, INTA + **MSI-X with one vector**, MSI absent. Both the MSI-X
   path (Windows `usbxhci`, Linux `xhci_hcd`) and the INTx path (edk2 `XhciDxe`) must work.
3. Three devices on their own root ports, no hub emulation: boot keyboard, absolute
   tablet (HID), CD-ROM (BOT, PDT 5, **2048-byte sectors**, read-only image via file
   descriptor).
4. BAR0 holds everything (16 KiB): capability 0x0000 (len 0x40), operational 0x0040,
   port register sets at op+0x400 (stride 0x10), runtime 0x1000, doorbells 0x2000,
   MSI-X table 0x3000, PBA 0x3800.
5. Bring-up order: host unit tests → Linux → edk2 → Windows (V4f/V4e handle the
   Windows-only traps; this document only guarantees Linux and edk2).

## 1. File split and fixed public interfaces

New files under `Sources/VMMCore/`; one test file per source file under
`Tests/VMMCoreTests/`. The split below lets four implementers work in parallel: the
controller, the two HID devices and the mass-storage stack share nothing except the
`USBDevice` protocol and small value types defined in `USBDevice.swift`.

| File | Owns | Lines (est.) |
|---|---|---|
| `USBDevice.swift` | `USBDevice` protocol, `USBSetup`, `USBEndpoint`, result enums, `USBSpeed` | ~200 |
| `XHCIController.swift` | PCI function, register file, capability values, MSI-X, INTx, ports, slots, command ring, event ring, interrupter, doorbell dispatch | ~1200 |
| `XHCIRing.swift` | TRB read/write helpers, transfer ring walker, event ring + ERST writer, context read/write helpers, completion-code constants | ~700 |
| `USBKeyboard.swift` | HID boot keyboard: descriptors, report queue, class requests | ~350 |
| `USBTablet.swift` | HID absolute tablet: descriptors, report queue, class requests | ~350 |
| `USBBOT.swift` | BOT state machine: CBW classify, data phase, CSW build, class requests (Reset, Get Max LUN), stall rules | ~450 |
| `SCSICDROM.swift` | SCSI emulation over a file descriptor: the command table in §6 | ~450 |
| `Tests/.../XHCIControllerTests.swift` | register resets, ring walks, command TRBs, events, ports | — |
| `Tests/.../XHCIRingTests.swift` | TRB/context encoding, cycle rules, ERST wrap | — |
| `Tests/.../USBKeyboardTests.swift` | descriptor bytes, queue semantics, class requests | — |
| `Tests/.../USBTabletTests.swift` | descriptor bytes, position clamping, queue semantics | — |
| `Tests/.../USBBOTTests.swift` | CBW/CSW framing, stalls, reset recovery | — |
| `Tests/.../SCSICDROMTests.swift` | command response bytes, sector reads |
| `Tests/.../XHCIEndToEndTests.swift` | full guest-RAM driver script: Enable Slot → Address → Configure → transfer | — |

The controller must stay ignorant of device classes: it talks to `USBDevice` only.

### 1.1 `USBDevice.swift` — the device-side protocol

```swift
/// USB device speed as reported in the xHCI slot context and PORTSC (not the
/// raw USB encoding yet; the controller maps it).
public enum USBSpeed: UInt8, Sendable {
    case fullSpeed = 1
    case lowSpeed = 2
    case highSpeed = 3
}

/// One non-control endpoint of a device, derived by the device from its
/// configuration descriptor. The controller builds endpoint contexts from these.
public struct USBEndpoint: Equatable, Sendable {
    /// bEndpointAddress: bits 3:0 endpoint number, bit 7 direction (1 = IN).
    public var address: UInt8
    /// 1 = isochronous (unused), 2 = bulk, 3 = interrupt.
    public var transferType: UInt8
    /// wMaxPacketSize.
    public var maxPacketSize: UInt16
    /// bInterval in 1 ms units for interrupt endpoints; the controller stores
    /// it in the endpoint context (Interval field) and otherwise ignores it.
    public var interval: UInt8

    public init(address: UInt8, transferType: UInt8, maxPacketSize: UInt16, interval: UInt8)
}

/// Decoded 8-byte USB setup packet (little endian, USB 2.0 §9.3).
public struct USBSetup: Equatable, Sendable {
    public var requestType: UInt8   // bmRequestType
    public var request: UInt8       // bRequest
    public var value: UInt16         // wValue
    public var index: UInt16         // wIndex
    public var length: UInt16       // wLength

    public init(bytes: [UInt8])   // exactly 8 bytes, little endian
    public init(requestType: UInt8, request: UInt8, value: UInt16, index: UInt16, length: UInt16)
    public var isDeviceToHost: Bool  // requestType & 0x80
    public var recipient: UInt8      // requestType & 0x1F
    public var type: UInt8           // (requestType >> 5) & 3
}

/// Result of a control transfer handed to the device.
public enum USBControlResponse: Equatable, Sendable {
    /// No data stage: finish the status stage with no data.
    case none
    /// Device-to-host: the exact payload. The controller sends min(count, wLength)
    /// bytes; a short data stage ends the transfer with that many bytes.
    case dataIn([UInt8])
    /// Host-to-device: the bytes the guest wrote in the data stage, consumed by
    /// the device. The length must not exceed wLength.
    case dataAccepted(count: Int)
    /// Stall the control pipe (halted until the next SETUP or Clear Feature).
    case stall
}

/// Result of an endpoint data transfer.
public enum USBInResult: Equatable, Sendable {
    /// The device returned these bytes (already copy of its own storage).
    case data([UInt8])
    /// No data available now: the controller keeps the TD pending (NAK
    /// semantics) for interrupt AND bulk endpoints, and retries when the device
    /// calls its data-ready callback. (Reviewer's change: a guest may queue the
    /// bulk IN TD before the CBW has been processed; stalling would break BOT.)
    case noData
    case stalled
}

public enum USBOutResult: Equatable, Sendable {
    /// The device consumed the whole buffer.
    case accepted
    /// The device cannot take the data now (unused in V4d; bulk OUT devices are
    /// always ready). Kept so the BOT layer can express back-pressure later.
    case notReady
    case stalled
}

/// A USB device attached to a root port. The controller owns USB addressing, so
/// the device never sees its own address.
public protocol USBDevice: AnyObject {
    var speed: USBSpeed { get }

    /// Full descriptor bytes.
    var deviceDescriptor: [UInt8] { get }
    /// Configuration 0's complete descriptor bundle (configuration + interface +
    /// class-specific + endpoint descriptors, USB 2.0 §9.5 order). nil => stall.
    func configurationDescriptor(_ index: UInt8) -> [UInt8]?
    /// nil => stall. Language 0x0409 must work for the keyboard.
    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]?

    /// Non-control endpoints of configuration 1 (address values only; the
    /// controller pairs 0x0n OUT and 0x8n IN as one endpoint context).
    var dataEndpoints: [USBEndpoint] { get }

    /// A control transfer. `dataOut` carries the data-stage bytes on
    /// host-to-device requests and is empty otherwise; `dataInCapacity` is
    /// wLength on device-to-host requests (the device need not pre-truncate:
    /// the controller truncates to wLength before DMA).
    func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse

    /// Bulk/interrupt OUT packet arrival (or poll of a pending OUT TD).
    func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult

    /// Bulk/interrupt IN poll. The controller calls this when it wants data for
    /// an IN transfer. `noData` leaves the TD pending (interrupt and bulk).
    func endpointIn(address: UInt8) -> USBInResult

    /// Port reset (or Disable Slot/Reset Device): return to the default state —
    /// configuration 0, boot protocol (HID), report queues flushed, BOT state
    /// machine idle, pending class request state cleared.
    func reset()

    /// Re-arm hook: the controller installs a thread-safe callback so the device
    /// can announce "a report is queued now". A device that has just appended a
    /// report to an empty outgoing queue calls it; the controller may then
    /// complete a pending interrupt-IN TD. Devices must call it *without* holding
    /// their own lock (see §5). The callback takes the sender so one shared
    /// closure can be installed on every device.
    func setDataReady(_ callback: (@Sendable (_ device: USBDevice) -> Void)?)
}
```

Design notes:

- Data crossing the protocol is **copied** (`[UInt8]`), never guest pointers. At
  V4d speeds (interrupt reports of 8 bytes, bulk reads of a few sectors) the copies
  are irrelevant, and it makes every device unit-testable without `GuestMemory`.
- The controller truncates `dataIn` to `wLength` — HID `GET_REPORT` and SCSI
  `INQUIRY` now match sloppy requests the way real devices do.
- The `noData`/NAK distinction is the only asynchronous part of the protocol and it
  is deliberately one-way: devices never call into the controller except through
  the `setDataReady` callback. No cycles.

### 1.2 `XHCIController.swift` — the host controller

```swift
public final class XHCIController: PCIDevice, @unchecked Sendable {
    /// BAR0 size: capability … PBA all in one 64-bit-style 32-bit BAR.
    public static let barSize: UInt64 = 0x4000
    public static let portCount = 4      // HCSPARAMS1 MaxPorts
    public static let slotCount = 16     // HCSPARAMS1 MaxSlots
    public static let maxEventRingSegments = 15  // HCSPARAMS2 MaxERST

    public init(memory: GuestMemory)

    /// MSI-X delivery, wired to hv_gic_send_msi by main.swift (data = INTID).
    public func connectMSI(_ signal: @escaping (_ address: UInt64, _ data: UInt32) -> Void)

    /// Attach a device to a root port (1-based xHCI port number, 1…4).
    /// Idempotent: attaching over an occupied port detaches the old device first.
    public func attach(_ device: USBDevice, port: Int)

    /// Detach whatever occupies the port (port number 0 detaches nothing).
    public func detach(port: Int)

    /// Thread-safe from any thread: polls the device's interrupt endpoints and,
    /// if a TD is pending for it and data is now available, completes that TD and
    /// raises the interrupt. Called by the HID devices' data-ready callback from
    /// the host UI thread.
    public func pollDevice(_ device: USBDevice)
}
```

PCI identity (owned by the controller, following `NVMeController`'s shape):

- `vendorID = 0x5848` ("XH"), `deviceID = 0x0003`, `revisionID = 0x01`,
  `classCode = 0x0C_03_30`, subsystem 0x5848/0x0003, `interruptPin = 1` (INTA).
  Own IDs, not QEMU's (per the research note).
- `bars = [PCIBar(size: 0x4000), nil, nil, nil, nil, nil]`. The VMM host bridge
  (`PCI.swift`) only models 32-bit non-prefetchable BARs and that is fine: a 64-bit
  AC64 flag in the *xHCI capability* only describes guest context pointers, not the
  PCI BAR. Nothing in Linux/edk2/Windows requires the BAR itself to be 64-bit.
- `capabilities = [PCICapability(id: 0x11, body: msixCapabilityBody())]`, one MSI-X
  capability; the host bridge places it at config offset 0x40 and owns id/next.
  Message Control (u16 body bytes 0…1): bits 10:0 = Table Size − 1 = 0, bit 14
  Function Mask, bit 15 Enable, all else 0. Table Offset/BIR (bytes 2…5) =
  `0x3000 | 0`; PBA Offset/BIR (bytes 6…9) = `0x3800 | 0`. Live readback of the
  control word via `capabilityBody(capabilityIndex:)` exactly like
  `NVMeController`; writes land in `capabilityWrite(capabilityIndex:...)`.
- Interrupt plumbing copies `NVMeController`: `connectInterrupt` gives INTx level;
  `connectMSI` gives the MSI-X path; `Effects` collects post-lock work. Raising is:
  MSI-X vector 0 if enabled && !function-masked && !vector-masked, else INTx while
  `XHCIController.pendingInterrupt()` is true (see §3.6).

### 1.3 `USBKeyboard.swift` and `USBTablet.swift` — HID devices

```swift
/// USB HID boot-protocol keyboard on a root port. Thread safe: key events arrive
/// from the host UI thread while the vCPU thread polls.
public final class USBKeyboard: USBDevice, @unchecked Sendable {
    public init()

    /// Queues a key press. `usage` is a HID usage ID from the keycode page
    /// (0x04..0xE7), e.g. 0x04 = 'a', 0x28 = Enter, 0xE0..0xE7 = modifiers.
    /// Modifier usage IDs (>= 0xE0) set/clear one modifier bit instead of a slot.
    /// Auto-repeat is the caller's business; repeated calls just queue again.
    public func keyDown(usage: UInt8)

    /// Queues a key release. Releasing an unpressed usage is ignored.
    public func keyUp(usage: UInt8)

    /// Queue semantics (reviewer's change: a FIFO, not a single slot, so a press
    /// and release that both happen before delivery are not lost). Each
    /// press/release updates the current 8-byte boot report (modifier bitmap,
    /// reserved byte, 1..6 key array usages; a 7th simultaneous key gives the
    /// ErrorRollOver report, usage 0x01 in all six slots, per HID 1.11 App. B).
    /// When the new report differs from the last *queued* report it is appended
    /// to a FIFO of at most 32 reports; when full, the oldest is dropped (the
    /// last report always reflects the current state). `endpointIn` pops the
    /// oldest; an empty FIFO answers `.noData`. Releasing all keys must produce
    /// at least one all-zero report.
    public func releaseAll()
}

/// USB HID absolute-position tablet (3 buttons, 16-bit absolute X/Y in
/// 0...32767, 8-bit relative wheel). Thread safe like the keyboard.
public final class USBTablet: USBDevice, @unchecked Sendable {
    public init()

    /// Queues one pointer report. `x`/`y` are clamped to 0...32767, `wheel` to
    /// -128...127 (consumer: the host UI divides its own pointer position by
    /// its screen size). Buttons are simple on/off bits.
    public func pointerMove(x: UInt16, y: UInt16, buttons: UInt8, wheel: Int8)

    /// FIFO like the keyboard (at most 32 reports). Coalescing (reviewer's
    /// change): a `pointerMove` replaces the newest undelivered report only if
    /// its buttons are equal and its wheel is 0 (pure motion); a button change
    /// or wheel movement is always appended, so clicks are never lost.
}
```

HID class requests both devices accept (in `controlTransfer`, recipient interface 0):
`GET_REPORT` (input report 0 — responds with the current report *without* popping
the queue), `SET_REPORT` (output report: keyboard stores the LED byte, answers
`.dataAccepted(count: 1)`; tablet accepts and ignores), `SET_IDLE`/`GET_IDLE`
(latch and return a duration byte, default 0), `SET_PROTOCOL`/`GET_PROTOCOL`
(boot=0/report=1 — accept, latch, but *always emit boot-format reports*; both
are 8 bytes and identical for these two report descriptors, which is legal and
what the research note recommends). Unknown requests stall; EP0 never stalls
otherwise. `stringDescriptor` for the keyboard returns language 0x0409 strings at
indices 1..3 (manufacturer "Intersect", product "Intersect USB Keyboard", serial
"0"); edk2 `UsbKeyboardDxe` reads strings on enumeration but tolerates a stall
— the keyboard provides them anyway.

### 1.4 `USBBOT.swift` + `SCSICDROM.swift` — mass storage

```swift
/// USB bulk-only transport state machine (BOT 1.0 §5). One instance per LUN.
/// The BOT layer owns: CBW tag tracking, data-phase direction bookkeeping, CSW
/// emission (tag = CBW tag, residue rule §5.3), the two class requests
/// (Mass Storage Reset FFh, Get Max LUN FEh -> 0), and the stall discipline of
/// §5.3.1/§5.4.1 (a failed/bad CBW stalls *both* bulk endpoints until the next
/// Mass Storage Reset or SET_FEATURE endpoint halt clear; on a phase error the
/// device may stall just the affected direction; after any stall the host may
/// clear both endpoints and still fetch the CSW, so the CSW state is retained
/// across a reset-recovery).
public protocol BOTMedia: AnyObject {
    /// SCSI OpCode handling: build the data-in payload for the command bytes,
    /// or return a status. See SCSICDROM below.
    func execute(command: [UInt8], outData: [UInt8]) -> BOTMediaResult
    func formatUnitData() -> [UInt8]   // unused convenience, may return []
}

public enum BOTMediaResult: Equatable, Sendable {
    case dataIn([UInt8])
    case status(phase: BOTStatusInfo)  // no data stage, immediate CSW status
}

public struct BOTStatusInfo: Equatable, Sendable {
    public var senseKey: UInt8
    public var asc: UInt8
    public var ascq: UInt8
    public init(senseKey: UInt8, asc: UInt8, ascq: UInt8)
}

/// CD-ROM: SCSI peripheral device type 5, 2048-byte sectors, read-only.
public final class SCSICDROM: BOTMedia, @unchecked Sendable {
    /// `fileDescriptor` must be opened O_RDONLY; size must be a multiple of
    /// 2048 bytes (a partial trailing sector is an error at init).
    public init(fileDescriptor: Int32) throws

    public func execute(command: [UInt8], outData: [UInt8]) -> BOTMediaResult

    /// Last sense data, for REQUEST SENSE. Cleared to NO SENSE on each command
    /// returning GOOD, per SPC-3 §4.4.3.
    public var pendingSense: BOTStatusInfo { get }
}

/// The BOT device as seen by the controller's USBDevice conformance.
public final class USBMassStorageBOT: USBDevice, @unchecked Sendable {
    public init(media: BOTMedia)
    public var maxLUN: UInt8 { get }   // always 0; Get Max LUN returns this
}
```

SCSI command set (SPC-3 / MMC-3; multi-byte SCSI fields are BIG endian, see §6):

`INQUIRY` (12h), `TEST UNIT READY` (00h), `REQUEST SENSE` (03h),
`READ CAPACITY(10)` (25h), `READ(10)` / `READ(12)` (28h/A8h),
`MODE SENSE(6)` (1Ah) and `MODE SENSE(10)` (5Ah) with page 2Ah,
`GET CONFIGURATION` (46h, profile list then current profile 0008h),
`READ TOC` (43h, format 0), `GET EVENT STATUS NOTIFICATION` (4Ah, media class),
`PREVENT ALLOW MEDIUM REMOVAL` (1Eh, ignored), `START STOP UNIT` (1Bh, ignored).
Everything else → CHECK CONDITION with ILLEGAL REQUEST / 20h 00h ("invalid
command operation code") and a stall on the bulk endpoints per BOT (§5.4.1
"stall IN then CSW" — after clearing the stall the host reads a CSW whose status
signals CHECK CONDITION, then issues REQUEST SENSE).

Sector cache: `SCSICDROM` may read ahead at most one sector into an internal
buffer only if it simplifies the file I/O; otherwise plain `pread` per request.

## 2. Register map

Every register is 32-bit little endian. Offsets below are BAR0 offsets. "Re" marks
the reset value after `XHCIController.init` (and after HCRST). RW/RO/RW1C as noted;
bit positions are the ones now confirmed from `xhci-port.h` / QEMU `hcd-xhci.h`;
register **offsets** inside the operational region follow Linux `struct xhci_op_regs`
(**UNVERIFIED against the xHCI PDF** — re-pin §5.4 table numbers when implementing,
the OFFSETS themselves are listed here so files agree with each other).

### 2.1 Capability registers (0x0000…0x003F), all RO

| Offset | Register | Reset / read value | Notes |
|---|---|---|---|
| 0x00 | CAPLENGTH (u8) | 0x40 | |
| 0x02 | HCIVERSION (u16) | 0x0100 | xHCI 1.0 |
| 0x04 | HCSPARAMS1 | `(MaxPorts<<24) \| (MaxIntrs<<8) \| MaxSlots` = `(4<<24)\|(1<<8)\|16` = 0x0400_0110 | RO |
| 0x08 | HCSPARAMS2 | 0x0000_000F | SPR=0, MaxERST=15 (encoded 4 low bits as MaxERST−1 = 14, **UNVERIFIED**: research note gives QEMU's whole-dword value 0xF, keep 0xF) |
| 0x0C | HCSPARAMS3 | 0x0000_0000 | |
| 0x10 | HCCPARAMS1 | 0x0008_0001 | AC64=1 (bit 0), CSZ=0, PPC=0 (PP reads 1), xECP=0x0008 → extended caps at 0x20 |
| 0x14 | DBOFF | 0x0000_2000 | |
| 0x18 | RTSOFF | 0x0000_1000 | |
| 0x1C | HCCPARAMS2 | 0x0000_0000 | reads as zero, absent in 1.0 |

Extended capability at 0x20 — USB 2 Supported Protocol (one, 4 dwords):

| Offset | Value | Meaning |
|---|---|---|
| 0x20 | 0x0200_0402 | CapID 2 (Supported Protocol), Next = 0 (last), Minor 0, **Major 2** |
| 0x24 | 0x2042_5355 | "USB " |
| 0x28 | 0x0000_0401 | CPO = 1 (first port is port 1), CPC = 4 (all four ports) |
| 0x2C | 0x0000_0000 | poster("n/a") — spec requires 'b' fields: 0 |

(Optionally prepend a second Support Protocol cap for USB 3 — **do not**; the
research decided all-USB2 ports, CPO/CPC say ports 1–4.)

### 2.2 Operational registers (0x0040…0x043F)

| Offset (op-relative) | Register | Reset | Access |
|---|---|---|---|
| +0x00 | USBCMD | 0x0000_0000 | RW: bit 0 RUN, bit 1 HCRST (RW1S, self-clearing), bit 2 INTE, bit 3 HSEE(0), bits 7:6 interrupt threshold control = 0 |
| +0x04 | USBSTS | 0x0000_0001 | RO + RW1C: bit 0 HCH (1 = halted), bit 2 HSE (RW1C, 0 here), bit 3 EINT (RW1C), bit 4 PCD (RW1C), bit 8 SSS (RO 0), bit 9 RSS (RO 0), bit 10 SRE (RO 0), bit 11 CNR (RO 0), bit 12 HCE (RO 0). ENE is **not** in USBSTS (that bit is PCD); the enabled-slot count lives in the command completion, not here |
| +0x08 | PAGE SIZE | 0x0000_0001 | RO (4 KiB) |
| +0x0C | reserved + notification control bits | 0 | reads 0, writes ignored |
| +0x14 | DNCTRL | 0x0000_0000 | RW (device notifications; 16 bits unused with no USB3) |
| +0x18 | CRCR | 0x0000_0000 | RW while halted: bits 5:0 keep cycle-state bit 0, bits 63:6 the 64-byte-aligned command ring base (AC64 → full 64 bits); writes while running are ignored and log a warning |
| +0x30 | DCBAAP | 0x0000_0000 | RW, 64-bit |
| +0x38 | CONFIG | 0x0000_0000 | RW: bits 7:0 MaxSlotsEn. Writing > MaxSlots is clamped |
| +0x3C–0x3FF | reserved | 0 | writes ignored |

USBSTS semantics in detail:

- After init and after a completed HCRST: HCH=1, EINT=0, PCD=0 (until a device
  is attached AND RUN=1 — §4.2), CNR=0. Writing RUN=1 clears HCH. Writing RUN=0
  sets HCH (stop; the controller finishes the in-flight doorbell and stops
  touching rings).
- INTE=0 must not mask EINT/PCD *setting*; it only gates the interrupt (the
  driver's EINT handler still finds the bits). (Matches the classic EHCI rule,
  and xHCI's: USBSTS reports regardless of interrupts.)
- HCRST: set CNR, reset USBCMD (except the write's own RUN state → RUN=0),
  USBSTS=EINT/PCD cleared, CRCR=DCBAAP=CONFIG=0, port registers reset (CCS kept:
  devices stay attached), slots all disabled (Disable Slot semantics of §4,
  silently, without events), event ring pointers untouched (runtime registers
  survive — xHCI HCRST does NOT reset the runtime/interrupter registers,
  **UNVERIFIED**: confirm in §5.4.1.1 that only operational registers reset),
  clear CNR. Do all of this synchronously inside the BAR write (no timers).
- EINT is set whenever the controller installs an event on the event ring and
  IMAN transitions to IP set — i.e. EINT mirrors "one or more events since the
  last read/clear". PCD is set on every port-change event enqueue. Both are
  cleared by a write of 1 to the bit (write of the whole dword with that bit set;
  write-1-to-clear per bit — for simplicity also tolerate a full-dword write
  with the bit set; do **not** clear on read).

Pseudo-`PORTSC` write rule (ports, op+0x400+0x10i): writes mask out everything
except: RW bits (PP ignored since PPC=0 — reads 1; PORTfWrLwStrobe worthless
without LPM; port indicator 15:14 allowed but ignored), the change bits are
**write-1-to-clear** (CSC/PEC/WRC/OCC/PRC/PLC/CEC at 17,18,19,20,21,22,23), PR
bit 4 is RW1S (self-clears), PLS bits 8:5 + Link State Write Strobe bit 16 are
accepted and mostly ignored (no LPM).

### 2.3 Port register sets (0x0440…0x047F), four sets at op+0x400, stride 0x10

| Offset | Register | Reset (empty port) | Access |
|---|---|---|---|
| +0x0 | PORTSC | 0x0000_08A0 (empty) | see below. Bit 9 PP=1 always (PPC=0) |
| +0x4 | PORTPMSC | 0x0000_0000 | RW (L1 stuff ignored, keep written value; USB2: L1S/HIRD/RWE bits may read back — return the written value, it is never acted on) |
| +0x8 | PORTLI | 0x0000_0000 | RO (USB2: reads 0) |
| +0xC | PORTHLPMC | 0x0000_0000 | RW (ignored, stored) |

PORTSC bit map (masked to the implemented bits; confirmed positions):

| Bit | Name | Behaviour |
|---|---|---|
| 0 | CCS Current Connect Status | RO: 1 while a device is attached |
| 1 | PED Port Enabled/Disabled | RW1CS: writing 1 while the port is enabled disables it and sets PEC; writing 0 does nothing. PR completion sets it; error paths clear it |
| 3 | OCA Over-current Active | RO 0 (no OC) |
| 4 | PR Port Reset | RW1S: 1 begins reset (device.reset(), then PRC fire; self-clears immediately in this model — the "5 ms of reset time" need not be simulated: finish reset *before* returning the read* be careful: finish it in the same write, since PRC must be readable on the *next* read) |
| 8:5 | PLS Port Link State | RO: 0 (U0) when port enabled, 7 (Polling) during reset **or keep 0 always** (recommended: always 0; Linux and edk2 do not gate on it for USB2 devices, **UNVERIFIED for Windows** but Windows queries PORTSC after PR-clears and checks CEC/PRC only — keep 0) |
| 9 | PP Port Power | RO 1 (PPC=0) |
| 13:10 | Port Speed | RO: 3 for high speed (all V4d devices are high speed), 0 when not connected |
| 17 | CSC Connect Status Change | RW1C: set on attach and detach (only while RUN=1; transitions while halted must latch them and fire on RUN — see §4.1) |
| 18 | PEC Port Enabled/Disabled Change | RW1C: set when PED changes for any reason other than PR completing (spec: also on PR-complete *allowed*; set on disabled-by-error only in V4d) |
| 19 | WRC Warm Reset Change | RW1C: 0 forever (no warm reset on USB2) |
| 20 | OCC Over-current Change | RW1C: 0 forever |
| 21 | PRC Port Reset Change | RW1C: set when PR self-clears |
| 22 | PLC Port Link State Change | RW1C: 0 forever (PLS never changes) |
| 23 | CEC Port Config Error Change | RW1C: 0 forever |

Reset value of PORTSC for a **connected** port (after `attach(_:port:)`): CCS=1 and
speed bits = 3 → 0x0000_0CA0, plus CSC latched per §4.1. Empty: 0x0000_08A0.

### 2.4 Runtime registers (0x1000…0x103F), one interrupter

MFINDEX at runtime+0x00, **reads 0x0000** always (the research note: QEMU returns 0;
the xHCI spec permits MFINDEX to be unimplemented... actually QEMU implements a
running MFINDEX; returning 0 constantly is fine for non-isochronous controllers and
matches the note's decision — keep 0 and **UNVERIFIED** it stays acceptable for
Windows isochronous-free operation).

Interrupter register set 0 at runtime+0x20 (only set; MaxIntrs=1):

| Offset (rel 0x1020) | Register | Reset | Access |
|---|---|---|---|
| +0x00 | IMAN | 0x0000_0000 | bit 0 IP: RO to the guest's writes? **Implement as**: reads report the current pending state; writing 1 clears IP (a write of 0 has no effect), bit 1 IE RW |
| +0x04 | IMOD | 0x0000_0000 | RW; IMODC bits 31:16, IMODI bits 15:0; see §3.6 — accepted and (mostly) ignored |
| +0x08 | ERSTSZ | 0x0000_0000 | RW; number of event ring segment table entries; writing 0 stops event delivery (events keep queueing internally — §3.5) |
| +0x0C | reserved (padding to 8-alignment) | 0 | |
| +0x10 | ERSTBA (64-bit) | 0x0000_0000_0000_0000 | RW: call it "sticky" — after a write with the low bit (busy) clear the controller may cache entries; a write while running is legal (Linux reprograms ERSTBA during driver init after HCH=0: xHCI says driver must halt before reprogramming ERSTBA; still handle reprogram-while-halted gracefully — when HCH=1 everything is frozen anyway) |
| +0x18 | ERDP (64-bit) | 0x0000_0000_0000_0000 | RW: bits 3:0 are "EHB"/handle bits and ignored; bits 63:4 the guest's event ring dequeue pointer; a write with bit 3 (EHB=1) requires the controller to re-evaluate pending events **and clears IMAN.IP** (xHCI 1.0: "software writes ERDP with EHB set to indicate it has finished processing" — V4d: **every** ERDP write clears IP; matches QEMU behaviour note §5.5.2.2) |

### 2.5 Doorbells (0x2000…0x20FF)

DB 0 (offset 0x2000): command ring doorbell, value ignored. DB slot n at
0x2000 + 4×n (n = 1…MaxSlots): bits 7:0 = endpoint-id (DCI; 1 = EP0 ctrl,
2 = EP1 OUT, 3 = EP1 IN, 4 = EP2 OUT … per xHCI 1.2 §4.5.1), bits 15:8
stream ID = 0. Doorbell writes for unknown slots/endpoints produce no event and no
exception (log under a debug flag: an OS in trouble rings non-existent doorbells).
DB stride 4 with the following 28 bytes reading 0 (xHCI 1.2 §5.6: DB n lives at
DBOFF + 4×n; Linux `dba->doorbell[slot]` and edk2 `DBOff + SlotId*sizeof(UINT32)`
both use the 32-bit stride).

### 2.6 MSI-X table / PBA (BAR0 0x3000 / 0x3800)

One vector × 16 bytes: Message Address u64, Message Data u32, Vector Control
(bit 0 = mask). PBA at 0x3800: one u64, bit 0 = vector 0 pending. All of it exactly
like `NVMeController`'s MSI-X block at BAR offsets 0x2000/0x3000, so copy the
patterns from `NVMe.swift`: `msixTableBytesLocked()`, `writeMSIXTableLocked()`,
`pbaBytesLocked()`, pending-in-PBA while masked, Function Mask handling, Enable
clearing dropping pending messages.fli

## 3. Data structures

### 3.1 TRB layout (all rings, 16 bytes, little endian)

| Dword | Bits | Field |
|---|---|---|
| 0 | 63:0 | Parameter: buffer pointer / CBW payload address / Setup payload |
| 1 | 31:0 | Status: transfer length, interrupt target slot-id etc. |
| 2 | 31:24 | reserved/BYP (event rings: interrupter target) |
| 2 | 23:17 | reserved |
| 2 | 16 | BEI (interrupter target BE) / IPC (event: interrupt pending) |
| 2 | 15:10 | **TRB Type** |
| 2 | 9 | Evaluate flag (contexts) / reserved |
| 2 | 8 | reserved |
| 2 | 7 | **Chain (CH)** |
| 2 | 6 | **Interrupt on Short Packet (ISP)** |
| 2 | 5 | **Interrupt on Completion (IOC)** |
| 2 | 4 | Immediate Data (ID) — accepted, unused (Linux xhci_hcd sometimes sets ID on Normal TRBs; harmless to ignore: **UNVERIFIED** which V4d guests use it) |
| 2 | 3 | reserved |
| 2 | 2 | DIR (Data Stage TRB / Address Device BSR) |
| 2 | 1 | reserved |
| 2 | 0 | **Cycle bit** |

Confirm field positions during implementation against §6.4.4; the layout above
matches QEMU's `xhci_trb` encoding and Linux's `struct xhci_generic_trb`.

TRB types handled (others → Command Completion with TRB Error, or Transfer Event
with TRB Error, or simply skipped — **skipping is the safe default** for reserved
transfer types; for command types answer with an event; see §3.3/§3.4):

Transfer: Normal 1, Setup Stage 2, Data Stage 3, Status Stage 4, Link 6, No-Op 8.
Command: Enable Slot 9, Disable Slot 10, Address Device 11, Configure Endpoint 12,
Evaluate Context 13, Reset Endpoint 14, Stop Endpoint 15, Set TR Dequeue Pointer 16,
Reset Device 17, No-Op 23.
Event (produced): Transfer Event 32, Command Completion 33, Port Status Change 34.
Event (never produced): 35…: Bandwidth Request 35, Doorbell 36, Host Controller 37,
Device Notification 38, MFINDEX Wrap 39.

Completion codes used (confirmed against QEMU `hcd-xhci.h`, correcting the note):

| Code | Name | Used by |
|---|---|---|
| 1 | Success | all events |
| 2 | Data Buffer Error | rare (guest RAM out of range) |
| 3 | Babble Detected | never |
| 4 | USB Transaction Error | never |
| 5 | TRB Error | malformed TRB, bad TRB type, ring out of range, Configure with no endpoint |
| 6 | Stall Error | EP0 stall, bulk stall (BOT) |
| 7 | Resource Error | never |
| 9 | No Slots Error | Enable Slot when all 16 are in use |
| 11 | Slot Not Enabled Error | commands/events naming a disabled slot |
| 12 | Endpoint Not Enabled Error | events naming a disabled endpoint |
| 13 | Short Packet | IN transfers that return fewer bytes than the TD length |
| 15 | Ring Overrun / never | — |
| 19 | Context State Error | Address Device on an addressed slot, Configure on a disabled slot etc. |
| 20 | Event Ring Full Error | when the internal event queue would overflow: **queue-and-drop is illegal**, see §3.5 |
| 21 | **Event Ring Full Error** (correction of the note's "20") | ERSTSZ too small / guest never updates ERDP: set when the event ring has no space and the internal queue holds its cap (say 64 events — then hold and set USBSTS.EINT? No: xHCI sets an Event Ring Full event? No: xHCI sets **Event Ring Full Error as an event** when the event ring wraps to a full state, so implement: when the ring is full, place a *sticky* internal flag; once space exists place an "Event Ring Full" event then the next real events; guests see it and enlarge the ring) |
| 22 | Incompatible Device Error | never |
| 25 | Command Aborted | never (no command abort) |
| 26 | **Stopped** (correction: "Stopped = 25" in the note) | after Stop Endpoint and Reset Endpoint, for the removed TDs |
| 27 | Stopped Length Invalid | never (no streams) |
| 6/19/5 covered | | |

(When the implementer re-pins §6.4.5's completion-code table: values above follow
the QEMU enum, which is the xHCI 1.2 table's order.)

### 3.2 Contexts (CSZ = 0, 32 bytes each)

Guest memory layout, read once at Address/Configure/Evaluate time:

- **Input Context** = 8-byte Drop flags (DW0) + 8-byte Add flags (DW1) + 24 bytes
  reserved to 32-byte alignment... precisely: Control Context (32 bytes: DW0 A=0..31
  Drop flags, DW1 Add flags, DW2..7 reserved), then Slot Context (32), then Endpoint
  Contexts 1…31 in DCI order (32 each).
- **Slot Context** fields used (offsets in the 32-byte context, bytes, **UNVERIFIED
  bit positions — pin against §6.2.2**): DW1: bits 31:16 Route String (0), bits 23:20
  Speed (3 = high), bits 27:24 Context Entries (highest DCI added); DW2: bits 23:16
  Root Hub Port Number, bits 31:24 Max Exit Latency (0); DW3: bits 15:0 Number of
  outstanding packets etc. (0), bits 31:16 Parent Slot (0); DW4: bits 15:0 Interrupter
  Target (0, MaxIntrs=1); DW5: bits 23:16 **Device Address**; DW3/DW5 arrangement per
  the spec table; DW6: bits 3:0 Slot State (0=disabled/enabled/addressed — pick
  encoded values 0, 1, 2, 3 as "disabled", "default", "addressed", "configured" —
  **UNVERIFIED numeric encoding**: QEMU uses `SLOT_STATE_DISABLED/Addressed/...`
  internal enums, not spec numbers; Linux reads the slot state but does not compare
  against constants, so **any** consistent encoding works; pick and document it).
- **Endpoint Context** fields used (offsets, **UNVERIFIED bit positions**): DW1:
  bits 7:0 EP State (0=disabled, 1=running, 2=halted — same caveat), bits 23:16 Mult,
  bits 30:24 Max Payload; DW2: bits 15:0 **Max Packet Size**, bits 23:16 Interval,
  bits 31:24 CErr (3); DW3: bits 2:0 EP Type (1=iso out, 2=bulk out, 3=intr out,
  4=control, 5=iso in, 6=bulk in, 7=intr in — **verify**), plus LSA/LSI/Max Stream;
  DW4: bits 0 **Dequeue Cycle State (DCS)**, bits 63:4 **TR Dequeue Pointer** (this
  position is cross-checked: bytes 0x10–0x17 of the context, per the research note);
  DW5: bytes 16–19 = Max ESIT Payload (0) + Average TRB Length (DW5, set 8 for
  interrupt, 3072 for bulk — QEMU uses 3072-ish for bulk; value non-critical, set
  3×1024 and **UNVERIFIED**).
- **DCBAA**: 8-byte device-context pointers indexed by slot ID at DCBAAP.

V4d rule: **cache nothing across commands that mutates** — reread the input context
on each command, and write the slot/device context back after Address Device,
Configure Endpoint, Evaluate Context and Reset Device. Endpoints beyond EP0 exist
only after a successful Configure Endpoint.

### 3.3 Rings and the cycle bit

- Transfer and command rings are **guest-produced**: the controller walks from its
  cached dequeue pointer, consuming TRBs whose cycle bit equals its cached cycle
  state; on a Link TRB (type 6) it jumps to the Link's Parameter (segment base)
  and, if the Link's TC bit (bit 1 of dword 3... actually bit 1 of the *third*
  dword? — **Link TRB fields: TC is bit 1 of dword 3** — wait: dword 3 is the
  control dword; TC is **bit 1**? In xHCI, Link TRB control dword: bit 0 cycle,
  bit 1 TC (Toggle Cycle), bit 2 chain...? — **UNVERIFIED: pin the Link TRB's TC
  bit position from §6.4.4**; QEMU reads it as `RTSID`/`TC` in dword 3 bits 1..) —
  if TC set, invert the cached cycle state. Stop walking when the cycle mismatches.
- Event ring is **controller-produced**: the controller writes events at its
  `Event Ring Cycle State`, toggling each time it wraps the last ERST segment.
- Doorbell processing loop (command ring and transfer rings) consumes **at least
  one** TRB per doorbell write (per the note), but should keep consuming until the
  ring is empty — Linux writes commands one at a time; Windows pipelines.
- All ring pointers are 64-bit (AC64=1) and must be checked with
  `GuestMemory.contains(_:length:)` before every access; out-of-range → TRB Error
  event (or for the event ring: internal-queue the events, since a broken event
  ring must not wedge the controller).

### 3.4 Command ring handling

Doorbell 0 → walk command ring, per TRB:

1. Read the 16-byte TRB. If the cycle mismatches → stop. Read type from bits 15:10.
2. Dispatch (each handler performs its guest-memory reads/writes, then enqueues
   a Command Completion Event: `Completion Code` as chosen in the table of §3.1,
   `Command TRB Pointer` = the TRB's address, `Slot ID` = bits 31:24 of the TRB's
   Parameter dword for slot-naming commands).
3. Advance; on Link TRB apply §3.3's rule.

Command semantics (completion codes as listed):

| Command | Behaviour |
|---|---|
| Enable Slot | allocate the lowest free slot ID 1..16; Success + Slot ID; else No Slots Error |
| Address Device (BSR=0) | read Input Context: allocate **device address = slot ID** (simplest legal choice; the address must be 1..127 — MaxSlots=16 keeps it legal), write slot ctx Device Address, Slot State = addressed, EP0 running, dequeue pointer from Input Context's DCI-1 (EP0) endpoint context; write device context back through DCBAA; Success |
| Address Device (BSR=1) | same, Device Address stays 0 (spec: BSR=1 addresses with 0 in default state — the "Block Set Address Request" path for SET_ADDRESS fumbling); **always accept both**, keep own address = slot ID internally |
| Configure Endpoint | with DC=1 in the input's slot context Drop flags... (DC bit is bit 30 of DW1 of the slot context's Add flags? — the deconfigure flag is in the **Input slot context**; **UNVERIFIED position, pin it**): deconfigure all non-EP0 endpoints (pending TDs complete with Stopped), else **process the Drop Context flags first, then the Add Context flags** (xHCI 1.2 §4.6.6; Linux recreates a DCI with add=drop in one command, and the reverse order would delete the endpoint it just created): for each Drop flag, remove the endpoint and complete its pending TDs with Stopped; for each Add flag bit set, copy the endpoint context from the Input Context into the device context and create the endpoint state (ring pointer, DCS, cycle state, Max Packet Size, type), pend nothing. Success. EP0 cannot be dropped (TRB Error) |
| Evaluate Context | copy the slot-context-like fields (Max Exit Latency, Interrupter Target) and any changed Max Packet Size for EP0 from the Input Context; Success. Do **not** reject |
| Reset Endpoint (DCI = 1..31) | EP state → running, TR dequeue pointer unchanged (the spec's Reset Endpoint restarts at the same transfer, unlike the USB RESET_ENDPOINT which rewinds), pending TDs **stay queued**; Success |
| Stop Endpoint | EP state → stopped; every queued TD completes with **Stopped** (26), with its TRB pointer and *residual length* (TD length minus bytes moved — V4d: the full TD length, since stopped TDs have no partial progress) |
| Set TR Dequeue Pointer | set the endpoint's dequeue pointer and DCS from the command's Parameter (bits 63:4 = new dequeue, bit 0 = new DCS); clear halted; pending TDs at the old pointer complete with Stopped (already done by Stop Endpoint if the guest stopped first; if not, complete them now with Stopped); Success |
| Reset Device | EP0 running again, non-EP0 endpoints dropped (pending TDs Stopped), Device Address = slot ID, slot state = default; Success. The USB device sees `reset()` |
| Disable Slot | free the slot: all TDs Stopped, device context pointer zeroed in DCBAA, slot disabled; Success |
| No-Op | Success |

Unknown type → Command Completion with TRB Error.

### 3.5 Event ring, ERST, internal queue

- ERSTSZ ≥ 1 segments (guest writes ERSTBA then ERSTSZ — accept any order).
- The controller caches ERST entries lazily on each event flush: read `base` (u64)
  and `size` (u32, TRBs per segment) per segment.
- An internal queue (`[XHCIEvent]`, capacity 64) sits between event production and
  the event ring: every event enqueue (a) appends internally, (b) attempts to flush:
  while the queue is non-empty and the event ring has space (next slot's cycle bit
  written with the current event cycle state; "space" = the controller's write index
  has not reached the guest's ERDP), write the event; toggle the event cycle state
  when wrapping past the last ERST segment. If the ring is full, stop flushing,
  keep the queue, and when space appears later flush an **Event Ring Full Error**
  event first (**UNVERIFIED**: xHCI §4.10.2 says the controller may report Event Ring
  Full by an event; QEMU uses an internal buffer with CC_EVENT_LOST for drops —
  prefer QEMU's robustness: queue, and if the queue itself would overflow, drop the
  oldest and note it; do not lose *port status change* or *transfer* events silently
  — the 64-entry queue makes this a non-issue in practice).
- `IMAN.IP` is set whenever an event is placed on the ring (even if the guest
  masks IE — IE only gates the interrupt, never the state). IP is cleared by an
  ERDP write or a write of 1 to IMAN.IP.
- The guest's ERDP read-back includes the controller's current write pointer? —
  no: ERDP reads as **what the guest last wrote** (the guest owns ERDP; the
  controller's write index is internal).

### 3.6 Interrupt moderation and the MSI-X/INTx decision

- IMOD: store IMODC/IMODI; **ignore both** — deliver an interrupt on every flush
  that placed at least one event. Justification (research note): moderation is a
  host-bus band-width nicety; both edk2 and Linux are happy with per-event
  interrupts; Windows writes ~IMODC=400/IMODI=150 and works either way
  (**UNVERIFIED** for event storms under Windows: if Setup floods, add a 400 µs
  coalescing timer *inside* the doorbell write path later — the design keeps the
  hook: `interrupter0.moderationNanos`).
- Interrupt raised when: `IMAN.IE=1` AND `IMAN.IP=1`. Delivery: MSI-X vector 0 if
  `msixEnabled && !functionMasked && !vectorMasked(0)` → `msiSignal(address,data)`;
  otherwise INTx level = 1 while `IMAN.IP && IMAN.IE` (using the same
  pending/PBA discipline as `NVMeController`: a masked MSI-X vector sets PBA bit 0
  and the message is delivered on unmask).
- While `IMAN.IE=0`, no interrupt is signalled but IP still sets (state, not edge).
- With INTx: deassert when IP clears. With MSI-X: messages are edge-like; every
  0→1 IP transition while enabled sends one message; if IP is already set when
  IE turns on, send one message then.

### 3.7 Slot and endpoint bookkeeping inside the controller

Per slot (16): enabled flag, device pointer, port number, device address,
input-context cache, device-context guest address (from DCBAA), per-DCI endpoint
state: ring pointer, cycle state, TRB index within, Max Packet Size, type,
halted flag, pending TD list (each: TRB address, transfer length, chain flag,
IOC flag, direction). Per port (4): device pointer, PORTSC latched change bits,
reset-in-progress flag.

## 4. Control flow (the guest-visible sequence)

### 4.1 Port connect → Port Status Change Event

`attach(device, port)` (called by main.swift **before** the vCPUs start; and by the
input path never): set the port's device, CCS=1, speed=high. If the controller is
running (RUN=1): set CSC, USBSTS.PCD, enqueue Port Status Change Event (TRB type 34,
Parameter = 0, Completion 1, Port ID in bits 23:16... Port ID is placed in the
event's Parameter dword bits 31:24? — **UNVERIFIED encoding: pin the Port Status
Change event's port-ID field position (§6.4.2 says Port ID in dword 0 bits 31:24)**;
Linux's `xhci_handle_event` case TR_PORTCHANGE reads `event->port_id` from
`ev->port_id` which is byte 7... set Parameter bits 31:24 = port number and re-check
in the PDF), fire the interrupt. If halted: latch CSC only; deliver on RUN=0→1
(USBCMD write) — **actually simpler and legal**: xHCI requires the driver to set
RUN before touching rings; on the RUN transition flush every port's latched CSC
through the event path. Detach mirrors this: CCS=0, CSC/PCD/event.

Port Reset (guest writes PORTSC.PR=1): call `device.reset()`, clear PR, set PRC,
PED=1, PEC **set only when the port was previously enabled and the disable is an
error path** — on normal reset completion set PRC + PED only, enqueue another
Port Status Change Event. (PEC on PR-complete would be redundant; the note allows
either; Linux is fine with PRC only. **Decision: PRC only.**)

### 4.2 Enable Slot → Address Device

Guest: Enable Slot → (event: Success, slot ID N) → Address Device with Input
Context. The controller: cache the input context, take the endpoint 0 context from
DCI 1, write the device context (slot + EP0) to `DCBAA[N]`, Device Address = N,
Slot State = addressed. Then the guest enumerates USB-level:

- SET_ADDRESS may be issued by the guest over the control pipe after Address
  Device (xHCI owns real addressing; Linux still sends SET_ADDRESS(0) as part of
  hub enumeration on xHCI — **accept it, answer Success, ignore the number**).
- GET_DESCRIPTOR(Device): the guest enqueues Setup TRB (wValue high byte 1),
  Data Stage TRB (DIR=IN, length 18, chain to Status), Status Stage TRB on the
  EP0 ring, then DB(N, 1). The controller: the Setup Stage TRB's Parameter low
  8 bytes are the bmRequestType/bRequest/wValue/wIndex/wLength packet (little
  endian -- **pin the exact packing: dword0 = 8 request bytes, dword1 = length**,
  vs `USBSetup(bytes:)`), hand it to `controlTransfer`, then walk the chain:
  Data Stage TRBs DMA out to the guest (min(wLength, descriptor bytes passed)),
  the Status Stage completes the TD with a Transfer Event (Success/Short Packet).
- Control writes (SET_CONFIGURATION, SET_IDLE...): Setup → Data Stage (DIR=OUT)
  collect → Status Stage, OR Setup → Status only when wLength = 0. The full 8
  setup bytes must be handed to the device only when the data stage completes
  (or immediately for wLength=0): **implement it as**: buffer the setup packet,
  buffer data-stage bytes, call `controlTransfer` at the Status Stage with the
  collected bytes — this is the natural single-call point and matches
  `USBControlResponse.dataAccepted`.
- A stalled EP0 (`controlTransfer` → `.stall`): Transfer Event with Stall Error on
  the offending data/status TRB, EP0 halted; the next Setup TRB automatically
  clears the halt (xHCI does not require Reset Endpoint for halt recovery on a
  control endpoint after a new Setup — **UNVERIFIED**: pin whether the guest
  must issue Reset Endpoint; Linux/edk2 do not, they just enqueue a new Setup
  TRB. Accept Reset Endpoint on EP0 as well: Success, no pointer change.)

### 4.3 Configure Endpoint → interrupt-IN polling

Configure Endpoint copies the endpoint contexts for the DCIs the input context's
Add Context flags name. **DCI numbering (xHCI 1.2 §4.5.1)**: DCI = 2 × endpoint
number + direction + 1, with direction 1 = IN; DCI 1 is EP0 and is the **only**
control endpoint (there is no separate DCI 2 for EP0 IN). So EP1 OUT is DCI 2,
EP1 IN is DCI 3, EP2 OUT is DCI 4. For our devices: keyboard EP1 IN interrupt
(DCI 3), tablet likewise, CD-ROM EP1 OUT (DCI 2) + EP1 IN (DCI 3), both bulk.
A doorbell for DCI 1 is a control transfer; every DCI ≥ 2 is a normal endpoint.

Interrupt-IN TD semantics (the NAK rule the whole design hinges on):

1. Guest enqueues a Normal TRB (length = max report size 8, IOC=1) on EP1 IN and
   rings DB(N, DCI=3).
2. Controller calls `endpointIn`. On `.data(bytes)`: DMA the bytes to the TRB's
   buffer, complete the TD with a Transfer Event (Success, residual 0 or Short
   Packet if the TRB was longer than the report), set IMAN.IP, interrupt.
3. On `.noData`: **keep the TD pending** — no event, no consumption of the TRB
   (the controller's dequeue pointer does not advance past it). The guest's
   driver sees nothing, exactly like real hardware NAKking the IN token.
4. Later, the host UI thread queues a report and calls `pollDevice(device)` (via
   the installed `setDataReady` callback): the controller re-invokes
   `endpointIn`; on `.data` the pending TD completes as in step 2, **on the vCPU
   thread never — on the UI thread**, §5 defines what that means: the completion
   (guest-RAM writes to the TRB buffer, event-ring write, IP set, interrupt
   raise) is safe to perform under the controller lock, and the interrupt raise
   must be thread safe by construction (the effects/`raiseSPI` path of
   `PCIHostBridge` already is).
5. Multiple chained interrupt TRBs: complete chain-wise, one event per chain
   (the interrupt endpoints of HID devices get single-TRB TDs from Linux; the
   chain flag is honoured but never expected).

There is no interrupt-OUT endpoint in V4d, so OUT interrupt TD creation is a
TRB Error (or accept-and-Success — take TRB Error, no device uses it).

Polling *by* the controller (time-driven) is deliberately absent: real xHCI
hardware polls the device at the endpoint interval; our devices are passive
(packet arrival is host-driven), so a pending TD + data-ready callback is
equivalent and avoids timers entirely. Document this deviation (it is invisible
to the guest: the guest always has a TD pending; data arrival timing is what a
real device would do — and neither Linux nor edk2 checks the polling cadence).

### 4.4 Bulk transfers for BOT (CBW/data/CSW)

- **CBW (31 bytes) OUT TD**: `endpointOut` on EP1 OUT hands the bytes to the BOT
  layer; the controller completes the TD normally (Success). The BOT layer
  decodes: CBW signature 0x43425355 "USBC", tag, data length, flags (0x80 = IN),
  LUN (must be 0), CB length 1..16, else "bad CBW" → stall both bulk endpoints
  and retain the failed state until Mass Storage Reset (BOT §5.3.1 says: a
  bad CBW means *stall both EPs*, and the device keeps stalling until reset).
- **Data phase**: the host enqueues IN TDs (for a read) — for each TRB, call
  `endpointIn` on EP1 IN which asks the BOT media stack for the next chunk: on
  `.data`, DMA + complete (chain continues until the data length is exhausted);
  the SCSI layer returns exactly `min(remaining, TRB length)` per call, driving
  to Short Packet/Success naturally. OUT data (WRITE commands — none on a
  read-only CD; SEND DIAGNOSTIC etc. also default to accept-and-ignore) is the
  mirror.
- **CSW (13 bytes) IN TD**: after the data phase, the BOT layer produces the
  CSW — signature "USBS", tag = CBW's tag, `dCSWDataResidue = CBW.dCBWDataTransferLength
  − actually-transferred`, `bCSWStatus`: 0 = success, 1 = command failed (host
  must issue REQUEST SENSE), 2 = phase error (host must reset). The controller
  delivers it on the next IN TD (Linux sends exactly a 13-byte IN after the
  data phase).
- **Stalls and recovery**: a SCSI CHECK CONDITION → `bCSWStatus = 1`, and if
  the command had an OUT after a failed IN (or vice versa) the direction EP is
  stalled. The guest's recovery (usb-storage driver + sr_mod): clear halt
  (Reset Endpoint + Set TR Dequeue Pointer via xHCI), issue REQUEST SENSE
  (a fresh CBW → CSW cycle). So the xHCI side must survive, in order:
  Stop Endpoint (TDs Stopped) → Set TR Dequeue Pointer (clear halted, new DCS)
  → new doorbell → new transfer. **The Set TR Dequeue Pointer DCS bit must be
  honoured** (guests write DCS=1 after clearing; the next TRB consumed is the
  one at the new pointer with matching cycle).
- **BOT Reset (class request FFh) and Set Feature Endpoint Halt clears**: the
  controller clears the endpoint's halt on the Reset Endpoint/Set TR Dequeue
  path only. The BOT layer's reset request flushes the CBW state machine —
  the two are independent: a USB-level Mass Storage Reset must *not* be visible
  to xHCI rings (the guest keeps its rings).

### 4.5 Stop Endpoint / Disable Slot / Reset Device / HCRST

- Stop Endpoint: all queued TDs complete with Stopped (26), the endpoint enters
  the stopped state; doorbells while stopped do nothing (no events).
- Disable Slot: TDs Stopped, endpoints torn down, port unaffected.
- Reset Device: EP0 reset to running with the *existing* dequeue pointer,
  non-EP0 endpoints torn down (TDs Stopped), Device Address = slot ID, Slot
  State = default; device context rewritten; USB `device.reset()` called.
- HCRST (§2.2): everything except runtime registers and port attach state.

## 5. Threading and locking

Threads that touch the controller:

1. **vCPU threads** — BAR reads/writes (they run the guest), therefore: register
   access, doorbell processing, command ring walking, transfer rings, event
   enqueue, interrupt raises.
2. **Host UI thread** — HID input injection (`keyDown`, `pointerMove`) and, via
   the `setDataReady` callback, `XHCIController.pollDevice`.
3. **main.swift before vCPUs start** — `attach(_:port:)`.

Locking model (one lock, the `NVMeController` shape):

- `XHCIController` has a single `NSLock` guarding **all** controller state
  (registers, ports, slots, rings, event queue, MSI-X state). Every `barRead`/
  `barWrite`/`capabilityWrite`/`attach`/`detach`/`pollDevice` takes it.
  Interrupt callbacks are captured under the lock into an `Effects` struct and
  invoked after `unlock()` — same as `NVMeController.apply(effects:)`.
- HID devices have their own locks: `USBKeyboard`/`USBTablet` use an `NSLock` to
  guard the report queue; `keyDown`/`keyUp`/`pointerMove` take the device lock,
  build the report, and (if transitioning empty→non-empty) invoke the
  `dataReady` callback **outside** the device lock. Callback implementations are
  `@Sendable`.
- `pollDevice` (UI thread) takes the controller lock, checks the device's
  pending TDs, polls `endpointIn` (which takes the device lock in turn — always
  controller-lock-then-device-lock, never the reverse), and does the completion.
  Deadlock rule: the controller must never call a device method while holding
  the device's own lock; a device's callback into the controller must never
  take the device lock — enforced by "copy then release, then call".
- BOT/SCSI runs entirely on the vCPU thread (bulk transfers are doorbell-driven);
  `SCSICDROM.exECT` needs no lock; `pread` from the vCPU thread is fine.
  `SCSICDROM` is `@unchecked Sendable` only because the protocol requires it
  (single-threaded use). Guard `pendingSense` with the same simplicity: it is
  only touched from the vCPU thread.
- `GuestMemory` access already happens from multiple threads in V4
  (`vmm_research/notes/v4-smp.md`); the buffered event-ring writes and TRB DMA
  under the controller lock are consistent with that: **no extra copy is needed
  because the controller lock serialises all ring writes** (vCPU-0 and vCPU-1
  doorbells both serialise on the controller lock before touching rings).

Rules written as invariants for the tests to assert:

- No device method is ever called while holding a device lock.
- Every interrupt callback captured under the lock is invoked outside it.
- `pollDevice` never blocks: it may not acquire the device lock twice.
- The controller never touches `GuestMemory` without the controller lock held.

## 6. SCSI command set for the CD-ROM (SCSICDROM)

All responses below are **the exact bytes for a read-only CD-ROM with no media
changes**, sector size 2048. Multi-byte fields are big endian per SCSI. "Capacity"
= total 2048-byte sectors of the backing file (`sectors = size / 2048`,
`lastLBA = sectors − 1`).

### INQUIRY (12h), standard data

`bytes[0] = 0x05` (PDT 5), byte1 = 0x80 (removable) | 0x00; byte2 = vers 0x00
(no claim), byte3 = 0x02 (format: response format 2 per SPC-3), byte4 = reserved
(= 0x25 = 37 more), bytes 8…15 = vendor "INTERSEC " (8, space padded), bytes
16…31 = product "VMM CDROM      " (16), bytes 32…35 = revision "1.0 " (4, space
padded), rest zero. Total length honouring the allocation length (max 36 bytes
inquiry response; a guest asking for 5 gets 5). Byte 7 = 0x00.

`bytes[4] = 35`? — set byte 4 = 0x25 (36 − 1). QEMU's scsi-block style, fine.

**VPD pages** (EVPD bit set in byte 1... `CDF_EVPD`: byte 1 bit 0):
- Page 0x00 (supported VPD pages): `0x00, 0x00 | 0x80? — page code 0x00 DVDCAP,
  page length 3+? — provide pages {0x00, 0x80, 0x83}`: bytes
  `[0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x80, 0x83]` — byte 0
  PDT 5, byte 1 page 0x00, byte 2 reserved, byte 3 = allocation... response to
  VPD page 0x00: byte 4 (page length) = 3, bytes 5,6,7 = supported pages 0x00,
  0x80, 0x83.
- Page 0x80: unit serial number: byte 0 = 0x05, byte 1 = 0x80, byte 2..3 = 0,
  byte 4 (page length) = 4?, bytes 5..12 = "0001" ASCII (any; keep stable, 8
  chars or fewer; length byte must match).
- Page 0x83 (device identification): page length 0x02, one identification
  descriptor: `02 01 00 00` — code set 0x02 (ASCII? — binary), association 0,
  designator type 0x01 (vendor specific... T10 vendor ID based), length byte
  and vendor ID "INTERSEC" + "VMMCDROM000001". Keep one descriptor; the length
  must be internally consistent: **test with an assertion** (see §8).

### TEST UNIT READY (00h)

GOOD, no data. With the image present, always GOOD.

### REQUEST SENSE (03h)

Return 18 bytes. When sense is NO SENSE: `[0x70, 0x00, 0x00, 0x00, 0x00, 0x00,
0x00, 0x0A, ...rest zero]` — byte 0 = 0x70 (current errors, fixed format),
byte 2 = sense key, byte 7 = additional sense length = 10, bytes 12 = ASC,
13 = ASCQ.

After a failed command (CHECK CONDITION was posted): sense key ILLEGAL REQUEST
(0x05), ASC/ASCQ 0x20 0x00 (invalid command operation code); for READ beyond the
last LBA: sense key 0x05 (ILLEGAL REQUEST), ASC 0x21 (LOGICAL BLOCK ADDRESS OUT
OF RANGE), ASCQ 0x00. First read after init: if `md5sum` on Linux is to work
perfectly, no fake "medium not present" is ever returned.

### READ CAPACITY (10) (25h)

8 bytes: last LBA (u32 BE) = `sectors − 1` (cap at 0xFF... for a >2 TiB image
this would need RC(16); up-front decision: clamp V4d images under 2 TiB and
**fail init** if bigger), block length (u32 BE) = 2048.

### MODE SENSE(6) (1Ah) — page 2Ah

Header (4 bytes) for MODE SENSE 6: byte 0 = mode data length (u8, **total minus
itself**), byte 1 = medium type byte 2 = device-specific... The sequence for
page 2Ah (MMc-3 capabilities, "CD-ROM read capabilities"):

Case A - page 2Ah requested (page code 0x2A, PC = 0 current):

- Header (4 bytes): `len-1` (see below, with 8-byte block descriptor count
  decision — **no block descriptor** for V4d), `0x00` (medium type),
  `0x00` (device specific), `0x00` (block descriptor length = 0).
- Page 2Ah (30 bytes): byte 0 = 0x2A, byte 1 = 0x1E (length 30... spec: 28 more
  bytes than the length field, so length byte = 28? — MMC-3 page 2Ah: page
  length byte is 0x1E = 30 **including** the two header bytes? — **UNVERIFIED**:
  pin page 2Ah's exact length from MMC-3 §6.3.11; QEMU's `mode sense page 2A`
  for a CD: `0x2A, 0x0E?`... responses found: length 0x1C or 0x1E; set the
  length field so the total page size is **30 bytes** (bytes 0…29) and assert in
  the unit test. Bytes: byte 2 = 0x00? — read-only ... byte 2 bit 7 "CD-R
  read"=0... all capability bits 0 except: byte 3 bit 5 "CD-ROM read" support?
  Set byte 2 = 0x08? — **deer warning**: the safest minimal that Linux sr愛
  accepts is all-zero capability bits with correct page length. Choose:
  bytes 2…29 all zero except byte 24/25 (number of logical block descriptors
  supported... leave 0). Linux's `sr` driver only reads 毛 page 2Ah for write
  capabilities; zero = read-only).

MODE SENSE(10) (5Ah) same page, 8-byte header: byte 0..1 = mode data length
(u16 BE, total minus itself), byte 2 = medium type, byte 3 = 0x00, block
descriptor length 0 (u32 at bytes 4…7? MS(10) layout: byte 7 = block descriptor
length = 0, bytes 4…6 are WP/DPOFUA/reserved — set 0). Then the same page bytes.

Other page codes: return the page with all-zero body when explicitly requested
with PC=0? — **simpler and stricter**: only page 0x2A (and page 0x00? — no),
else CHECK CONDITION Illegal Request/invalid field in CDB (ASC 0x24). edk2's
UsbMassStorageDxe does not issue MODE SENSE for PDT 5 (verified in the research
note); Windows cdrom.sys issues 2Ah; Linux `sr` issues 2Ah — so only 2Ah
matters. **Decision: page 0x2A only**, others → 0x24 00h. PC≠0 (changeable
values, saved): also 0x24 00h sub-code ("saving parameters not supported" is
ASC 0x39 for SENSE... keep 0x24 "invalid field in CDB" — **UNVERIFIED**: pick
0x39 00h (SAVING PARAMETERS NOT SUPPORTED) per SPC-3 §6.13 for PC bits = 01b
or 10b requests; document and test).

### GET CONFIGURATION (46h)

Return the feature header (8 bytes: data length u32 BE = total after itself +
... "data length" = all bytes after the data-length u32; reserved u16; reserved
u16; then the current profile u16 BE = 0x0008 (CD-ROM)) + the one or two feature
descriptors:

- Feature 0000h (profile list): 4-byte header (feature u16 = 0x0000, flags: bit
  1... `version/current`: byte 3 bit 1 = current, set 1) + profile descriptor
  array: each = u16 profile number + u8 reserved (0x01 for current? — descriptor
  byte is: profile number u16, then byte 0/1: bit 0 = current) → provide the
  single entry: `0x00 0x08 0x00 0x01` (profile 0x0008 CD-ROM, current).
- Feature 0001h (core): u16 feature = 1, byte 2 = 0x0B? (version = 1... core
  feature version bytes+length: length 4? — **UNVERIFIED**: pin MMC-3 feature
  0001h bytes; QEMU emits: `00 01 0B 04 00 00 00 03`? — approximate; test asserts
  only the header + feature 0000h; feature 0001h is OPTIONAL: **omit it** and
  provide only 0000h; Linux/Windows tolerate a single-feature list).

Allocation length: honour it (truncate; data length field still reports the
full size).

### READ TOC (43h), format 0 (TOC)

- Format 0 (TOC, msf bit 0): header u16 BE data length + first/last session
  numbers (byte 2 = first track/session number = 1, byte 3 = last = 1). Then one
  track descriptor per track: byte 0 = 0 (reserved/adr/control... for a data
  track: control 0x4 (data) in bits 7:4 with adr 1 → byte 0 = 0x14), byte 1 =
  track number 1, byte 2 = 0x00 (no next... reserved), bytes 3…6 = start address
  (LBA format if MSF=0: one u32 BE = 0 — track starts at LBA 0; if MSF=1,
  provide the M/S/F encoding of LBA 0 = minute 0, second 2, frame 0... LBA0 in
  MSF = 00:02:00, byte 3-6: `0x00, 0x00, 0x02, 0x00`).
- Track numbers: respond to track-selection queries (track = 0xAA "lead-out"):
  one descriptor with track number 0xAA and start address = last LBA+1 (or
  MSF of it).
- Format 1 (sessions): same as format 0 modulo a session-first/last header
  + a first-track-in-session descriptor... simplest: treat format 1 → CHECK
  CONDITION 0x24 00h (**UNVERIFIED** whether guests need it; Windows cdrom.sys
  reads TOC format 0 and format 1? — observe at integration; if it appears,
  add later: it only serves multi-session drives).
- Format 2 (full TOC) / 3 (raw) / 4 (PMA) → 0x24 00h.

### GET EVENT STATUS NOTIFICATION (4Ah)

One class only: media (byte 3 of the CDB... byte 4 = class request bits; pick
byte 4 = 0x01? — **possible byte offset error**: the GESN CDB's "operational
flags/class" is byte 4 with the media class at bit 1? — test probes at
integration). Provided byte choice: media class supported.

Response (8 bytes): byte 0 = 0x00 (event code = 0, "no change"), byte 1 = 0x06
(immediate bit set... byte 1: bits 0…: "NEA" no-event-yet + supported classes
bitmap → byte 1 = 0x06 means media class supported bit 1 | bit 2? — set byte 1
= 0x06 **UNVERIFIED pin**: MMC-2/3 GESN media response: first byte = event
  code (0 = no event change), second byte = supported classes) bytes 2…3 =
  media status = 0x00 0x00 byte 4…7: media status u32, = 0x00000000? — not-changed
  variant. Concretely: `[0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02]` — byte
  7 = 0x02 (bit 1 = "media present"). **Pin the GESN byte map from MMC-3 §6.17**
  before merging; the device **must** never report an event pending (no media
  changes), only "media present".

### PREVENT ALLOW MEDIUM REMOVAL (1Eh), START STOP UNIT (1Bh)

GOOD, no data, no effect (read-only media, no tray). START STOP with LoEj=0 and
Start=0 ("spin down") is GOOD and must complete immediately (Windows sends a
spin-down at shutdown). TEST UNIT READY stays GOOD.

### READ(10) (28h) / READ(12) (A8h)

- LBA from bytes 2…5 (BIG ENDIAN), transfer length from bytes 7…8 (READ10) or
  6…9 (READ12) — blocks. `pread` the requested sectors; DMA the result via the
  BOT data phase.
- Beyond EOF: CHECK CONDITION 0x21 00h.
- Transfer length 0: GOOD, no data.

### BOT CSW rules (the contract between USBBOT and SCSICDROM)

1. `dCSWSignature` = "USBS" (0x55 0x53 0x42 0x53), `dCSWTag` = the CBW's tag exactly.
2. `dCSWDataResidue = dCBWDataTransferLength − |actually transferred data stage
   bytes|`, counted on the *device-faithful* side (data the device sent/received
   before status — not what the host managed to DMA).
3. `bCSWStatus`: 0 = Command Passed, 1 = Command Failed (sense valid), 2 =
   Phase Error (host must reset).
4. A CSW is always exactly 13 bytes; the host reads it with a 13-byte IN; a
   short read of 0 is not a CSW (the controller will produce a 13-byte short
   packet exactly).
5. After a Failed/Phase-Error, the host may issue Reset Endpoint / Set TR
   Dequeue then a Mass Storage Reset; all such sequences must land on a
   device ready to accept a fresh CBW. `USBMassStorageBOT` may expose for tests
   `func injectTestCBW(...) -> (csw: [UInt8], ...)`? — no: tests drive through
   `USBDevice` only.

## 7. HID descriptors

### 7.1 Keyboard

Device descriptor (18 bytes): `12 01 10 01 00 00 00 40 27 06 01 00 00 01 01 02
00 01` — bcdUSB 0110h, class/subclass/protocol 00 (at interface level), EP0 max
packet 64, idVendor 0x0627, idProduct 0x0001, release 0100h, iManufacturer 1,
iProduct 2, iSerial 0, bNumConfigurations 1. (The research note says "pick your
own VID:PID" and QEMU's 0627:0001 is UNVERIFIED as their real choice — use
0627:0001 *anyway* since it is QEMU's usb-tablet/kbd pair and known not to
collide with anything in guests; if 0627h is a registered VID of someone,
cosmetic only inside our VM.)

Configuration bundle (9 + 9 + 9 + 7 = 34 bytes):

| Descriptor | Bytes |
|---|---|
| Configuration | `09 02 22 00 01 01 00 A0 32` (total length 34, 1 interface, config 1, config string 0, attributes 0xA0 = bus-powered + remote-wakeup, 100 mA) |
| Interface (alt 0) | `09 04 00 00 01 03 01 01 00` (class 3 HID, subclass 1 boot, protocol 1 keyboard, 0 strings) |
| HID | `09 21 11 01 00 01 22 3F 00` (bcdHID 0111h, country 0, 1 descriptor, type 0x22 report, length 0x003F = 63) |
| Endpoint | `07 05 81 03 08 00 0A` (EP1 IN, interrupt, max 8, bInterval 10 → polling of 8 ms (FS units: the note sets 10 at FS; the device is HS so real interval = 10 − 1?) — **interval field never actually gates births: in HS the units are 2^(n−1) ms microframes... report arrival is host-driven (§4.3) so the bInterval is cosmetic; keep 0A like QEMU**) |

Report descriptor (63 bytes, verified in the research note against QEMU
`dev-hid.c`): the keyboard bytes given in the note, verbatim:

```
05 01        Usage Page (Generic Desktop)
09 06        Usage (Keyboard)
A1 01        Collection (Application)
75 01          Report Size 1
95 08          Report Count 8
05 07          Usage Page (Key Codes)
19 E0          Usage Min (E0)
29 E7          Usage Max (E7)
15 00          Logical Min 0
25 01          Logical Max 1
81 02          Input (Data, Variable, Absolute)   ; modifier bitmap
95 01 75 08 81 01
95 05 75 01 05 08 19 01 29 05 81 02
95 01 75 03 81 01
95 06 75 08 15 00 25 FF 05 07 19 00 29 FF 81 00
C0
```

(the note's byte string is authoritative if the annotated lines disagree: use
`05 01 09 06 A1 01 75 01 95 08 05 07 19 E0 29 E7 15 00 25 01 81 02 95 01 75 08
81 01 95 05 75 01 05 08 19 01 29 05 91 02 95 01 75 03 91 01 95 06 75 08 15 00
25 FF 05 07 19 00 29 FF 81 00 C0` — 63 bytes.)

Report format: **8 bytes**: modifier bits, reserved 0, six key slots
(0 = none; roll-over = all 0x01). GET_REPORT (input, report 0) returns the
current report bytes without popping the queue; the queue is a backlog of
*changes*, GET_REPORT reflects the newest state.

### 7.2 Tablet

Device descriptor: same shape, `idProduct 0x0002`, iProduct 2 = "Intersect USB
Tablet". Configuration bundle: interface protocol byte 2 (mouse):
`09 04 00 00 01 03 01 02 00`, HID descriptor `09 21 11 01 00 01 22 47 00`
(report descriptor length 0x47 = 71), endpoint `07 05 81 03 08 00 08` (EP1 IN,
max 8 — the report is exactly 8 bytes, interval 8).

Report descriptor (71 bytes, from the note, verbatim):

```
05 01        Usage Page (Generic Desktop)
09 02        Usage (Mouse)
A1 01        Collection (Application)
09 01          Usage (Pointer)
A1 00          Collection (Physical)
05 09            Usage Page (Buttons)
19 01 29 05       Usage Min 1, Max 5
15 00 25 01 95 05 75 01
81 02             Input ... (button bits)
95 01 75 03 81 01  (padding)
05 01 09 30 09 31
15 00 26 FF 7F 35 00 46 FF 7F 75 10 95 02
81 02             (X, Y absolute 16-bit, 0..0x7FFF)
05 01 09 38
15 81 25 7F 35 00 45 00 75 08 95 01
81 06             (relative wheel, 8-bit signed)
C0 C0
```

(the note's byte string is authoritative; the annotation above only names the
fields.) Report layout: byte 0 buttons/5 bits (+3 pad), bytes 1–2 X little
endian 0…0x7FFF, bytes 3–4 Y little endian, byte 5 wheel (two's complement).

Windows' `mouhid` consumes it as an absolute pointer (the reason for the
absolute design); edk2 via `UsbMouseAbsolutePointerDxe`; Linux `usbhid` exposes
an `ABS` device.

### 7.3 Class requests (both devices)

Implemented on `recipient == interface` / class (0x21/0xA1):

| Request | Value | Reply |
|---|---|---|
| GET_REPORT | 0x01 | input report id 0, the current report (see §1.3 semantic) |
| GET_IDLE | 0x02 | 1 byte: stored duration (default 0) |
| SET_IDLE | 0x0A | no data; store duration |
| GET_PROTOCOL | 0x03 | 1 byte boot(0)/report(1) — must always work |
| SET_PROTOCOL | 0x0B | no data; store |
| SET_REPORT | 0x09 | output report: keyboard stores LED bits (ignored for reports) — **never stall it** |

Device-level requests that must also work (recipient device, standard):
GET_DESCRIPTOR (device 1, config 2, string 3; config index 0), SET_ADDRESS
(accept+ignore, §4.2), SET_CONFIGURATION (accept, answer with configuration 1
only; 0 = unconfigured), GET_STATUS (2 bytes 0), SET/CLEAR FEATURE
(endpoint halt on EP0 = no-op; device remote-wakeup accept). GET_STATUS(interface) =
2 zero bytes. Unknown → stall.

All descriptors are **static** byte arrays exposed as properties; the unit
tests assert them byte-for-byte against the lists above (which the note
verified against QEMU).

## 8. Unit-test plan and integration plan

### 8.1 Test files (Swift Testing, `@Suite`/`@Test` style like `NVMeTests`)

Each test file owns a local `GuestRAM` helper (pattern: base 0x4000_0000, mkstemp
backing files, lock-based recorders for `MSIRecorder`/`LineRecorder`) so tests
share no mutable fixtures. Everything tests behaviour through **public API** only
(the point of §1's pinned interfaces), except `XHCIControllerTests` which may use
`@testable` for register constants on `XHCIRing` — no, keep everything public-API:
the register offsets are all guest-visible so they need no `@testable` access.

`XHCIControllerTests.swift`:

1. PCI identity: `classCode == 0x0C0330`, one capability (id 0x11), MSI-X table
   size 0, BIR/offset values in the body, BAR sizes.
2. Capability register reads: HCIVERSION 0x0100, CAPLENGTH 0x40, HCSPARAMS1
   = 0x0400_0110, HCSPARAMS2 = 0xF, HCCPARAMS1 = 0x0008_0001, DBOFF 0x2000,
   RTSOFF 0x1000; extended capability dwords at 0x20..0x2C.
3. Operational reset values: USBSTS = 1 (halted), writing USBCMD RUN does not run
   without anything else, CRCR write while halted latches; while running it is
   ignored.
4. PORTSC of an empty port = 0x08A0; after `attach` + RUN: CSC set, PCD in
   USBSTS, a Port Status Change event on the event ring, port speed = 3.
5. Port Reset write: PR write clears PR (reads 0), sets PRC, PED=1, second change
   event.
6. Full driver script (the "integration in miniature", used by later tests
   too): with a real `USBKeyboard` attached — enable slot → assert event slot ID;
   build an input context in GuestRAM → Address Device → assert the device
   context in GuestRAM (Device Address = slot ID, EP0 running, dequeue pointer
   matches); GET_DESCRIPTOR(Device) with Setup/Data/Status TRBs → assert the 18
   bytes landed in GuestRAM and a Transfer Event (Success) with Short Packet
   when the Data Stage was larger than 18; Configure Endpoint with EP1 IN →
   assert the endpoint context; enqueue an interrupt IN TD → no event
   (noData → TD pending); `keyboard.keyDown`; poll → Transfer Event Success +
   IP set; MSI delivered (MSIRecorder) when IE=1.
7. Interrupt switching: with MSI-X masked → PBA bit set and no message; on unmask,
   one message; with MSI-X disabled entirely → INTx level via LineRecorder, and
   deasserted on IP clear (ERDP write).
8. Stop Endpoint → pending TD completes with code 26 (Stopped); Set TR Dequeue
   with DCS=1 → next TRB is at the new pointer and completes.
9. IMAN.IE=0: IP set but no message/line.
10. Doorbell to an unknown slot or unknown endpoint: nothing happens, no crash.
11. HCRST: registers back to reset, slots gone, runtime registers **survive**
    (ERSTSZ, ERSTBA, ERDP as written), latched port CSC delivered after RUN=1.

`XHCIRingTests.swift` (pure, no controller):

1. TRB field encoding/decoding round-trip: parameter pointer, length, type from
   bits 15:10, cycle, IOC, ISP, chain, DIR.
2. Command ring walk across a Link TRB with and without TC: cached cycle flips
   exactly when TC=1; stops at cycle mismatch.
3. Transfer ring walk: two chained Normal TRBs then a Link TRB.
4. Event ring with a two-segment ERST: events placed at the first segment, wrap
   to the second, cycle toggle only on the wrap of the whole table.
5. Full event ring (guest ERDP never advanced): flush stalls; the queue holds;
   advancing ERDP flushes (and either the "event ring full" marker appears or the
   queue drains, per §3.5's chosen rule — assert the chosen one).
6. Context encoding: build a 32-byte endpoint context with DCS=1, dequeue
   0x4242_1000, max packet 512, assert bytes; slot context with Device Address 3,
   port 2, speed high.

`USBKeyboardTests.swift`:

1. Descriptor byte arrays equal §7.1's lists (all four descriptors + report
   descriptor).
2. Boot report assembly: `keyDown(0x04)` produces `[00, 0, 04, 0, 0, 0, 0, 0]`;
   `keyDown(0xE1)` sets modifier bit 1; `keyUp` clears; roll-over when 7 keys
   held → all 0x01; `releaseAll` yields an all-zero report and one queued change.
3. Queue semantics: first `endpointIn` returns the report and pops; second with
   no change returns `.noData`; a state change while a report is queued merges
   (last state) — **the exact merge rule is: the queue holds the newest state,
   so `keyDown` twice without a poll delivers one report** with both codes.
4. Class requests: GET_REPORT reflects without popping; GET_PROTOCOL/SET_PROTOCOL
   round-trip; SET_IDLE/GET_IDLE round-trip; SET_REPORT (LEDs) accepted; unknown
   request stalls via `.stall`.
5. `reset()` clears the queue, modifiers and protocol back to boot.

`USBTabletTests.swift`:

1. Descriptor arrays equal §7.2.
2. Position clamping: (0,0) and (32767, 32767) bound; wheel signedness (−1 → 255).
3. Report layout bytes: buttons in bit order 0…2 of byte 0; X little endian at
   bytes 1–2.
4. Queue: coalescing — two `pointerMove` before a poll deliver one report with
   the second position.
5. `reset()`.

`USBBOTTests.swift` (a fake `BOTMedia` in the test):

1. CBW classification: valid CBW (31 bytes, signature, CB length 6, TUR) → status
   success; bad signature → both endpoints stalled + stays stalled until Mass
   Storage Reset.
2. Data-phase direction: a fake media returning 32 bytes, host asks 16 → residue
   16, CSW status 0... residue = CBW length − actually transferred (16) = 16?
   — CBW asked 32, device sent 32, TRB accepted 16 → residue counts
   **device-side** transferred (32) per §6 rule 2 → residue = 0 with a short
   packet on the wire. **Fix the test to the rule:** residue 0, status 0.
3. A media CHECK CONDITION → CSW status 1 and the sense retrieved by the next
   REQUEST SENSE CBW (status 0 for that command, with the 18-byte sense data).
4. Phase error (CBW says OUT 16 but the command is INQ) → status 2, stall on the
   OUT endpoint, recoverable only by reset.
5. Get Max LUN → 0; Mass Storage Reset clears the failed state.

`SCSICDROMTests.swift`:

1. INQUIRY bytes for allocation lengths 5, 36; VPD 0x00/0x80/0x83 with consistent
   lengths.
2. READ CAPACITY matches a 2 MiB and a 2048×10001-sector image.
3. MODE SENSE(6) and (10) page 2Ah: header + page bytes assert; data length
   fields correct; page 0x0B refused per §6.
4. GET CONFIGURATION: header 8 bytes, current profile 0x0008, feature 0000h with
   one descriptor; allocation length truncation.
5. READ TOC format 0: header length, first/last 1, one track at LBA 0 (and MSF
   variant), lead-out at capacity.
6. GESN: 8 bytes, no event pending, media present bit.
7. READ(10): content of an image with known bytes at LBA 2; LBA beyond EOF →
   sense 0x21/0x00 + CSW status 1; READ(12) equivalence.
8. PREVENT/ALLOW and START STOP accepted; unknown opcode → 0x20/0x00.
9. REQUEST SENSE after a failed command returns the sense and clears it after
   the next good command.

`XHCIEndToEndTests.swift`:

1. Full bulk CD-ROM flow with a real `SCSICDROM` image in a temp file: EP0
   enumeration, Configure Endpoint (2 bulk EPs), INQUIRY CBW→data→CSW, READ(10)
   4 sectors, assert the guest RAM contents match the file (md5-style loop over
   multiple TDs with chained TRBs >4 KiB).
2. A stalled READ beyond EOF: Transfer Event with Stall Error; recovery with
   Stop Endpoint + Set TR Dequeue Pointer + Mass Storage Reset (a class request
   through EP0) works, then TUR succeeds.
3. Keyboard, tablet and CD-ROM on three ports simultaneously (slot allocation
   order, independent event delivery).

### 8.2 Integration plan (main.swift)

1. **CLI**: `--usb-cdrom <iso>` opens the image `O_RDONLY` (reject a non-regular
   file, like `--disk`), constructs `SCSICDROM`, wraps it in `USBMassStorageBOT`,
   attaches at port 3. Add one input CLI each (future): keyboard and tablet are
   always present (ports 1 and 2) — keyboard/tablet need no flags. The tablet is
   driven by a future UI; `keyDown` is wired to nothing yet (a nil callback is
   legal — `setDataReady` callback simply absent).
2. **BAR placement**: the PCI host bridge assigns BARs from the MMIO window; the
   xHCI function is `PCIHostBridge.attach(xhci, slot: 2 + <position of NVMe + 1>)`
   — follow the existing convention (virtio 1, NVMe 2 — **check main.swift** at
   integration; the current file attaches NVMe at slot 2? The current main.swift
   doesn't attach NVMe yet; use the next free slot, and note it down: slot 2 for
   NVMe per v4c, slot 3 for xHCI). xHCI's request is one 16 KiB BAR (which `PCI.swift`
   supports: sizes must be a power of two ≥ 4096).
3. **PCI identity**: nothing DT/ACPI-new — PCI devices are discovered by ECAM and
   the DSDT already describes PCI0; and Windows wants nothing else.
4. **MSI wiring**: `xhci.connectMSI { address, data in hv_gic_send_msi(...) }`
   exactly like `NVMeController`. The INTx path already works through
   `connectInterrupt` (+ `_PRT` GSI 35+...).
5. **PSCI SYSTEM_RESET (V4e prerequisite, but plan for it now)**: the controller
   needs a way to fully reset: private destructor + fresh `XHCIController` is the
   cleanest — the integration keeps a factory closure so the reset path can
   rebuild the USB stack. Note in code, don't implement in V4d.
6. **Threading integration**: keyboard/tablet input arrives from a future UI
   thread. V4d wires the vCPU exit path only; nothing else initializes locks.

Verification plan after integration:

**Linux** (ACPI path, `--firmware` edk2 or direct kernel, `--usb-cdrom` with a
known ISO):

- `dmesg` expected lines (paraphrase): `xhci-hcd` probe of `0000:00:03.0`,
  `xhci-hcd 0000:00:03.0: new USB bus`... "USB2 root hub registered", then
  `usb 1-1: new high-speed USB device` (keyboard), `usb 1-2: … tablet`,
  `usb 1-3: … mass storage` → `usb-storage`, `scsi`, `sr 0:0:0:0: [sr0]`,
  `cdrom: sr0`. `input: Intersect USB Keyboard` and the tablet as
  `/dev/input/event*` (`evtest` shows the absolute axes with the ABS_X/ABS_Y
  ranges 0..32767).
- The devices appear *before* userland runs: `cat /dev/input/event*` works in
  the initramfs if present.
- `mount -t udf /dev/sr0 /mnt` (an ISO built with `genisoimage -udf`) then
  `md5sum` a big file inside against the host's — the strongest end-to-end
  DATA-CORRECTNESS check, like V4c's NVMe md5 test.
- Mount-under-stress: re-run the read while the keyboard polls (a second vCPU).
- Interrupt check: `/proc/interrupts` shows either the GICv2m MSI INTID (80-up)
  for xhci-hcd, which proves the MSI-X path, or the OABased SPI 35–38 INTx —
  run once with MSI-X masked by boot parameter `pci=nomsi`? (Sanity check both:
  Linux's `xhci_hcd` prefers MSI-X; passing `pci=nommconf`... simpler: keep
  default and additionally verify edk2 exercises INTx, since it has no MSI
  path.)

**edk2** (ArmVirtQemu-style build with `--firmware`): keyboard works in the boot
manager (arrow keys + Enter), the tablet moves the pointer (needs
`UsbMouseAbsolutePointerDxe` + Consplitter in the build), the USB CD appears as a
boot option (UsbMassStorageDxe → UdfDxe → `EFI/BOOT/BOOTAA64.EFI` for a Windows
ISO), and booting from it runs (with the current ramfb display, V4f brings the
Windows part). edk2 is also the INTx check by construction (XhciDxe drives INTx).

**Windows**: not a V4d acceptance test (V4e/f), but the design keeps the
requirements in view: 1 MSI-X vector, Evaluate Context never rejected, Set TR
Dequeue honoured, IST/IMOD tolerated, HCCPARAMS1 with AC64 — so no rework.

### 8.3 Known-risk list (what to watch when the tests go red at integration)

1. Link TRB`TC` bit position and the Setup Stage TRB's 8-byte payload packing
   (§3.3/§4.2 UNVERIFIEDs) — if Linux stalls at ring setup, that is where.
2. Port Status Change Event's port-ID encoding (§4.1) — if Linux sees "port 12"
   for port 1, that is the field.
3. MODE SENSE 2Ah page length and GESN byte map (§6) — Windows cdrom.sys probes
   these hard; Linux tolerates.
4. The event-ring-full rule (§3.5): prefer QEMU's buffered robustness; never
   drop port or transfer events.
5. HCRST while slots are live: Linux does this after a failed `xhci_reset`;
   ensure the DCBAA pointer-teardown path doesn't write back to a stale context.
6. Windows-only (V4f): Evaluate Context with a changed EP0 Max Packet Size
   (FS 8/16/32/64 negotiation) — our devices are all high-speed with EP0 64 so
   the risk is null, but keep the copy path generic anyway.

## 9. Scope of this document

This document touches no repository file; it designs the twelve files of §1
(the eight sources and five test files — 8+5=13 counting `XHCIEndToEndTests`)
with fixed public interfaces, register values from the research note
(corrected where re-checked in this session), ring/context mechanics, the
control/data flow of the three guests, a threading contract, the SCSI/HID byte
tables and a per-file test plan. Everything marked **UNVERIFIED** must be pinned
against the xHCI 1.2 / MMC-3 / SPC-3 PDFs by the file's implementer before or
while coding; §2's PORTSC bit positions and §3.1's completion codes are already
pinned against Linux/QEMU headers during this session.


