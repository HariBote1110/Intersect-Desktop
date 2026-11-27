import Darwin
import Foundation
import Hypervisor
import SecantCore

// MARK: - Diagnostics

/// Decodes a guest write to the xHCI controller's BAR register.
///
/// The controller is PCI slot 3, function 0, BAR 0, so its BAR register is at
/// ECAM bus 0 / device 3 / function 0 offset 0x10: `pcieECAMBase + (3 << 15) + 0x10`.
/// A write that covers the whole dword carries the new base address; the size
/// probe (`0xFFFF_FFFF`) has no address and is ignored.
package func xhciBARAddress(from value: UInt64) -> UInt64? {
    let address = value & 0xFFFF_FFF0
    return address == 0 || address == 0xFFFF_FFF0 ? nil : address
}

package func check(_ name: String, _ result: hv_return_t) throws {
    guard result == 0 else {
        throw SecantMachineError.hypervisor(call: name, status: result)
    }
}
