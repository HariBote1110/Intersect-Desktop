import Foundation

// MARK: - PCM Format & Host Backend Protocol

/// Decoded PCM stream format from an Intel HDA `SDFMT` register (HDA 1.0 §3.3.41).
public struct HDAPCMFormat: Equatable, Sendable {
    public var sampleRate: Int
    public var channels: Int
    public var bitsPerSample: Int

    public init(sampleRate: Int, channels: Int, bitsPerSample: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
    }

    /// Bytes per single interleaved sample frame across all channels.
    public var bytesPerFrame: Int {
        let containerBytes: Int
        switch bitsPerSample {
        case ...8: containerBytes = 1
        case ...16: containerBytes = 2
        default: containerBytes = 4
        }
        return containerBytes * max(channels, 1)
    }

    /// Bytes transferred per second at this format.
    public var bytesPerSecond: Int {
        sampleRate * bytesPerFrame
    }

    /// Decodes an Intel HDA 16-bit stream format word.
    /// Bit 14: Base (0 = 48 kHz, 1 = 44.1 kHz)
    /// Bits 13:11: Multiplier (0..7 => 1..8)
    /// Bits 10:8: Divisor (0..7 => 1..8)
    /// Bits 6:4: Bits per sample (0=8, 1=16, 2=20, 3=24, 4=32)
    /// Bits 3:0: Number of channels minus 1 (0..15 => 1..16)
    public static func decode(_ raw: UInt16) -> HDAPCMFormat {
        let base = (raw & (1 << 14)) != 0 ? 44_100 : 48_000
        let mult = Int((raw >> 11) & 0x7) + 1
        let div = Int((raw >> 8) & 0x7) + 1
        let rate = max(8_000, (base * mult) / div)

        let bits: Int
        switch (raw >> 4) & 0x7 {
        case 0: bits = 8
        case 1: bits = 16
        case 2: bits = 20
        case 3: bits = 24
        case 4: bits = 32
        default: bits = 16
        }

        let channels = Int(raw & 0xF) + 1
        return HDAPCMFormat(sampleRate: rate, channels: channels, bitsPerSample: bits)
    }
}

/// Platform-agnostic audio sink/source driven by `IntelHDAController`.
/// Implementations must be thread-safe: stream ticks run on a background queue.
public protocol HDAAudioBackend: AnyObject, Sendable {
    func startOutput(format: HDAPCMFormat)
    func stopOutput()
    func writeOutput(_ pcmBytes: [UInt8])

    func startInput(format: HDAPCMFormat)
    func stopInput()
    func readInput(byteCount: Int) -> [UInt8]
}

/// Default no-op backend used when no host audio device is attached or in headless tests.
public final class NullHDAAudioBackend: HDAAudioBackend, @unchecked Sendable {
    public init() {}
    public func startOutput(format: HDAPCMFormat) {}
    public func stopOutput() {}
    public func writeOutput(_ pcmBytes: [UInt8]) {}
    public func startInput(format: HDAPCMFormat) {}
    public func stopInput() {}
    public func readInput(byteCount: Int) -> [UInt8] {
        [UInt8](repeating: 0, count: max(byteCount, 0))
    }
}

// MARK: - Intel HDA Controller (ICH6, 8086:2668)

/// Intel High Definition Audio (HDA 1.0) PCI controller with an integrated duplex codec
/// (Codec 0: Speaker Output + Microphone Input).
///
/// Both Windows 11 ARM64 (`hdaudbus.sys` + `hdaudio.sys`) and Linux (`snd_hda_intel`)
/// include inbox drivers for this device, so audio works out of the box without installing
/// guest drivers.
public final class IntelHDAController: PCIDevice, @unchecked Sendable {
    // MARK: PCI identity

    public let vendorID: UInt16 = 0x8086       // Intel
    public let deviceID: UInt16 = 0x2668       // ICH6 High Definition Audio
    public let revisionID: UInt8 = 0x01
    public let classCode: UInt32 = 0x040300    // Multimedia / Audio Device (HDA)
    public let subsystemVendorID: UInt16 = 0x1AF4
    public let subsystemID: UInt16 = 0x1100
    public let interruptPin: UInt8 = 1         // INTA

    public static let bar0Size: UInt64 = 0x4000
    public var bars: [PCIBar?] {
        [PCIBar(size: Self.bar0Size, prefetchable: false, is64Bit: false), nil, nil, nil, nil, nil]
    }
    public var capabilities: [PCICapability] { [] }

    // MARK: Register offsets

    private enum Reg {
        static let gcap: UInt64 = 0x00
        static let vmin: UInt64 = 0x02
        static let vmaj: UInt64 = 0x03
        static let outpay: UInt64 = 0x04
        static let inpay: UInt64 = 0x06
        static let gctl: UInt64 = 0x08
        static let wakeen: UInt64 = 0x0C
        static let statests: UInt64 = 0x0E
        static let gsts: UInt64 = 0x10
        static let intctl: UInt64 = 0x20
        static let intsts: UInt64 = 0x24
        static let walclk: UInt64 = 0x30
        static let ssync: UInt64 = 0x34
        static let corblbase: UInt64 = 0x40
        static let corbubase: UInt64 = 0x44
        static let corbwp: UInt64 = 0x48
        static let corbrp: UInt64 = 0x4A
        static let corbctl: UInt64 = 0x4C
        static let corbsts: UInt64 = 0x4D
        static let corbsize: UInt64 = 0x4E
        static let rirblbase: UInt64 = 0x50
        static let rirbubase: UInt64 = 0x54
        static let rirbwp: UInt64 = 0x58
        static let rintcnt: UInt64 = 0x5A
        static let rirbctl: UInt64 = 0x5C
        static let rirbsts: UInt64 = 0x5D
        static let rirbsize: UInt64 = 0x5E
        static let icw: UInt64 = 0x60
        static let irr: UInt64 = 0x64
        static let ics: UInt64 = 0x68
        static let dplbase: UInt64 = 0x70
        static let dpubase: UInt64 = 0x74
        static let streamBase: UInt64 = 0x80
        static let streamStride: UInt64 = 0x20
    }

    // MARK: Stream state

    private struct BDLEntry {
        var address: UInt64
        var length: UInt32
        var ioc: Bool
    }

