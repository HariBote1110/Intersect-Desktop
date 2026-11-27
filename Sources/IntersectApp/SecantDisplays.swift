// IntersectApp: the display windows of Secant VMs. The VM's threads hand the display over,
// and every window call is made on the main queue.

import Foundation
import IntersectRuntime
import SecantDisplay
import SecantMachine

/// The open Secant displays, by VM name. Main thread only.
@MainActor
final class SecantDisplayRegistry {
    static let shared = SecantDisplayRegistry()

    private var displays: [String: SecantMachineDisplay] = [:]

    /// Keeps the display and opens its window.
    func register(_ name: String, _ display: SecantMachineDisplay) {
        displays[name] = display
        display.showWindow(title: name)
    }

    /// Brings the VM's window forward, or reopens it after the user closed it.
    func show(_ name: String) {
        displays[name]?.showWindow(title: name)
    }

    /// Closes the window and forgets the display.
    func unregister(_ name: String) {
        displays.removeValue(forKey: name)?.closeWindow()
    }
}

/// One Secant VM's display, as the session sees it. `attach` runs on the session's
/// background thread and does not wait for the main thread.
final class AppSecantDisplay: SecantSessionDisplay, @unchecked Sendable {
    private let name: String
    private let lock = NSLock()
    /// Set by `attach`, cleared by `detach`.
    private var display: SecantMachineDisplay?

    init(name: String) {
        self.name = name
    }

    func attach(_ machine: SecantMachine) {
        let display = SecantMachineDisplay(machine: machine, clipboard: true)
        lock.lock()
        self.display = display
        lock.unlock()
        let name = self.name
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                SecantDisplayRegistry.shared.register(name, display)
            }
        }
    }

    func detach() {
        lock.lock()
        let display = self.display
        self.display = nil
        lock.unlock()
        display?.detach()
        let name = self.name
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                SecantDisplayRegistry.shared.unregister(name)
            }
        }
    }
}
