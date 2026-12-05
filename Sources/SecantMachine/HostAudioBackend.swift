import AVFoundation
import Foundation
import SecantCore

/// Lock-protected ring buffer of interleaved Float32 audio samples.
private final class AudioSampleRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var prebuffering = true
    private var prebufferThreshold = 0

    init(capacity: Int) {
        self.storage = [Float](repeating: 0, count: max(capacity, 1024))
    }

    func reset(prebufferSamples: Int = 0) {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        count = 0
        prebufferThreshold = max(0, min(prebufferSamples, storage.count / 2))
        prebuffering = prebufferThreshold > 0
        lock.unlock()
    }

    func clear() {
        reset(prebufferSamples: 0)
    }

    func write(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        let cap = storage.count
        for sample in samples {
            storage[writeIndex] = sample
            writeIndex = (writeIndex + 1) % cap
            if count == cap {
                readIndex = (readIndex + 1) % cap
            } else {
                count += 1
            }
        }
        if prebuffering && count >= prebufferThreshold {
            prebuffering = false
        }
        lock.unlock()
    }

    /// Reads interleaved samples directly into non-interleaved CoreAudio channel buffers
    /// without allocating on the real-time audio render thread.
    func readDeinterleaved(into abl: UnsafeMutableAudioBufferListPointer, frames: Int, channels: Int) {
        let totalRequested = frames * channels
        lock.lock()
        if prebuffering || count == 0 {
            lock.unlock()
            for ch in 0..<min(channels, abl.count) {
                if let dst = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    dst.initialize(repeating: 0, count: frames)
                }
            }
            return
        }
        let availableFrames = min(frames, count / channels)
        let cap = storage.count
        for f in 0..<availableFrames {
            for ch in 0..<channels {
                let sample = storage[readIndex]
                readIndex = (readIndex + 1) % cap
                if ch < abl.count, let dst = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    dst[f] = sample
                }
            }
        }
        count -= availableFrames * channels
        if count == 0 && prebufferThreshold > 0 {
            prebuffering = true
        }
        lock.unlock()

        if availableFrames < frames {
            for ch in 0..<min(channels, abl.count) {
                if let dst = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    for f in availableFrames..<frames {
                        dst[f] = 0
                    }
                }
            }
        }
        _ = totalRequested
    }

    func read(into destination: UnsafeMutablePointer<Float>, count requested: Int) -> Int {
        lock.lock()
        let toRead = min(requested, count)
        let cap = storage.count
        for i in 0..<toRead {
            destination[i] = storage[readIndex]
            readIndex = (readIndex + 1) % cap
        }
        count -= toRead
        lock.unlock()
        if toRead < requested {
            for i in toRead..<requested {
                destination[i] = 0
            }
        }
        return toRead
    }
}

/// macOS `AVAudioEngine`-backed implementation of `HDAAudioBackend`.
///
/// Output and input use separate `AVAudioEngine` instances so playback never
/// triggers a macOS microphone permission prompt unless the guest actually
/// opens an input (recording) stream.
public final class HostAudioBackend: HDAAudioBackend, @unchecked Sendable {
    private let lock = NSLock()

    // Output playback state
    private var outputEngine: AVAudioEngine?
    private var outputFormat = HDAPCMFormat(sampleRate: 48_000, channels: 2, bitsPerSample: 16)
    private let outputRing = AudioSampleRingBuffer(capacity: 48_000 * 2 / 2) // ~0.5 s at 48 kHz stereo
    private var dumpFile: FileHandle?
    private var dumpBytesWritten = 0
    private var underrunCount = 0

    // Input capture state
    private var inputEngine: AVAudioEngine?
    private var inputFormat = HDAPCMFormat(sampleRate: 48_000, channels: 2, bitsPerSample: 16)
    private let inputRing = AudioSampleRingBuffer(capacity: 48_000 * 2 / 2)

    private let log: (@Sendable (String) -> Void)?

    public init(log: (@Sendable (String) -> Void)? = nil) {
        self.log = log
    }

    deinit {
        stopOutput()
        stopInput()
    }

    // MARK: Output (Speaker)

    public func startOutput(format: HDAPCMFormat) {
        stopOutput()

        let channels = max(1, min(format.channels, 2))
        let sampleRate = Double(max(8_000, format.sampleRate))
        guard let avFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            return
        }

        // Prebuffer ~20 ms of audio to absorb host timer / CoreAudio scheduling jitter.
        let prebufferSamples = Int(sampleRate * 0.02) * channels
        outputRing.reset(prebufferSamples: prebufferSamples)
        let ring = outputRing
        let channelCount = channels

        let sourceNode = AVAudioSourceNode(format: avFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            ring.readDeinterleaved(into: abl, frames: Int(frameCount), channels: channelCount)
            return noErr
        }