    private struct StreamState {
        let index: Int
        let isOutput: Bool

        var ctl: UInt32 = 0          // 24-bit SDCTL
        var sts: UInt8 = 0x20        // SDSTS (FIFORDY = 1)
        var lpib: UInt32 = 0         // Link Position in Current Buffer
        var cbl: UInt32 = 0          // Cyclic Buffer Length
        var lvi: UInt16 = 0          // Last Valid Index (0..255)
        var fifow: UInt16 = 0
        var fifos: UInt16 = 256      // FIFO Size in bytes
        var fmt: UInt16 = 0x0011     // Default: 48 kHz, 16-bit, 2 ch
        var bdpl: UInt32 = 0
        var bdpu: UInt32 = 0

        var running: Bool { (ctl & 0x02) != 0 }
        var ioce: Bool { (ctl & 0x04) != 0 }
        var bdlBase: UInt64 { UInt64(bdpl & 0xFFFF_FF80) | (UInt64(bdpu) << 32) }

        /// Fractional byte accumulator for accurate pacing across ticks.
        var byteCarry: Double = 0
        /// True while the host backend stream has been started for this descriptor.
        var backendActive: Bool = false

        mutating func reset() {
            ctl = 0
            sts = 0x20
            lpib = 0
            cbl = 0
            lvi = 0
            fifow = 0
            fifos = 256
            fmt = 0x0011
            bdpl = 0
            bdpu = 0
            byteCarry = 0
            backendActive = false
        }
    }

    // MARK: Codec state (Codec 0: AFG + DAC/Speaker + ADC/Mic)

    private struct CodecState {
        // DAC (NID 2)
        var dacFormat: UInt16 = 0x0011
        var dacStreamChannel: UInt8 = 0
        var dacAmpLeft: UInt8 = 0x7F
        var dacAmpRight: UInt8 = 0x7F
        var dacPower: UInt8 = 0

        // Speaker Pin (NID 3)
        var spkPinCtl: UInt8 = 0x40  // Out Enable
        var spkPower: UInt8 = 0
        var spkUnsol: UInt8 = 0

        // ADC (NID 4)
        var adcFormat: UInt16 = 0x0011
        var adcStreamChannel: UInt8 = 0
        var adcAmpLeft: UInt8 = 0x7F
        var adcAmpRight: UInt8 = 0x7F
        var adcPower: UInt8 = 0

        // Mic Pin (NID 5)
        var micPinCtl: UInt8 = 0x20  // In Enable
        var micPower: UInt8 = 0
        var micUnsol: UInt8 = 0

        // AFG (NID 1)
        var afgPower: UInt8 = 0

        mutating func reset() {
            self = CodecState()
        }
    }

    // MARK: Controller state

    private let lock = NSLock()
    private let memory: GuestMemory
    private let backend: HDAAudioBackend
    private let enableTimer: Bool
    private let log: (@Sendable (String) -> Void)?
    private var loggedCorbCount = 0
    private var setInterruptLevel: ((Bool) -> Void)?
    private var interruptAsserted = false

    private var timerQueue: DispatchQueue?
    private var streamTimer: DispatchSourceTimer?
    private var lastTickUptime: UInt64 = 0
    private let startTimeNanos: UInt64 = DispatchTime.now().uptimeNanoseconds

    // Global registers
    private var gctl: UInt32 = 0
    private var wakeen: UInt16 = 0
    private var statests: UInt16 = 0
    private var gsts: UInt16 = 0
    private var intctl: UInt32 = 0
    private var ssync: UInt32 = 0

    // CORB / RIRB
    private var corblbase: UInt32 = 0
    private var corbubase: UInt32 = 0
    private var corbwp: UInt16 = 0
    private var corbrp: UInt16 = 0
    private var corbctl: UInt8 = 0
    private var corbsts: UInt8 = 0
    private var corbsize: UInt8 = 0x42  // 256 entries supported and selected

    private var rirblbase: UInt32 = 0
    private var rirbubase: UInt32 = 0
    private var rirbwp: UInt16 = 0
    private var rintcnt: UInt16 = 1
    private var rirbctl: UInt8 = 0
    private var rirbsts: UInt8 = 0
    private var rirbsize: UInt8 = 0x42  // 256 entries supported and selected
    private var rirbResponsesSinceInt: UInt16 = 0

    // Immediate Command
    private var icw: UInt32 = 0
    private var irr: UInt32 = 0
    private var ics: UInt16 = 0

    // DMA Position Buffer
    private var dplbase: UInt32 = 0
    private var dpubase: UInt32 = 0

    // Stream 0..3 = Input (ISS=4: 0x80..0xE0), Stream 4..7 = Output (OSS=4: 0x100..0x160)
    // Matches standard Intel ICH6 (8086:2668) GCAP = 0x4401.
    private var streams: [StreamState] = [
        StreamState(index: 0, isOutput: false),
        StreamState(index: 1, isOutput: false),
        StreamState(index: 2, isOutput: false),
        StreamState(index: 3, isOutput: false),
        StreamState(index: 4, isOutput: true),
        StreamState(index: 5, isOutput: true),
        StreamState(index: 6, isOutput: true),
        StreamState(index: 7, isOutput: true),
    ]
    private var codec = CodecState()

    // MARK: Init / Lifecycle

    /// Creates an Intel HDA controller backed by `memory` and `backend`.
    /// Set `enableTimer` to `false` in deterministic unit tests and drive DMA manually
    /// with `processStreamTick(elapsedSeconds:)`.
    public init(
        memory: GuestMemory,
        backend: HDAAudioBackend = NullHDAAudioBackend(),
        enableTimer: Bool = true,
        log: (@Sendable (String) -> Void)? = nil
    ) {
        self.memory = memory
        self.backend = backend
        self.enableTimer = enableTimer
        self.log = log
    }

    deinit {
        stop()
    }

