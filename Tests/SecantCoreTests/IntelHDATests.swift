import Foundation
import Testing

@testable import SecantCore

private final class RecordingAudioBackend: HDAAudioBackend, @unchecked Sendable {
    private let lock = NSLock()
    var outputStarts: [HDAPCMFormat] = []
    var outputStops = 0
    var outputBytes: [UInt8] = []
    var inputStarts: [HDAPCMFormat] = []
    var inputStops = 0
    var inputSource: [UInt8] = []
    private var inputCursor = 0

    func startOutput(format: HDAPCMFormat) {
        lock.lock()
        outputStarts.append(format)
        lock.unlock()
    }

    func stopOutput() {
        lock.lock()
        outputStops += 1
        lock.unlock()
    }

    func writeOutput(_ pcmBytes: [UInt8]) {
        lock.lock()
        outputBytes.append(contentsOf: pcmBytes)
        lock.unlock()
    }

    func startInput(format: HDAPCMFormat) {
        lock.lock()
        inputStarts.append(format)
        inputCursor = 0
        lock.unlock()
    }

    func stopInput() {
        lock.lock()
        inputStops += 1
        lock.unlock()
    }

    func readInput(byteCount: Int) -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        var out = [UInt8](repeating: 0, count: max(byteCount, 0))
        for i in 0..<out.count {
            if inputCursor < inputSource.count {
                out[i] = inputSource[inputCursor]
                inputCursor += 1
            }
        }
        return out
    }
}

