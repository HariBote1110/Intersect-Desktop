import Hypervisor
import SecantCore

extension SecantMachine {
    /// Presses the virtual power button. The guest's `_EVT` then sees a power-down
    /// event and Windows starts its own shutdown. Needs a running machine with ACPI.
    public func requestPowerButton() throws {
        guard isRunning else {
            throw SecantMachineError.failed("the machine is not running")
        }
        guard let eventDevice = genericEventDevice else {
            throw SecantMachineError.failed("the machine has no power button: ACPI is disabled (--no-acpi)")
        }
        let intid = 32 + genericEventDeviceSPI
        // Only the first press of a run pulses the line; a second one before the
        // guest has read the selector would add nothing.
        if eventDevice.requestPowerDown() {
            for level in [true, false] {
                let result = hv_gic_set_spi(intid, level)
                if result != 0 {
                    logError("ERROR: hv_gic_set_spi(\(intid)) failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n")
                }
            }
        }
        log("[v2] power button pressed")
    }
}