        let engine = AVAudioEngine()
        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: avFormat)

        do {
            try engine.start()
            lock.lock()
            outputFormat = format
            outputEngine = engine
            underrunCount = 0
            if let path = ProcessInfo.processInfo.environment["SECANT_HDA_DUMP_PATH"], !path.isEmpty {
                FileManager.default.createFile(atPath: path, contents: nil)
                dumpFile = FileHandle(forWritingAtPath: path)
                dumpBytesWritten = 0
            }
            lock.unlock()
            log?("[hda] output started: \(format.sampleRate) Hz, \(format.channels) ch, \(format.bitsPerSample)-bit")
        } catch {
            log?("[hda] output engine failed to start: \(error)")
        }
    }

    public func stopOutput() {
        lock.lock()
        let engine = outputEngine
        outputEngine = nil
        let fh = dumpFile
        dumpFile = nil
        let dumped = dumpBytesWritten
        lock.unlock()
        engine?.stop()
        try? fh?.close()
        if dumped > 0 {
            log?("[hda] dumped \(dumped) raw PCM bytes")
        }
        outputRing.clear()
    }

    public func writeOutput(_ pcmBytes: [UInt8]) {
        guard !pcmBytes.isEmpty else { return }
        lock.lock()
        let format = outputFormat
        let active = outputEngine != nil
        let fh = dumpFile
        let shouldDump = (fh != nil) && (dumpBytesWritten < format.bytesPerSecond * 3) && (dumpBytesWritten > 0 || pcmBytes.contains(where: { $0 != 0 }))
        if shouldDump {
            dumpBytesWritten += pcmBytes.count
        }
        lock.unlock()
        guard active else { return }

        if shouldDump, let fh {
            try? fh.write(contentsOf: Data(pcmBytes))
        }

        let samples = Self.pcmBytesToFloat(pcmBytes, bitsPerSample: format.bitsPerSample)
        outputRing.write(samples)
    }

    // MARK: Input (Microphone)

    public func startInput(format: HDAPCMFormat) {
        stopInput()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            log?("[hda] no host audio input available; microphone will deliver silence")
            return
        }

        inputRing.clear()
        let targetChannels = max(1, min(format.channels, 2))
        let ring = inputRing

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let srcChannels = Int(buffer.format.channelCount)
            guard frames > 0, srcChannels > 0 else { return }

            var interleaved = [Float](repeating: 0, count: frames * targetChannels)
            for f in 0..<frames {
                for ch in 0..<targetChannels {
                    let srcCh = min(ch, srcChannels - 1)
                    interleaved[f * targetChannels + ch] = channelData[srcCh][f]
                }
            }
            ring.write(interleaved)
        }

        do {
            try engine.start()
            lock.lock()
            inputFormat = format
            inputEngine = engine
            lock.unlock()
            log?("[hda] input started: \(format.sampleRate) Hz, \(format.channels) ch, \(format.bitsPerSample)-bit")
        } catch {
            inputNode.removeTap(onBus: 0)
            log?("[hda] input engine failed to start (silence fallback): \(error)")
        }
    }

    public func stopInput() {
        lock.lock()
        let engine = inputEngine
        inputEngine = nil
        lock.unlock()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        inputRing.clear()
    }

    public func readInput(byteCount: Int) -> [UInt8] {
        guard byteCount > 0 else { return [] }
        lock.lock()
        let format = inputFormat
        let active = inputEngine != nil
        lock.unlock()
        guard active else {
            return [UInt8](repeating: 0, count: byteCount)
        }

        let bytesPerSample: Int
        switch format.bitsPerSample {
        case ...8: bytesPerSample = 1
        case ...16: bytesPerSample = 2
        default: bytesPerSample = 4
        }
        let sampleCount = byteCount / bytesPerSample
        var floats = [Float](repeating: 0, count: sampleCount)
        floats.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                _ = inputRing.read(into: base, count: sampleCount)
            }
        }
        return Self.floatToPCMBytes(floats, bitsPerSample: format.bitsPerSample, targetByteCount: byteCount)
    }

    // MARK: PCM Conversion Helpers

    private static func pcmBytesToFloat(_ bytes: [UInt8], bitsPerSample: Int) -> [Float] {
        switch bitsPerSample {
        case ...8:
            return bytes.map { (Float($0) - 128.0) / 128.0 }
        case ...16:
            let count = bytes.count / 2
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let raw = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                out[i] = Float(Int16(bitPattern: raw)) / 32768.0
            }
            return out
        default:
            // HDA stores 20/24/32-bit samples in 32-bit little-endian containers
            let count = bytes.count / 4
            var out = [Float](repeating: 0, count: count)
            let scale: Float = bitsPerSample == 24 ? 8_388_608.0 : 2_147_483_648.0
            for i in 0..<count {
                let base = i * 4
                let raw = UInt32(bytes[base])
                    | (UInt32(bytes[base + 1]) << 8)
                    | (UInt32(bytes[base + 2]) << 16)
                    | (UInt32(bytes[base + 3]) << 24)
                let signed = Int32(bitPattern: raw)
                let shifted = bitsPerSample == 24 ? (signed << 8) >> 8 : signed
                out[i] = max(-1.0, min(1.0, Float(shifted) / scale))
            }
            return out
        }
    }

    private static func floatToPCMBytes(
        _ samples: [Float], bitsPerSample: Int, targetByteCount: Int
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: targetByteCount)
        switch bitsPerSample {
        case ...8:
            for (i, s) in samples.enumerated() where i < targetByteCount {
                let clamped = max(-1.0, min(1.0, s))
                out[i] = UInt8(max(0, min(255, Int((clamped + 1.0) * 127.5))))
            }
        case ...16:
            for (i, s) in samples.enumerated() where (i * 2 + 1) < targetByteCount {
                let clamped = max(-1.0, min(1.0, s))
                let val = Int16(max(-32768, min(32767, Int(clamped * 32767.0))))
                let u = UInt16(bitPattern: val)
                out[i * 2] = UInt8(u & 0xFF)
                out[i * 2 + 1] = UInt8(u >> 8)
            }
        default:
            for (i, s) in samples.enumerated() where (i * 4 + 3) < targetByteCount {
                let clamped = max(-1.0, min(1.0, s))
                let val = Int32(clamped * 2_147_483_647.0)
                let u = UInt32(bitPattern: val)
                let base = i * 4
                out[base] = UInt8(u & 0xFF)
                out[base + 1] = UInt8((u >> 8) & 0xFF)
                out[base + 2] = UInt8((u >> 16) & 0xFF)
                out[base + 3] = UInt8((u >> 24) & 0xFF)
            }
        }
        return out
    }
}
