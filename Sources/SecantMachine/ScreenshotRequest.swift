import Foundation
import SecantCore

/// The ramfb model, output path and frame count. Never used by a signal handler.
package final class ScreenshotRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var ramfbValue: RamFB?
    private var gpuValue: VirtioGPU?
    private var bootFramebufferValue: BootFramebuffer?
    private var pathValue: URL?
    private var writtenCount = 0
    private let sourceLog = FrameSourceLog()
    /// Where the "frame source changed" line goes. The machine sets it (SecantMachine.logSink).
    package var log: SecantLogSink = .standard

    package init() {}

    package func configure(ramfb: RamFB?, path: String?) {
        lock.lock()
        ramfbValue = ramfb
        pathValue = path.map { URL(fileURLWithPath: $0) }
        lock.unlock()
    }

    /// The virtio-gpu whose scanout is shown while it has one. Without it, or while
    /// no scanout is set, the frame is the ramfb one.
    package func attach(gpu: VirtioGPU?) {
        lock.lock()
        gpuValue = gpu
        lock.unlock()
    }

    /// The boot framebuffer, shown after the virtio-gpu scanout and before ramfb.
    package func attach(bootFramebuffer: BootFramebuffer?) {
        lock.lock()
        bootFramebufferValue = bootFramebuffer
        lock.unlock()
    }

    /// Writes one frame. Returns a short line for the console, or nil when
    /// there was nothing to do.
    @discardableResult
    package func writeFrame(reason: String) -> String? {
        lock.lock()
        let ramfb = ramfbValue
        let gpu = gpuValue
        let bootFramebuffer = bootFramebufferValue
        let path = pathValue
        lock.unlock()
        guard let path else { return nil }
        do {
            if let gpu, gpu.hasScanoutContent, let frame = gpu.snapshotRGBA() {
                noteSource(.virtioScanout)
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: path)
            } else if let bootFramebuffer, let frame = bootFramebuffer.snapshotRGBA() {
                noteSource(.bootFramebuffer)
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: path)
            } else if let ramfb {
                noteSource(.ramFB)
                try ramfb.writePNG(to: path)
            } else {
                noteSource(.none)
                return nil
            }
            lock.lock()
            writtenCount += 1
            let number = writtenCount
            lock.unlock()
            return "[v2] screenshot \(number) (\(reason)): \(path.path)"
        } catch {
            return "[v2] screenshot (\(reason)) failed: \(error)"
        }
    }

    /// Prints a line when the screenshot's frame source changes.
    private func noteSource(_ source: FrameSource) {
        if let line = sourceLog.record(source) {
            log.writeLine(line)
        }
    }

    package func summary() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard pathValue != nil else { return nil }
        return "\(writtenCount) frame(s) written to \(pathValue!.path)"
    }
}
