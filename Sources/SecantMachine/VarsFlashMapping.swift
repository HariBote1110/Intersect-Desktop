import Foundation
import Hypervisor
import SecantCore

/// Keeps the vars flash bank (bank 1) mapped read-only while the CFI model is
/// in read-array mode, so that edk2's variable reads do not leave the guest.
///
/// CFIFlash reports transitions outside its own lock, so two vCPUs can deliver
/// "left" and "entered" in either order. The notification handler therefore
/// re-reads `isInReadArrayMode` under this lock and trusts the state, never
/// the argument (vmm_research/notes/v4-flash-direct-map.md, 実装メモ).
package final class VarsFlashMapping: @unchecked Sendable {
    private let lock = NSLock()
    private let flash: CFIFlash
    private let guestBase: UInt64
    /// Where the hv_vm_map and hv_vm_unmap failures are reported (the machine's sink).
    private let log: SecantLogSink
    private var mapped = false
    private var transitionsWrongOrder = 0
    private var mapCount = 0
    private var unmapCount = 0
    private var bank1Aborts = 0
    private var bank1WriteAborts = 0
    private var bank1WriteAbortsWithValidSyndrome = 0

    package init(flash: CFIFlash, guestBase: UInt64, log: SecantLogSink) {
        self.flash = flash
        self.guestBase = guestBase
        self.log = log
    }

    /// Maps the bank read-only while the model is in read-array mode.
    private func setMapping(_ wanted: Bool) {
        lock.lock()
        if mapped == wanted {
            if wanted { mapCount += 1 } else { unmapCount += 1 }
            lock.unlock()
            return
        }
        mapped = wanted
        lock.unlock()

        if wanted {
            let pointer = flash.mappablePointer
            let size = flash.mappableSize
            guard size > 0 else { return }
            let result = hv_vm_map(pointer, guestBase, size, hv_memory_flags_t(HV_MEMORY_READ))
            lock.lock()
            mapCount += 1
            if result != 0 {
                mapped = false
                lock.unlock()
                log.writeError("ERROR: hv_vm_map of the vars flash failed"
                    + " with \(hex32(UInt32(bitPattern: result)))\n")
                return
            }
            lock.unlock()
        } else {
            let size = flash.mappableSize
            guard size > 0 else { return }
            let result = hv_vm_unmap(guestBase, size)
            if result != 0 {
                log.writeError("ERROR: hv_vm_unmap of the vars flash failed"
                    + " with \(hex32(UInt32(bitPattern: result)))\n")
            }
            lock.lock()
            unmapCount += 1
            lock.unlock()
        }
    }

    /// Called on every transition notification: re-read the mode, then match
    /// the mapping to it. A notification whose argument disagrees with the
    /// re-read state is out of order; it is counted for the summary.
    package func notification(_ entered: Bool) {
        lock.lock()
        let actual = flash.isInReadArrayMode
        if actual != entered { transitionsWrongOrder += 1 }
        lock.unlock()
        setMapping(actual)
    }

    /// The initial state (read-array) is never reported, so the bank is mapped
    /// once before the vCPUs start.
    package func install() {
        lock.lock()
        let initial = flash.isInReadArrayMode
        lock.unlock()
        setMapping(initial)
    }

    /// Counts one data abort that the bank still produced in spite of the
    /// mapping: writes while in read-array mode, everything while outside it.
    package func noteDataAbort(isWrite: Bool, validSyndrome: Bool) {
        lock.lock()
        bank1Aborts += 1
        if isWrite {
            bank1WriteAborts += 1
            if validSyndrome { bank1WriteAbortsWithValidSyndrome += 1 }
        }
        lock.unlock()
    }

    package func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "\(mapCount) map, \(unmapCount) unmap, \(transitionsWrongOrder)"
            + " out-of-order notifications, \(bank1Aborts) aborts on the bank"
            + " (\(bank1WriteAborts) writes, \(bank1WriteAbortsWithValidSyndrome) with ISV=1)"
    }
}
