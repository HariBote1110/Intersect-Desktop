import AppKit
import Foundation

/// Runs the application event loop on the calling thread, which must be the
/// main thread. `startVMM` runs first, on this thread, and is expected to start
/// the VMM on a secondary thread: the loop does not return while the VMM runs,
/// and the VMM ends the process itself.
@MainActor
func runDisplayApplication(startVMM: () -> Void) {
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    startVMM()
    application.activate()
    application.run()
}