private final class TestGuestRAM {
    let base: UInt64 = 0x4000_0000
    let size = 1024 * 1024
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init() {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

@Suite("Intel HDA")
struct IntelHDATests {
    @Test("PCI identity and GCAP report ICH6 HDA with 1 input and 1 output stream")
    func pciIdentityAndCapabilities() {
        let ram = TestGuestRAM()
        let hda = IntelHDAController(memory: ram.memory, enableTimer: false)

        #expect(hda.vendorID == 0x8086)
        #expect(hda.deviceID == 0x2668)
        #expect(hda.classCode == 0x040300)
        #expect(hda.interruptPin == 1)
        #expect(hda.bars[0]?.size == IntelHDAController.bar0Size)

        let gcap = hda.barRead(bar: 0, offset: 0x00, size: 2)
        #expect(gcap == 0x4401) // OSS=4, ISS=4, 64OK=1
        #expect(hda.barRead(bar: 0, offset: 0x03, size: 1) == 1) // VMAJ = 1
    }

    @Test("Exiting controller reset announces Codec 0 in STATESTS")
    func controllerResetAnnouncesCodec0() {
        let ram = TestGuestRAM()
        let hda = IntelHDAController(memory: ram.memory, enableTimer: false)

        #expect(hda.barRead(bar: 0, offset: 0x0E, size: 2) == 0)
        hda.barWrite(bar: 0, offset: 0x08, size: 4, value: 1) // GCTL.CRST = 1
        #expect(hda.barRead(bar: 0, offset: 0x0E, size: 2) == 0x0001)

        // W1C clears STATESTS
        hda.barWrite(bar: 0, offset: 0x0E, size: 2, value: 0x0001)
        #expect(hda.barRead(bar: 0, offset: 0x0E, size: 2) == 0)
    }

    @Test("CORB/RIRB DMA enumerates Codec 0 root, AFG, speaker and microphone nodes")
    func corbRirbCodecEnumeration() {
        let ram = TestGuestRAM()
        let hda = IntelHDAController(memory: ram.memory, enableTimer: false)
        var irqAsserted = false
        hda.connectInterrupt { irqAsserted = $0 }

        // Bring controller out of reset and enable GIE + CIE
        hda.barWrite(bar: 0, offset: 0x08, size: 4, value: 1)
        hda.barWrite(bar: 0, offset: 0x20, size: 4, value: 0xC000_0000)

        let corbBase = ram.base + 0x1000
        let rirbBase = ram.base + 0x2000
        hda.barWrite(bar: 0, offset: 0x40, size: 4, value: corbBase & 0xFFFF_FFFF)
        hda.barWrite(bar: 0, offset: 0x44, size: 4, value: corbBase >> 32)
        hda.barWrite(bar: 0, offset: 0x50, size: 4, value: rirbBase & 0xFFFF_FFFF)
        hda.barWrite(bar: 0, offset: 0x54, size: 4, value: rirbBase >> 32)
        hda.barWrite(bar: 0, offset: 0x5A, size: 2, value: 1)      // RINTCNT = 1
        hda.barWrite(bar: 0, offset: 0x4C, size: 1, value: 0x02)   // CORBCTL.RUN
        hda.barWrite(bar: 0, offset: 0x5C, size: 1, value: 0x03)   // RIRBCTL.DMAEN | RINTCTL

        // Queue 3 verbs at CORB entries 1, 2, 3:
        // 1: Root NID 0 Get Parameter Subordinate Node Count (0x04)
        // 2: AFG NID 1 Get Parameter Subordinate Node Count (0x04)
        // 3: Speaker Pin NID 3 Get Pin Sense (0xF09)
        _ = ram.memory.write32(corbBase + 4, 0x000F_0004)
        _ = ram.memory.write32(corbBase + 8, 0x001F_0004)
        _ = ram.memory.write32(corbBase + 12, 0x003F_0900)
        hda.barWrite(bar: 0, offset: 0x48, size: 2, value: 3)      // CORBWP = 3

        #expect(hda.barRead(bar: 0, offset: 0x4A, size: 2) == 3)   // CORBRP caught up
        #expect(hda.barRead(bar: 0, offset: 0x58, size: 2) == 3)   // RIRBWP == 3
        #expect(ram.memory.read32(rirbBase + 8) == UInt32((1 << 16) | 1))
        #expect(ram.memory.read32(rirbBase + 16) == UInt32((2 << 16) | 4))
        #expect(ram.memory.read32(rirbBase + 24) == UInt32(0x8000_0000))
        #expect(irqAsserted)
    }

    @Test("Output stream transfers PCM via BDL DMA, updates LPIB and DPLBASE, and raises IOC")
    func outputStreamDMATransfer() {
        let ram = TestGuestRAM()
        let backend = RecordingAudioBackend()
        let hda = IntelHDAController(memory: ram.memory, backend: backend, enableTimer: false)
        var irqAsserted = false
        hda.connectInterrupt { irqAsserted = $0 }

        // Enable controller + GIE + Output Stream 4 interrupt (bit 4)
        hda.barWrite(bar: 0, offset: 0x08, size: 4, value: 1)
        hda.barWrite(bar: 0, offset: 0x20, size: 4, value: 0x8000_0010)

        // DMA Position Buffer
        let dmaPosBase = ram.base + 0x3000
        hda.barWrite(bar: 0, offset: 0x70, size: 4, value: (dmaPosBase & 0xFFFF_FF80) | 1)
        hda.barWrite(bar: 0, offset: 0x74, size: 4, value: dmaPosBase >> 32)

        // 1920 bytes = 10 ms of 48 kHz 16-bit stereo PCM
        let pcmAddr = ram.base + 0x4000
        let bdlAddr = ram.base + 0x5000
        let expected: [UInt8] = (0..<1920).map { UInt8($0 & 0xFF) }
        if let ptr = ram.memory.pointer(at: pcmAddr, length: expected.count) {
            expected.withUnsafeBytes { src in
                ptr.copyMemory(from: src.baseAddress!, byteCount: expected.count)
            }
        }
        // Single BDL entry with IOC=1
        _ = ram.memory.write32(bdlAddr, UInt32(truncatingIfNeeded: pcmAddr))
        _ = ram.memory.write32(bdlAddr + 4, UInt32(truncatingIfNeeded: pcmAddr >> 32))
        _ = ram.memory.write32(bdlAddr + 8, 1920)
        _ = ram.memory.write32(bdlAddr + 12, 1)

        // Stream 4 (first Output stream when ISS=4) is at offset 0x100
        let sd: UInt64 = 0x100
        hda.barWrite(bar: 0, offset: sd + 0x08, size: 4, value: 1920)          // CBL
        hda.barWrite(bar: 0, offset: sd + 0x0C, size: 2, value: 0)             // LVI = 0 (1 entry)
        hda.barWrite(bar: 0, offset: sd + 0x12, size: 2, value: 0x0011)        // 48 kHz, 16-bit, 2ch
        hda.barWrite(bar: 0, offset: sd + 0x18, size: 4, value: bdlAddr & 0xFFFF_FFFF)
        hda.barWrite(bar: 0, offset: sd + 0x1C, size: 4, value: bdlAddr >> 32)
        // RUN (bit 1) | IOCE (bit 2) | Stream tag 1 (bit 20)
        hda.barWrite(bar: 0, offset: sd + 0x00, size: 4, value: 0x0010_0006)

        #expect(backend.outputStarts == [HDAPCMFormat(sampleRate: 48_000, channels: 2, bitsPerSample: 16)])

        hda.processStreamTick(elapsedSeconds: 0.01)

        #expect(backend.outputBytes == expected)
        #expect(hda.barRead(bar: 0, offset: sd + 0x04, size: 4) == 0)          // Wrapped around 1920
        #expect((hda.barRead(bar: 0, offset: sd + 0x03, size: 1) & 0x04) != 0) // BCIS set
        #expect(ram.memory.read32(dmaPosBase + 32) == 0)
        #expect(irqAsserted)

        // Stop stream
        hda.barWrite(bar: 0, offset: sd + 0x00, size: 4, value: 0)
        #expect(backend.outputStops == 1)
    }

    @Test("Input stream captures PCM from backend into guest BDL memory")
    func inputStreamDMATransfer() {
        let ram = TestGuestRAM()
        let backend = RecordingAudioBackend()
        let captured: [UInt8] = (0..<1920).map { UInt8(($0 * 7) & 0xFF) }
        backend.inputSource = captured

        let hda = IntelHDAController(memory: ram.memory, backend: backend, enableTimer: false)
        hda.barWrite(bar: 0, offset: 0x08, size: 4, value: 1)

        let pcmAddr = ram.base + 0x6000
        let bdlAddr = ram.base + 0x7000
        _ = ram.memory.write32(bdlAddr, UInt32(truncatingIfNeeded: pcmAddr))
        _ = ram.memory.write32(bdlAddr + 4, UInt32(truncatingIfNeeded: pcmAddr >> 32))
        _ = ram.memory.write32(bdlAddr + 8, 1920)
        _ = ram.memory.write32(bdlAddr + 12, 1)

        // Stream 0 (Input) is at offset 0x80
        let sd: UInt64 = 0x80
        hda.barWrite(bar: 0, offset: sd + 0x08, size: 4, value: 1920)
        hda.barWrite(bar: 0, offset: sd + 0x0C, size: 2, value: 0)
        hda.barWrite(bar: 0, offset: sd + 0x12, size: 2, value: 0x0011)
        hda.barWrite(bar: 0, offset: sd + 0x18, size: 4, value: bdlAddr & 0xFFFF_FFFF)
        hda.barWrite(bar: 0, offset: sd + 0x1C, size: 4, value: bdlAddr >> 32)
        hda.barWrite(bar: 0, offset: sd + 0x00, size: 4, value: 0x0020_0006) // RUN | IOCE | tag 2

        #expect(backend.inputStarts == [HDAPCMFormat(sampleRate: 48_000, channels: 2, bitsPerSample: 16)])

        hda.processStreamTick(elapsedSeconds: 0.01)

        var guestBytes = [UInt8](repeating: 0, count: 1920)
        if let ptr = ram.memory.pointer(at: pcmAddr, length: 1920) {
            guestBytes.withUnsafeMutableBytes { dst in
                dst.baseAddress!.copyMemory(from: ptr, byteCount: 1920)
            }
        }
        #expect(guestBytes == captured)
        #expect((hda.barRead(bar: 0, offset: sd + 0x03, size: 1) & 0x04) != 0)
    }

    @Test("HDAPCMFormat decodes 44.1 kHz and 48 kHz formats accurately")
    func pcmFormatDecode() {
        #expect(HDAPCMFormat.decode(0x0011) == HDAPCMFormat(sampleRate: 48_000, channels: 2, bitsPerSample: 16))
        #expect(HDAPCMFormat.decode(0x4011) == HDAPCMFormat(sampleRate: 44_100, channels: 2, bitsPerSample: 16))
        #expect(HDAPCMFormat.decode(0x0040) == HDAPCMFormat(sampleRate: 48_000, channels: 1, bitsPerSample: 32))
    }

    @Test("0x2000 alias page mirrors WALCLK and SDnLPIB for WaveRT drivers")
    func aliasRegistersMirrorLPIBAndWallClock() {
        let ram = TestGuestRAM()
        let backend = RecordingAudioBackend()
        let hda = IntelHDAController(memory: ram.memory, backend: backend, enableTimer: false)
        hda.barWrite(bar: 0, offset: 0x08, size: 4, value: 1)

        // Two-entry cyclic buffer: 7680 bytes total (2 x 3840 bytes = 2 x 10 ms at 48 kHz 32-bit stereo)
        let buf0 = ram.base + 0x2000
        let buf1 = ram.base + 0x4000
        let bdlAddr = ram.base + 0x6000
        _ = ram.memory.write32(bdlAddr, UInt32(truncatingIfNeeded: buf0))
        _ = ram.memory.write32(bdlAddr + 4, UInt32(truncatingIfNeeded: buf0 >> 32))
        _ = ram.memory.write32(bdlAddr + 8, 3840)
        _ = ram.memory.write32(bdlAddr + 12, 1)
        _ = ram.memory.write32(bdlAddr + 16, UInt32(truncatingIfNeeded: buf1))
        _ = ram.memory.write32(bdlAddr + 20, UInt32(truncatingIfNeeded: buf1 >> 32))
        _ = ram.memory.write32(bdlAddr + 24, 3840)
        _ = ram.memory.write32(bdlAddr + 28, 1)

        // Stream 4 (first output stream) at 0x100; LPIB alias at 0x2104
        let sd: UInt64 = 0x100
        hda.barWrite(bar: 0, offset: sd + 0x08, size: 4, value: 7680)
        hda.barWrite(bar: 0, offset: sd + 0x0C, size: 2, value: 1)
        hda.barWrite(bar: 0, offset: sd + 0x12, size: 2, value: 0x0041) // 48 kHz, 32-bit, 2 ch
        hda.barWrite(bar: 0, offset: sd + 0x18, size: 4, value: bdlAddr & 0xFFFF_FFFF)
        hda.barWrite(bar: 0, offset: sd + 0x1C, size: 4, value: bdlAddr >> 32)
        hda.barWrite(bar: 0, offset: sd + 0x00, size: 4, value: 0x0010_0006)

        hda.processStreamTick(elapsedSeconds: 0.01) // 10 ms -> 3840 bytes
        let lpib = hda.barRead(bar: 0, offset: sd + 0x04, size: 4)
        let lpibAlias = hda.barRead(bar: 0, offset: 0x2000 + sd + 0x04, size: 4)
        #expect(lpib == 3840)
        #expect(lpibAlias == 3840)

        let walclk = hda.barRead(bar: 0, offset: 0x30, size: 4)
        let walclkAlias = hda.barRead(bar: 0, offset: 0x2030, size: 4)
        #expect(walclkAlias >= walclk)
    }
}
