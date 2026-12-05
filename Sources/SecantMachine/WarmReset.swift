import Darwin
import Foundation
import Hypervisor
import SecantCore

// MARK: - Warm reset (V4e)

/// The images a boot loader places in RAM, kept for the next boot. The device
/// tree is always present; the kernel and the initrd only in `--kernel` mode.
package struct BootImages {
    package let deviceTree: [UInt8]
    package let dtbAddress: UInt64
    package let kernel: Data?
    package let kernelAddress: UInt64?
    package let initrd: Data?
    package let initrdAddress: UInt64?

    /// The memberwise initialiser, spelled out so that the CLI (a separate module) can build it.
    package init(deviceTree: [UInt8], dtbAddress: UInt64, kernel: Data?, kernelAddress: UInt64?,
                 initrd: Data?, initrdAddress: UInt64?) {
        self.deviceTree = deviceTree
        self.dtbAddress = dtbAddress
        self.kernel = kernel
        self.kernelAddress = kernelAddress
        self.initrd = initrd
        self.initrdAddress = initrdAddress
    }
}

extension SecantMachine {
/// Puts the machine back for a warm reboot. Called by the orchestrator while
/// every vCPU waits at the reset barrier, so no device is in use.
///
/// The reset is not a reconstruction of the machine: the RAM, the code flash,
/// the disk and the variable store keep their contents, and the vCPUs keep
/// their HVF identity. What goes back to its power-on state is everything the
/// guest can observe *apart* from those: the GIC, each device model's
/// registers, the frame buffer configuration and the counters.
///
/// The order is `WarmReset.steps` (SecantCore), which `swift test` holds still:
/// the GIC first so that a line a device lowers late meets a fresh controller,
/// the boot images next while nothing can touch RAM, the flash before its
/// direct map, and the counters last.
///
/// The RAM itself is deliberately not cleared: a guest that has booted before
/// leaves whatever it likes behind, and the firmware and the kernel both
/// initialise what they need. The pieces a boot loader puts in RAM are another
/// matter — they have to be put back exactly as a boot loader would.
package func performWarmReset(devices: Devices, images: BootImages) throws {
    for step in WarmReset.steps {
        switch step {
        case .gic:
            try check("hv_gic_reset", hv_gic_reset())

        case .deviceTree:
            // The firmware looks for the device tree at the start of RAM, and
            // the previous boot may well have written over it.
            //
            // A directly booted Linux gets its DTB in x0, so no copy is needed
            // for it — but its Image and initrd are in RAM too, and the boot
            // that just ended freed the Image's init sections and reused the
            // memory. A boot loader would write them out again, so this does
            // the same; otherwise the reset vector holds the previous boot's
            // leftovers and the first fetch faults.
            _ = images.deviceTree.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress, bytes.count > 0,
                      let destination = devices.memory.pointer(at: images.dtbAddress,
                                                             length: bytes.count) else { return }
                memcpy(destination, base, bytes.count)
            }
            if let kernel = images.kernel, let address = images.kernelAddress {
                _ = kernel.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0,
                          let destination = devices.memory.pointer(at: address,
                                                                  length: bytes.count) else { return }
                    memcpy(destination, base, bytes.count)
                }
                if let destination = devices.memory.pointer(at: address, length: kernel.count) {
                    sys_icache_invalidate(destination, kernel.count)
                }
            }
            if let initrd = images.initrd, let address = images.initrdAddress {
                _ = initrd.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0,
                          let destination = devices.memory.pointer(at: address,
                                                                  length: bytes.count) else { return }
                    memcpy(destination, base, bytes.count)
                }
            }

        case .pl011:
            devices.pl011.reset()

        case .rtc:
            devices.rtc?.reset()

        case .fwCfg:
            devices.fwCfg?.reset()
            // The frame buffer record goes back to "not configured", and the
            // item the firmware filled in is zeroed so that the next boot's
            // QemuRamfbDxe sets it up again from scratch.
            devices.fwCfg?.clearFile("etc/ramfb")
            devices.fwCfg?.clearFile(BootFramebufferConfig.fwCfgName)

        case .ramFB:
            devices.ramFB?.reset()

        case .pciHost:
            devices.pci.reset()
            devices.hda?.reset()

        case .virtioBlock:
            devices.virtioPCI?.reset()

        case .virtioGPU:
            devices.virtioGPUPCI?.reset()
            devices.bootFramebuffer?.reset()

        case .virtioConsole:
            devices.virtioConsolePCI?.reset()
        case .virtioFS:
            devices.virtioFSPCI?.reset()

        case .nvme:
            devices.nvme?.reset()

        case .xhci:
            // One pass through HCRST: the controller's runtime registers stay
            // as the specification requires, and every attached USB device is
            // reset with it.
            devices.usbController?.reset()
            // The devices are reachable outside the controller too; resetting
            // them again is harmless and covers a controller that is absent
            // from a future configuration.
            devices.usbKeyboard?.reset()
            devices.usbTablet?.reset()

        case .varsFlash:
            devices.flash?.reset()

        case .varsMapping:
            // CFIFlash.reset() has forced read-array mode, so the bank can be
            // mapped read-only again; the mapping re-reads the mode itself and
            // does not trust the notification.
            varsFlashMapping?.install()

        case .statistics:
            mmioStatistics.clear()
        }
    }
}
}
