import Darwin
import Foundation
import SecantCore

/// Automation error returned when a screenshot or input action cannot run.
public enum SecantAutomationError: Error, CustomStringConvertible, Sendable {
    case notRunning
    case noFramebuffer
    case noInputDevice
    case writeFailed(String)

    public var description: String {
        switch self {
        case .notRunning: return "VM is not running"
        case .noFramebuffer: return "no active display framebuffer"
        case .noInputDevice: return "USB keyboard/tablet is not attached"
        case .writeFailed(let detail): return "screenshot write failed: \(detail)"
        }
    }
}

/// Result of executing a batch of `ControlCommand` lines against a running VM.
public struct SecantControlBatchResult: Equatable, Sendable {
    public var executed: Int
    public var ignored: [String]

    public init(executed: Int, ignored: [String]) {
        self.executed = executed
        self.ignored = ignored
    }
}

extension SecantMachine {
    /// Returns the guest's current display dimensions in pixels.
    public func currentDisplaySize() -> (width: Int, height: Int) {
        if let gpu = virtioGPUBackend, gpu.hasScanoutContent, let frame = gpu.snapshotRGBA() {
            return (frame.width, frame.height)
        }
        if let fb = bootFramebuffer, let frame = fb.snapshotRGBA() {
            return (frame.width, frame.height)
        }
        if let config = ramFB?.config {
            return (Int(config.width), Int(config.height))
        }
        if let size = configuration.virtioGPUSize ?? configuration.displaySize {
            return (Int(size.width), Int(size.height))
        }
        return (ControlCommand.defaultFrameWidth, ControlCommand.defaultFrameHeight)
    }

    /// Captures the guest's current display frame as a PNG file at `url`.
    public func captureScreenshot(to url: URL) throws -> (width: Int, height: Int) {
        guard isRunning else { throw SecantAutomationError.notRunning }
        do {
            if let gpu = virtioGPUBackend, gpu.hasScanoutContent, let frame = gpu.snapshotRGBA() {
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: url)
                return (frame.width, frame.height)
            }
            if let fb = bootFramebuffer, let frame = fb.snapshotRGBA() {
                try PNGFile.write(width: frame.width, height: frame.height, pixels: frame.pixels, to: url)
                return (frame.width, frame.height)
            }
            if let ramfb = ramFB, let config = ramfb.config {
                try ramfb.writePNG(to: url)
                return (Int(config.width), Int(config.height))
            }
            throw SecantAutomationError.noFramebuffer
        } catch let error as SecantAutomationError {
            throw error
        } catch {
            throw SecantAutomationError.writeFailed(String(describing: error))
        }
    }

    /// Executes `ControlCommand` lines (key, type, move, click, dblclick, hold, power, resize)
    /// sequentially against the running VM.
    public func executeControlCommands(_ lines: [String]) throws -> SecantControlBatchResult {
        guard isRunning else { throw SecantAutomationError.notRunning }
        guard let keyboard = usbKeyboard, let tablet = usbTablet else {
            throw SecantAutomationError.noInputDevice
        }

        var pointer: (x: UInt16, y: UInt16) = (0, 0)
        var executed = 0
        var ignored: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let command = ControlCommand.parse(trimmed) else {
                ignored.append(trimmed)
                continue
            }

            switch command {
            case let .key(modifiers, usage):
                for stroke in ControlCommand.keyStrokes(modifiers: modifiers, usage: usage) {
                    if stroke.down {
                        keyboard.keyDown(usage: stroke.usage)
                    } else {
                        keyboard.keyUp(usage: stroke.usage)
                    }
                    usleep(20_000)
                }

            case let .hold(milliseconds):
                var remaining = milliseconds
                while remaining > 0 && isRunning {
                    let step = min(remaining, 100)
                    usleep(useconds_t(step * 1000))
                    remaining -= step
                }

            case .powerButton:
                try? requestPowerButton()

            case let .resize(width, height):
                if width > 0, height > 0 {
                    virtioGPUBackend?.requestDisplaySize(width: width, height: height)
                }

            case let .type(text):
                let keys = text.utf8.map { USBKeymap.key(for: $0) }
                guard keys.allSatisfy({ $0 != nil }) else {
                    ignored.append(trimmed)
                    continue
                }
                for key in keys.compactMap({ $0 }) {
                    if key.shift {
                        keyboard.keyDown(usage: USBKeymap.leftShift)
                        usleep(10_000)
                    }
                    keyboard.keyDown(usage: key.usage)
                    usleep(20_000)
                    keyboard.keyUp(usage: key.usage)
                    usleep(10_000)
                    if key.shift {
                        keyboard.keyUp(usage: USBKeymap.leftShift)
                        usleep(10_000)
                    }
                }

            case let .move(position):
                let size = currentDisplaySize()
                let (x, y) = ControlCommand.scaled(
                    x: position.x, y: position.y, width: size.width, height: size.height
                )
                tablet.pointerMove(x: x, y: y, buttons: 0, wheel: 0)
                pointer = (x, y)

            case let .click(button, position):
                if let position {
                    let size = currentDisplaySize()
                    let (x, y) = ControlCommand.scaled(
                        x: position.x, y: position.y, width: size.width, height: size.height
                    )
                    tablet.pointerMove(x: x, y: y, buttons: 0, wheel: 0)
                    pointer = (x, y)
                    usleep(15_000)
                }
                tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: button.mask, wheel: 0)
                usleep(30_000)
                tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)

            case let .doubleClick(position):
                if let position {
                    let size = currentDisplaySize()
                    let (x, y) = ControlCommand.scaled(
                        x: position.x, y: position.y, width: size.width, height: size.height
                    )
                    tablet.pointerMove(x: x, y: y, buttons: 0, wheel: 0)
                    pointer = (x, y)
                    usleep(15_000)
                }
                for clickIndex in 0..<2 {
                    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: PointerButton.left.mask, wheel: 0)
                    usleep(30_000)
                    tablet.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)
                    if clickIndex == 0 { usleep(50_000) }
                }
            }
            executed += 1
        }

        return SecantControlBatchResult(executed: executed, ignored: ignored)
    }
}