    public func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        setInterruptLevel = setLevel
        lock.unlock()
    }

    /// Stops all active audio streams and background timers.
    public func stop() {
        lock.lock()
        let timer = streamTimer
        streamTimer = nil
        var stopOut = false
        var stopIn = false
        for i in streams.indices {
            if streams[i].backendActive {
                if streams[i].isOutput { stopOut = true } else { stopIn = true }
                streams[i].backendActive = false
            }
        }
        lock.unlock()

        timer?.cancel()
        if stopOut { backend.stopOutput() }
        if stopIn { backend.stopInput() }
    }

    /// Returns the controller and codec to power-on state (for warm reset).
    public func reset() {
        stop()
        lock.lock()
        gctl = 0
        wakeen = 0
        statests = 0
        gsts = 0
        intctl = 0
        ssync = 0
        corblbase = 0
        corbubase = 0
        corbwp = 0
        corbrp = 0
        corbctl = 0
        corbsts = 0
        corbsize = 0x42
        rirblbase = 0
        rirbubase = 0
        rirbwp = 0
        rintcnt = 1
        rirbctl = 0
        rirbsts = 0
        rirbsize = 0x42
        rirbResponsesSinceInt = 0
        icw = 0
        irr = 0
        ics = 0
        dplbase = 0
        dpubase = 0
        for i in streams.indices {
            streams[i].reset()
        }
        codec.reset()
        let irqCallback = updateInterruptLocked()
        lock.unlock()
        irqCallback?()
    }

    // MARK: PCIDevice MMIO

    public func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        guard bar == 0, offset < Self.bar0Size else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        let aligned = offset & ~3
        let shift = Int((offset & 3) * 8)
        let word = readAligned32Locked(at: aligned)
        let mask: UInt64 = size >= 8 ? UInt64.max : ((UInt64(1) << UInt64(size * 8)) - 1)
        return (UInt64(word) >> UInt64(shift)) & mask
    }

    public func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        guard bar == 0, offset < Self.bar0Size else { return }

        var postActions: [() -> Void] = []
        lock.lock()
        writeRegisterLocked(offset: offset, size: size, value: value, postActions: &postActions)
        if let irq = updateInterruptLocked() {
            postActions.append(irq)
        }
        lock.unlock()

        for action in postActions {
            action()
        }
    }

    // MARK: Register Read (32-bit aligned)

    private func readAligned32Locked(at offset: UInt64) -> UInt32 {
        switch offset {
        case Reg.gcap:
            // GCAP (0x00): OSS=4 (bits 15:12), ISS=4 (bits 11:8), BSS=0, NSDO=0, 64OK=1
            // VMIN (0x02) = 0, VMAJ (0x03) = 1
            let gcap: UInt32 = 0x4401
            let vmin: UInt32 = 0x00
            let vmaj: UInt32 = 0x01
            return gcap | (vmin << 16) | (vmaj << 24)
        case Reg.outpay:
            // OUTPAY (0x04) = 0x003C, INPAY (0x06) = 0x001D
            return 0x001D_003C
        case Reg.gctl:
            return gctl
        case Reg.wakeen:
            return UInt32(wakeen) | (UInt32(statests) << 16)
        case Reg.gsts:
            return UInt32(gsts)
        case Reg.intctl:
            return intctl
        case Reg.intsts:
            return computeIntStsLocked()
        case Reg.walclk:
            return currentWallClockLocked()
        case Reg.ssync:
            return ssync
        case Reg.corblbase:
            return corblbase
        case Reg.corbubase:
            return corbubase
        case Reg.corbwp:
            return UInt32(corbwp & 0xFF) | (UInt32(corbrp & 0x80FF) << 16)
        case Reg.corbctl:
            return UInt32(corbctl) | (UInt32(corbsts) << 8) | (UInt32(corbsize) << 16)
        case Reg.rirblbase:
            return rirblbase
        case Reg.rirbubase:
            return rirbubase
        case Reg.rirbwp:
            return UInt32(rirbwp & 0xFF) | (UInt32(rintcnt & 0xFF) << 16)
        case Reg.rirbctl:
            return UInt32(rirbctl) | (UInt32(rirbsts) << 8) | (UInt32(rirbsize) << 16)
        case Reg.icw:
            return icw
        case Reg.irr:
            return irr
        case Reg.ics:
            return UInt32(ics)
        case Reg.dplbase:
            return dplbase
        case Reg.dpubase:
            return dpubase
        case 0x2030:
            // HDA 1.0a §3.3.16: Wall Clock Counter Alias (mapped read-only by WaveRT)
            return currentWallClockLocked()
        default:
            // HDA 1.0a §3.3.42: SDnLPIB Alias at 0x2084 + n * 0x20 (mapped read-only by WaveRT)
            if offset >= 0x2000 + Reg.streamBase {
                let rel = offset - (0x2000 + Reg.streamBase)
                let streamIdx = Int(rel / Reg.streamStride)
                let regOffset = rel % Reg.streamStride
                if regOffset == 0x04, streams.indices.contains(streamIdx) {
                    return streams[streamIdx].lpib
                }
                return 0
            }
            if offset >= Reg.streamBase {
                let rel = offset - Reg.streamBase
                let streamIdx = Int(rel / Reg.streamStride)
                let regOffset = rel % Reg.streamStride
                if streams.indices.contains(streamIdx) {
                    return readStreamAligned32Locked(stream: streams[streamIdx], regOffset: regOffset)
                }
            }
            return 0
        }
    }

    private func readStreamAligned32Locked(stream: StreamState, regOffset: UInt64) -> UInt32 {
        switch regOffset {
        case 0x00:
            return (stream.ctl & 0x00FF_FFFF) | (UInt32(stream.sts) << 24)
        case 0x04:
            return stream.lpib
        case 0x08:
            return stream.cbl
        case 0x0C:
            return UInt32(stream.lvi) | (UInt32(stream.fifow) << 16)
        case 0x10:
            return UInt32(stream.fifos) | (UInt32(stream.fmt) << 16)
        case 0x18:
            return stream.bdpl
        case 0x1C:
            return stream.bdpu
        default:
            return 0
        }
    }

    // MARK: Register Write

    private func writeRegisterLocked(
        offset: UInt64, size: Int, value: UInt64, postActions: inout [() -> Void]
    ) {
        // Stream descriptor space (0x80..0xBF)
        if offset >= Reg.streamBase {
            let rel = offset - Reg.streamBase
            let streamIdx = Int(rel / Reg.streamStride)
            let regOffset = rel % Reg.streamStride
            if streams.indices.contains(streamIdx) {
                writeStreamRegisterLocked(
                    streamIndex: streamIdx, regOffset: regOffset, size: size,
                    value: value, postActions: &postActions
                )
            }
            return
        }

        // Byte-level or sub-word registers handled by exact offset + size
        switch offset {
        case Reg.gctl:
            let oldCRST = (gctl & 1) != 0
            let newCRST = (value & 1) != 0
            gctl = UInt32(truncatingIfNeeded: value) & 0x0000_0103
            if !newCRST {
                // Entering controller reset: stop streams & clear codec state
                stopAllStreamsLocked(postActions: &postActions)
                corbctl = 0
                rirbctl = 0
                corbwp = 0
                corbrp = 0
                rirbwp = 0
                rirbsts = 0
                statests = 0
                codec.reset()
            } else if !oldCRST && newCRST {
                // Exiting controller reset: announce Codec 0 presence
                statests |= 0x0001
                loggedCorbCount = 0
                let logFn = self.log
                postActions.append { logFn?("[hda] controller reset exited; Codec 0 announced") }
            }

        case Reg.wakeen:
            wakeen = UInt16(truncatingIfNeeded: value)
            if size >= 4 {
                let clearBits = UInt16(truncatingIfNeeded: value >> 16)
                statests &= ~clearBits
            }

        case Reg.statests:
            // W1C
            statests &= ~UInt16(truncatingIfNeeded: value)

        case Reg.gsts:
            gsts &= ~UInt16(truncatingIfNeeded: value)

        case Reg.intctl:
            intctl = UInt32(truncatingIfNeeded: value)

        case Reg.ssync:
            ssync = UInt32(truncatingIfNeeded: value)

        case Reg.corblbase:
            corblbase = UInt32(truncatingIfNeeded: value) & 0xFFFF_FF80

        case Reg.corbubase:
            corbubase = UInt32(truncatingIfNeeded: value)

        case Reg.corbwp:
            corbwp = UInt16(truncatingIfNeeded: value) & 0x00FF
            if size >= 4 {
                writeCorbRPLocked(UInt16(truncatingIfNeeded: value >> 16))
            }
            processCorbLocked()

        case Reg.corbrp:
            writeCorbRPLocked(UInt16(truncatingIfNeeded: value))

        case Reg.corbctl:
            corbctl = UInt8(truncatingIfNeeded: value) & 0x03
            if size >= 2 {
                corbsts &= ~UInt8(truncatingIfNeeded: value >> 8)
            }
            if (corbctl & 0x02) != 0 {
                processCorbLocked()
            }

        case Reg.corbsts:
            corbsts &= ~UInt8(truncatingIfNeeded: value)

        case Reg.corbsize:
            // Fixed 256-entry ring; keep 0x42
            break

        case Reg.rirblbase:
            rirblbase = UInt32(truncatingIfNeeded: value) & 0xFFFF_FF80

        case Reg.rirbubase:
            rirbubase = UInt32(truncatingIfNeeded: value)

        case Reg.rirbwp:
            let wpVal = UInt16(truncatingIfNeeded: value)
            if (wpVal & 0x8000) != 0 {
                rirbwp = 0
            }
            if size >= 4 {
                rintcnt = UInt16(truncatingIfNeeded: value >> 16) & 0x00FF
            }

        case Reg.rintcnt:
            rintcnt = UInt16(truncatingIfNeeded: value) & 0x00FF

        case Reg.rirbctl:
            rirbctl = UInt8(truncatingIfNeeded: value) & 0x07
            if size >= 2 {
                rirbsts &= ~(UInt8(truncatingIfNeeded: value >> 8) & 0x05)
            }

        case Reg.rirbsts:
            rirbsts &= ~(UInt8(truncatingIfNeeded: value) & 0x05)

        case Reg.rirbsize:
            break

        case Reg.icw:
            icw = UInt32(truncatingIfNeeded: value)

        case Reg.ics:
            let newICS = UInt16(truncatingIfNeeded: value)
            // Writing 1 to bit 1 (IRV) clears it (W1C)
            if (newICS & 0x0002) != 0 {
                ics &= ~0x0002
            }
            // Writing 1 to bit 0 (ICB) executes the immediate command
            if (newICS & 0x0001) != 0 {
                irr = executeCodecCommandLocked(icw)
                ics = 0x0002  // ICB=0 (done), IRV=1 (result valid)
                let verb = icw
                let resp = irr
                let logFn = self.log
                postActions.append { logFn?("[hda] ICS verb=0x\(String(verb, radix: 16)) -> 0x\(String(resp, radix: 16))") }
            }

        case Reg.dplbase:
            dplbase = UInt32(truncatingIfNeeded: value) & 0xFFFF_FF81

        case Reg.dpubase:
            dpubase = UInt32(truncatingIfNeeded: value)

        default:
            break
        }
    }

    private func writeCorbRPLocked(_ value: UInt16) {
        if (value & 0x8000) != 0 {
            // Reset read pointer to 0 and reflect bit 15 = 1 until software clears it
            corbrp = 0x8000
        } else {
            corbrp &= 0x00FF
        }
    }

    private func writeStreamRegisterLocked(
        streamIndex: Int,
        regOffset: UInt64,
        size: Int,
        value: UInt64,
        postActions: inout [() -> Void]
    ) {
        var stream = streams[streamIndex]
        let wasRunning = stream.running

        switch regOffset {
        case 0x00:
            // SDCTL (bytes 0..2) and optionally SDSTS (byte 3 if size == 4)
            let ctlMask: UInt32 = size == 1 ? 0xFF : (size == 2 ? 0xFFFF : 0x00FF_FFFF)
            let newCtl = (stream.ctl & ~ctlMask) | (UInt32(truncatingIfNeeded: value) & ctlMask)
            if (newCtl & 0x01) != 0 {
                // Stream Reset (SRST=1): clear stream state, keep SRST=1 until software clears it
                stream.reset()
                stream.ctl = 0x01
            } else {
                stream.ctl = newCtl & 0x00FF_FFFE
            }
            if size >= 4 {
                let clearSts = UInt8(truncatingIfNeeded: value >> 24) & 0x1C
                stream.sts &= ~clearSts
            }

        case 0x01:
            let shiftVal = UInt32(truncatingIfNeeded: value) << 8
            let mask: UInt32 = size == 1 ? 0xFF00 : 0x00FF_FF00
            stream.ctl = (stream.ctl & ~mask) | (shiftVal & mask)

        case 0x02:
            let shiftVal = UInt32(truncatingIfNeeded: value) << 16
            stream.ctl = (stream.ctl & 0x0000_FFFF) | (shiftVal & 0x00FF_0000)
            if size >= 2 {
                let clearSts = UInt8(truncatingIfNeeded: value >> 8) & 0x1C
                stream.sts &= ~clearSts
            }

        case 0x03:
            // SDSTS: bits 2,3,4 are W1C; bit 5 (FIFORDY) is RO
            let clearSts = UInt8(truncatingIfNeeded: value) & 0x1C
            stream.sts &= ~clearSts

        case 0x08:
            stream.cbl = UInt32(truncatingIfNeeded: value)

        case 0x0C:
            stream.lvi = UInt16(truncatingIfNeeded: value) & 0x00FF
            if size >= 4 {
                stream.fifow = UInt16(truncatingIfNeeded: value >> 16)
            }

        case 0x0E:
            stream.fifow = UInt16(truncatingIfNeeded: value)

        case 0x10:
            // FIFOS is read-only; upper 16 bits at 0x12 is FMT
            if size >= 4 {
                stream.fmt = UInt16(truncatingIfNeeded: value >> 16)
            }

        case 0x12:
            stream.fmt = UInt16(truncatingIfNeeded: value)

        case 0x18:
            stream.bdpl = UInt32(truncatingIfNeeded: value) & 0xFFFF_FF80

        case 0x1C:
            stream.bdpu = UInt32(truncatingIfNeeded: value)

        default:
            break
        }

        let nowRunning = stream.running
        if !wasRunning && nowRunning {
            stream.lpib = 0
            stream.byteCarry = 0
            stream.sts |= 0x20 // FIFORDY
            let format = HDAPCMFormat.decode(stream.fmt)
            stream.backendActive = true
            let isOutput = stream.isOutput
            let backend = self.backend
            postActions.append {
                if isOutput {
                    backend.startOutput(format: format)
                } else {
                    backend.startInput(format: format)
                }
            }
        } else if wasRunning && !nowRunning {
            if stream.backendActive {
                stream.backendActive = false
                let isOutput = stream.isOutput
                let backend = self.backend
                postActions.append {
                    if isOutput {
                        backend.stopOutput()
                    } else {
                        backend.stopInput()
                    }
                }
            }
        }

        streams[streamIndex] = stream
        reconcileTimerLocked()
    }

    private func stopAllStreamsLocked(postActions: inout [() -> Void]) {
        for index in streams.indices {
            if streams[index].backendActive {
                let isOutput = streams[index].isOutput
                let backend = self.backend
                postActions.append {
                    if isOutput { backend.stopOutput() } else { backend.stopInput() }
                }
            }
            streams[index].reset()
        }
        reconcileTimerLocked()
    }

    // MARK: CORB / RIRB Processing

    private func processCorbLocked() {
        guard (corbctl & 0x02) != 0 else { return }
        let corbBase = UInt64(corblbase & 0xFFFF_FF80) | (UInt64(corbubase) << 32)
        guard corbBase != 0 else { return }

        var rp = corbrp & 0xFF
        let wp = corbwp & 0xFF
        var executed = 0

        while rp != wp && executed < 256 {
            rp = (rp + 1) & 0xFF
            let cmdAddr = corbBase &+ UInt64(rp) * 4
            guard let cmd = memory.read32(cmdAddr) else { break }
            let response = executeCodecCommandLocked(cmd)
            if loggedCorbCount < 20 {
                loggedCorbCount += 1
                log?("[hda] CORB #\(loggedCorbCount) verb=0x\(String(cmd, radix: 16)) -> 0x\(String(response, radix: 16)) (rirbctl=0x\(String(rirbctl, radix: 16)) rintcnt=\(rintcnt) intctl=0x\(String(intctl, radix: 16)))")
            }
            writeRirbEntryLocked(response: response, codecAddress: UInt32((cmd >> 28) & 0xF))
            executed += 1
        }

        corbrp = (corbrp & 0x8000) | rp

        // HDA 1.0 §3.3.28: hardware raises RINTFL once RINTCNT responses arrive OR
        // after an idle response timeout. Because a virtual controller finishes the
        // entire batch immediately, assert RINTFL at the end of any non-empty batch
        // so Windows hdaudbus.sys never times out waiting when RINTCNT > batch size.
        if executed > 0, (rirbctl & 0x02) != 0 {
            rirbResponsesSinceInt = 0
            rirbsts |= 0x01 // RINTFL
        }
    }

    private func writeRirbEntryLocked(response: UInt32, codecAddress: UInt32) {
        guard (rirbctl & 0x02) != 0 else { return }
        let rirbBase = UInt64(rirblbase & 0xFFFF_FF80) | (UInt64(rirbubase) << 32)
        guard rirbBase != 0 else { return }

        rirbwp = (rirbwp + 1) & 0xFF
        let entryAddr = rirbBase &+ UInt64(rirbwp) * 8
        _ = memory.write32(entryAddr, response)
        _ = memory.write32(entryAddr &+ 4, codecAddress & 0xF)

        rirbResponsesSinceInt &+= 1
        let threshold = rintcnt == 0 ? 256 : rintcnt
        if rirbResponsesSinceInt >= threshold {
            rirbResponsesSinceInt = 0
            rirbsts |= 0x01 // RINTFL
        }
    }

    // MARK: Integrated Duplex HDA Codec (Address 0)

    /// Executes a 32-bit HDA verb addressed to Codec 0:
    /// bits 31:28 = CAd, bits 27:20 = NID, bits 19:0 = Verb + Payload.
    private func executeCodecCommandLocked(_ command: UInt32) -> UInt32 {
        let cad = (command >> 28) & 0xF
        guard cad == 0 else { return 0 }

        let nid = (command >> 20) & 0xFF
        let verb20 = command & 0x000F_FFFF

        // 4-bit verbs (bits 19:16): 0x2 Set Format, 0xA Get Format, 0x3 Set Amp, 0xB Get Amp
        let shortVerb = (verb20 >> 16) & 0xF
        switch shortVerb {
        case 0xA: // Get Converter Format
            if nid == 2 { return UInt32(codec.dacFormat) }
            if nid == 4 { return UInt32(codec.adcFormat) }
            return 0

        case 0x2: // Set Converter Format
            let fmt = UInt16(verb20 & 0xFFFF)
            if nid == 2 { codec.dacFormat = fmt }
            if nid == 4 { codec.adcFormat = fmt }
            return 0

        case 0xB: // Get Amplifier Gain/Mute
            let isLeft = (verb20 & (1 << 13)) != 0
            if nid == 2 { return UInt32(isLeft ? codec.dacAmpLeft : codec.dacAmpRight) }
            if nid == 4 { return UInt32(isLeft ? codec.adcAmpLeft : codec.adcAmpRight) }
            return 0

        case 0x3: // Set Amplifier Gain/Mute
            let setLeft = (verb20 & (1 << 13)) != 0
            let setRight = (verb20 & (1 << 12)) != 0
            let gainMute = UInt8(verb20 & 0xFF)
            if nid == 2 {
                if setLeft { codec.dacAmpLeft = gainMute }
                if setRight { codec.dacAmpRight = gainMute }
            } else if nid == 4 {
                if setLeft { codec.adcAmpLeft = gainMute }
                if setRight { codec.adcAmpRight = gainMute }
            }
            return 0

        default:
            break
        }

        // 12-bit verbs (bits 19:8), 8-bit payload (bits 7:0)
        let verb = (verb20 >> 8) & 0xFFF
        let param = UInt8(verb20 & 0xFF)

        switch verb {
        case 0xF00: // Get Parameter
            return codecGetParameterLocked(nid: nid, param: param)

        case 0xF01: // Get Connection Select
            return 0

        case 0x701: // Set Connection Select
            return 0

        case 0xF02: // Get Connection List Entry
            if nid == 3 && param == 0 { return 2 } // Speaker Pin <- DAC (NID 2)
            if nid == 4 && param == 0 { return 5 } // ADC <- Mic Pin (NID 5)
            return 0

        case 0xF05: // Get Power State
            let ps: UInt8
            switch nid {
            case 1: ps = codec.afgPower
            case 2: ps = codec.dacPower
            case 3: ps = codec.spkPower
            case 4: ps = codec.adcPower
            case 5: ps = codec.micPower
            default: ps = 0
            }
            return UInt32(ps) | (UInt32(ps) << 4)

        case 0x705: // Set Power State
            let ps = param & 0x03
            switch nid {
            case 1: codec.afgPower = ps
            case 2: codec.dacPower = ps
            case 3: codec.spkPower = ps
            case 4: codec.adcPower = ps
            case 5: codec.micPower = ps
            default: break
            }
            return 0

        case 0xF06: // Get Converter Stream, Channel
            if nid == 2 { return UInt32(codec.dacStreamChannel) }
            if nid == 4 { return UInt32(codec.adcStreamChannel) }
            return 0

        case 0x706: // Set Converter Stream, Channel
            if nid == 2 { codec.dacStreamChannel = param }
            if nid == 4 { codec.adcStreamChannel = param }
            return 0

        case 0xF07: // Get Pin Widget Control
            if nid == 3 { return UInt32(codec.spkPinCtl) }
            if nid == 5 { return UInt32(codec.micPinCtl) }
            return 0

        case 0x707: // Set Pin Widget Control
            if nid == 3 { codec.spkPinCtl = param }
            if nid == 5 { codec.micPinCtl = param }
            return 0

        case 0xF08: // Get Unsolicited Response Control
            if nid == 3 { return UInt32(codec.spkUnsol) }
            if nid == 5 { return UInt32(codec.micUnsol) }
            return 0

        case 0x708: // Set Unsolicited Response Control
            if nid == 3 { codec.spkUnsol = param }
            if nid == 5 { codec.micUnsol = param }
            return 0

        case 0xF09: // Get Pin Sense
            // Bit 31 = Presence Detect (always plugged in)
            if nid == 3 || nid == 5 { return 0x8000_0000 }
            return 0

        case 0xF1C: // Get Configuration Default
            if nid == 3 {
                // Fixed Internal Speaker: Port Connectivity=10 (Fixed), Location=10 (Internal),
                // Default Device=1 (Speaker), Connection=7 (Other Digital/Analog),
                // Color=0, Misc=1 (No JD), Default Association=1, Sequence=0
                return 0x9017_0110
            }
            if nid == 5 {
                // Fixed Internal Microphone: Port Connectivity=10 (Fixed), Location=10 (Internal),
                // Default Device=A (Mic In), Connection=7, Misc=1 (No JD), Assoc=2, Seq=0
                return 0x90A7_0120
            }
            return 0

        case 0xF20: // Get Implementation ID
            return 0x1AF4_0022

        case 0x7FF: // Function Reset
            if nid == 1 { codec.reset() }
            return 0

        default:
            return 0
        }
    }

    private func codecGetParameterLocked(nid: UInt32, param: UInt8) -> UInt32 {
        switch (nid, param) {
        // Root Node (NID 0)
        case (0, 0x00): return 0x1AF4_0022      // Vendor ID / Device ID
        case (0, 0x02): return 0x0010_0100      // Revision ID (HDA 1.0)
        case (0, 0x04): return (1 << 16) | 1    // Subordinate Node Count: start=1, count=1

        // Audio Function Group (NID 1)
        case (1, 0x04): return (2 << 16) | 4    // Subordinate Node Count: start=2, count=4 (NIDs 2..5)
        case (1, 0x05): return 0x0000_0001      // Function Group Type: Audio (0x01)
        case (1, 0x08): return 0x0000_0101      // AFG Capabilities: OutputDelay=1, InputDelay=1
        case (1, 0x0A): return 0x001E_0060      // Supported PCM: 16/20/24/32-bit, 44.1/48 kHz
        case (1, 0x0B): return 0x0000_0001      // Supported Stream Formats: PCM
        case (1, 0x0D): return 0x8003_7F7F      // Input Amp Capabilities: mute + 0..127 steps
        case (1, 0x12): return 0x8003_7F7F      // Output Amp Capabilities: mute + 0..127 steps
        case (1, 0x0F): return 0x0000_000F      // Supported Power States: D0..D3
        case (1, 0x11): return 0x0000_0000      // GPIO Count: 0

        // Output DAC (NID 2)
        case (2, 0x09):
            // Type=0 (Audio Output), Stereo (bit 0), OutAmpPresent (bit 2),
            // AmpParamOverride (bit 3), FormatOverride (bit 4)
            return 0x0000_001D
        case (2, 0x0A): return 0x001E_0060      // Supported PCM: 16/20/24/32-bit, 44.1/48 kHz
        case (2, 0x0B): return 0x0000_0001      // PCM
        case (2, 0x0F): return 0x0000_000F      // D0..D3
        case (2, 0x12): return 0x8003_7F7F      // Output Amp Caps

        // Speaker Pin Complex (NID 3)
        case (3, 0x09):
            // Type=4 (Pin Complex), Stereo (bit 0), ConnList (bit 8)
            return 0x0040_0101
        case (3, 0x0C):
            // Pin Caps: Output Capable (bit 4) | Presence Detect (bit 2)
            return 0x0000_0014
        case (3, 0x0E):
            // Connection List Length: 1 entry (NID 2)
            return 1
        case (3, 0x0F): return 0x0000_000F      // D0..D3

        // Input ADC (NID 4)
        case (4, 0x09):
            // Type=1 (Audio Input), Stereo (bit 0), InAmpPresent (bit 1),
            // AmpParamOverride (bit 3), FormatOverride (bit 4), ConnList (bit 8)
            return 0x0010_011B
        case (4, 0x0A): return 0x001E_0060      // Supported PCM: 16/20/24/32-bit, 44.1/48 kHz
        case (4, 0x0B): return 0x0000_0001      // PCM
        case (4, 0x0D): return 0x8003_7F7F      // Input Amp Caps
        case (4, 0x0E): return 1                // Connection List Length: 1 entry (NID 5)
        case (4, 0x0F): return 0x0000_000F      // D0..D3

        // Microphone Pin Complex (NID 5)
        case (5, 0x09):
            // Type=4 (Pin Complex), Stereo (bit 0)
            return 0x0040_0001
        case (5, 0x0C):
            // Pin Caps: Input Capable (bit 5) | Presence Detect (bit 2)
            return 0x0000_0024
        case (5, 0x0E):
            return 0
        case (5, 0x0F): return 0x0000_000F      // D0..D3

        default:
            return 0
        }
    }

    // MARK: Stream DMA Engine

    private func reconcileTimerLocked() {
        guard enableTimer else { return }
        let anyRunning = streams.contains { $0.running }
        if anyRunning && streamTimer == nil {
            let queue = timerQueue ?? DispatchQueue(label: "intersect.secant.hda", qos: .userInteractive)
            timerQueue = queue
            lastTickUptime = DispatchTime.now().uptimeNanoseconds
            let timer = DispatchSource.makeTimerSource(queue: queue)
            // 2 ms cadence keeps LPIB / DMA Position Buffer smooth inside Windows'
            // 10 ms BDL periods so hdaudio.sys always refills the inactive half in time.
            timer.schedule(
                deadline: .now() + .milliseconds(2),
                repeating: .milliseconds(2),
                leeway: .microseconds(250)
            )
            timer.setEventHandler { [weak self] in
                self?.handleTimerTick()
            }
            streamTimer = timer
            timer.resume()
        } else if !anyRunning, let timer = streamTimer {
            streamTimer = nil
            timer.cancel()
        }
    }

    private func handleTimerTick() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let prev = lastTickUptime
        lastTickUptime = now
        lock.unlock()

        let elapsed = prev == 0 ? 0.01 : min(Double(now &- prev) / 1_000_000_000.0, 0.05)
        processStreamTick(elapsedSeconds: elapsed)
    }

    /// Advances all running streams by `elapsedSeconds` of wall time, performing BDL DMA
    /// transfers to/from `backend`, updating LPIB / DMA Position Buffer, and raising IOC
    /// interrupts as needed. Public so unit tests can drive DMA deterministically.
    public func processStreamTick(elapsedSeconds: Double) {
        guard elapsedSeconds > 0 else { return }

        var outputChunks: [[UInt8]] = []
        var irqAction: (() -> Void)?

        lock.lock()
        for index in streams.indices where streams[index].running {
            if streams[index].isOutput {
                if let chunk = advanceOutputStreamLocked(index: index, elapsedSeconds: elapsedSeconds), !chunk.isEmpty {
                    outputChunks.append(chunk)
                }
            } else {
                advanceInputStreamLocked(index: index, elapsedSeconds: elapsedSeconds)
            }
        }
        irqAction = updateInterruptLocked()
        lock.unlock()

        for chunk in outputChunks {
            backend.writeOutput(chunk)
        }
        irqAction?()
    }

    private func loadBDLLocked(for stream: StreamState) -> [BDLEntry] {
        let count = Int(stream.lvi) + 1
        let base = stream.bdlBase
        guard base != 0, count > 0, count <= 256 else { return [] }

        var entries: [BDLEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let entryAddr = base &+ UInt64(i) * 16
            guard let addr = memory.read64(entryAddr),
                  let length = memory.read32(entryAddr &+ 8),
                  let flags = memory.read32(entryAddr &+ 12)
            else { break }
            entries.append(BDLEntry(address: addr, length: length, ioc: (flags & 1) != 0))
        }
        return entries
    }

    private func advanceOutputStreamLocked(index: Int, elapsedSeconds: Double) -> [UInt8]? {
        var stream = streams[index]
        guard stream.cbl > 0 else { return nil }
        let bdl = loadBDLLocked(for: stream)
        guard !bdl.isEmpty else { return nil }

        let format = HDAPCMFormat.decode(stream.fmt)
        let frameSize = max(format.bytesPerFrame, 1)
        let exactBytes = Double(format.bytesPerSecond) * elapsedSeconds + stream.byteCarry
        let framesToMove = Int(exactBytes) / frameSize
        let bytesToMove = framesToMove * frameSize
        stream.byteCarry = exactBytes - Double(bytesToMove)

        guard bytesToMove > 0 else {
            streams[index] = stream
            return nil
        }

        var output = [UInt8]()
        output.reserveCapacity(bytesToMove)
        var remaining = bytesToMove
        var pos = stream.lpib
        var crossedIOC = false

        while remaining > 0 {
            guard let (entry, offsetInEntry) = locateBDLEntry(bdl: bdl, cyclicPosition: pos) else {
                break
            }
            let availInEntry = Int(entry.length) - Int(offsetInEntry)
            let availInCyclic = Int(stream.cbl) - Int(pos)
            let chunk = min(remaining, min(availInEntry, availInCyclic))
            guard chunk > 0 else { break }

            let srcAddr = entry.address &+ UInt64(offsetInEntry)
            if let ptr = memory.pointer(at: srcAddr, length: chunk) {
                let buf = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: chunk)
                output.append(contentsOf: buf)
            } else {
                output.append(contentsOf: repeatElement(0, count: chunk))
            }

            let newOffsetInEntry = Int(offsetInEntry) + chunk
            if newOffsetInEntry >= Int(entry.length), entry.ioc {
                crossedIOC = true
            }

            pos &+= UInt32(chunk)
            if pos >= stream.cbl {
                pos %= stream.cbl
            }
            remaining -= chunk
        }

        stream.lpib = pos
        if crossedIOC {
            stream.sts |= 0x04 // BCIS
        }
        streams[index] = stream
        writeDMAPositionLocked(streamIndex: index, position: pos)
        return output
    }

    private func advanceInputStreamLocked(index: Int, elapsedSeconds: Double) {
        var stream = streams[index]
        guard stream.cbl > 0 else { return }
        let bdl = loadBDLLocked(for: stream)
        guard !bdl.isEmpty else { return }

        let format = HDAPCMFormat.decode(stream.fmt)
        let frameSize = max(format.bytesPerFrame, 1)
        let exactBytes = Double(format.bytesPerSecond) * elapsedSeconds + stream.byteCarry
        let framesToMove = Int(exactBytes) / frameSize
        let bytesToMove = framesToMove * frameSize
        stream.byteCarry = exactBytes - Double(bytesToMove)

        guard bytesToMove > 0 else {
            streams[index] = stream
            return
        }

        let inputBytes = backend.readInput(byteCount: bytesToMove)
        var cursor = 0
        var remaining = bytesToMove
        var pos = stream.lpib
        var crossedIOC = false

        while remaining > 0 {
            guard let (entry, offsetInEntry) = locateBDLEntry(bdl: bdl, cyclicPosition: pos) else {
                break
            }
            let availInEntry = Int(entry.length) - Int(offsetInEntry)
            let availInCyclic = Int(stream.cbl) - Int(pos)
            let chunk = min(remaining, min(availInEntry, availInCyclic))
            guard chunk > 0 else { break }

            let dstAddr = entry.address &+ UInt64(offsetInEntry)
            if let ptr = memory.pointer(at: dstAddr, length: chunk) {
                let dst = ptr.assumingMemoryBound(to: UInt8.self)
                for i in 0..<chunk {
                    let srcIdx = cursor + i
                    dst[i] = srcIdx < inputBytes.count ? inputBytes[srcIdx] : 0
                }
            }

            let newOffsetInEntry = Int(offsetInEntry) + chunk
            if newOffsetInEntry >= Int(entry.length), entry.ioc {
                crossedIOC = true
            }

            cursor += chunk
            pos &+= UInt32(chunk)
            if pos >= stream.cbl {
                pos %= stream.cbl
            }
            remaining -= chunk
        }

        stream.lpib = pos
        if crossedIOC {
            stream.sts |= 0x04 // BCIS
        }
        streams[index] = stream
        writeDMAPositionLocked(streamIndex: index, position: pos)
    }

    private func locateBDLEntry(bdl: [BDLEntry], cyclicPosition: UInt32) -> (BDLEntry, UInt32)? {
        var cursor: UInt32 = 0
        for entry in bdl {
            if entry.length == 0 { continue }
            if cyclicPosition < cursor &+ entry.length {
                return (entry, cyclicPosition &- cursor)
            }
            cursor &+= entry.length
        }
        return nil
    }

    private func writeDMAPositionLocked(streamIndex: Int, position: UInt32) {
        guard (dplbase & 1) != 0 else { return }
        let base = UInt64(dplbase & 0xFFFF_FF80) | (UInt64(dpubase) << 32)
        guard base != 0 else { return }
        _ = memory.write32(base &+ UInt64(streamIndex) * 8, position)
    }

    // MARK: Wall Clock & Interrupts

    /// 24 MHz Wall Clock counter (HDA 1.0 §3.3.16).
    private func currentWallClockLocked() -> UInt32 {
        let elapsedNanos = DispatchTime.now().uptimeNanoseconds &- startTimeNanos
        // 24 MHz = 24 ticks per microsecond = (nanos * 24) / 1000
        let ticks = (elapsedNanos / 1_000) &* 24 &+ ((elapsedNanos % 1_000) &* 24) / 1_000
        return UInt32(truncatingIfNeeded: ticks)
    }

    private func computeIntStsLocked() -> UInt32 {
        var sts: UInt32 = 0
        // Controller interrupt (CIS, bit 30): RIRB interrupt or WAKEEN/STATESTS
        let rirbIrq = ((rirbsts & 0x01) != 0) && ((rirbctl & 0x01) != 0)
        let wakeIrq = (statests & wakeen) != 0
        if rirbIrq || wakeIrq {
            sts |= (1 << 30)
        }
        // Stream interrupts (SIS, bits 0..1)
        for (index, stream) in streams.enumerated() {
            let bcis = ((stream.sts & 0x04) != 0) && stream.ioce
            if bcis {
                sts |= (1 << UInt32(index))
            }
        }
        // Global Interrupt Status (GIS, bit 31)
        if sts != 0 {
            sts |= (1 << 31)
        }
        return sts
    }

    private func updateInterruptLocked() -> (() -> Void)? {
        let intsts = computeIntStsLocked()
        let gie = (intctl & (1 << 31)) != 0
        let cie = (intctl & (1 << 30)) != 0
        let controllerPending = cie && ((intsts & (1 << 30)) != 0)
        let streamPending = (intsts & intctl & 0x3FFF_FFFF) != 0
        let shouldAssert = gie && (controllerPending || streamPending)

        guard shouldAssert != interruptAsserted else { return nil }
        interruptAsserted = shouldAssert
        guard let callback = setInterruptLevel else { return nil }
        return { callback(shouldAssert) }
    }
}
