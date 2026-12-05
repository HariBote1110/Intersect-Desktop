// The display of one built Secant machine: its frame gate, its window and its clipboard
// bridge, wired as the CLI's `--window` wires them. Used by the app (I3).

import Foundation
import SecantCore
import SecantMachine

/// Shows a `SecantMachine` in a display window. Create it after `build()` and before
/// `start()`. Closing the window only hides the window: the VM keeps running.
public final class SecantMachineDisplay: @unchecked Sendable {
    private let machine: SecantMachine
    private let gate: DisplayFrameGate
    /// The clipboard bridge, when the machine has a clipboard console and it was asked for.
    private let clipboard: ClipboardBridge?
    /// The open window, if any. Touched only on the main thread.
    @MainActor private var window: DisplayWindowController?

    /// Wires the frame gate into the machine's teardown, and starts the clipboard bridge.
    /// Chains any `onVCPUsStopped` already set, so the gate closes before guest RAM is unmapped.
    public init(machine: SecantMachine, clipboard: Bool) {
        self.machine = machine
        let devices = machine.devices!
        let control = machine.control
        let gate = DisplayFrameGate(
            ramFB: devices.ramFB,
            gpu: machine.virtioGPUBackend,
            bootFramebuffer: devices.bootFramebuffer,
            isPaused: { control.isResetRequested }
        )
        self.gate = gate
        self.clipboard = clipboard ? machine.clipboardConsole.map { ClipboardBridge(console: $0) } : nil

        let previous = machine.onVCPUsStopped
        machine.onVCPUsStopped = {
            gate.close()
            previous()
        }
    }

    /// Opens the window, or brings the open one to the front. Frames start arriving at once.
    @MainActor
    public func showWindow(title: String) {
        if let window {
            window.bringToFront()
            return
        }
        let gate = self.gate
        let devices = machine.devices!
        // As the CLI's --window: a settled window size is sent to a virtio-gpu guest.
        let sizeRequest: ((Int, Int) -> Void)? = machine.virtioGPUBackend.map { gpu in
            { width, height in gpu.requestDisplaySize(width: width, height: height) }
        }
        let fileDrop: (([URL]) -> Void)? = clipboard.map { bridge in
            { urls in bridge.sendFiles(urls) }
        }
        let machine = self.machine
        let usbMenuHandler: USBMenuHandler? = (devices.usbController != nil) ? USBMenuHandler(
            listHostDevices: { HostUSBDeviceDiscovery.listDevices() },
            attachedLocationIDs: { Set(machine.attachedUSBDevices.map(\.info.locationID)) },
            toggleDevice: { info in
                if machine.attachedUSBDevices.contains(where: { $0.info.locationID == info.locationID }) {
                    machine.detachUSBDevice(locationID: info.locationID)
                    return .success(false)
                } else {
                    do {
                        _ = try machine.attachUSBDevice(locationID: info.locationID)
                        return .success(true)
                    } catch {
                        return .failure(error)
                    }
                }
            }
        ) : nil
        window = DisplayWindowController.open(
            captureSource: { gate.capture(into: $0) },
            keyboard: devices.usbKeyboard,
            tablet: devices.usbTablet,
            title: title,
            installsMenu: false,
            skipsTimerTick: { gate.isScanoutSource },
            flushRelay: gate.flushRelay,
            cursorOverlay: gate.cursorOverlay,
            scanoutTexture: { gate.scanoutTexture() },
            onDisplaySizeRequest: sizeRequest,
            retinaScaling: machine.configuration.retinaDisplay,
            onFileDrop: fileDrop,
            usbMenuHandler: usbMenuHandler,
            // Closing the window does not stop the VM: forget the window so the next show opens a new one.
            onStop: { [weak self] in self?.window = nil }
        )
    }

    /// Closes the window if it is open. The VM is not affected.
    @MainActor
    public func closeWindow() {
        window?.close()
        window = nil
    }

    /// Releases the frame gate and the clipboard bridge. Safe to call more than once.
    /// Call it after the machine has stopped.
    public func detach() {
        gate.close()
        clipboard?.stop()
    }
}
