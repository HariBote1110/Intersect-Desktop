import Darwin

// MARK: - Monitor timebase

/// CNTVCT_EL0 counts in mach absolute time units (hv_vcpu.h documents
/// `CNTVCT_EL0 = mach_absolute_time() - vtimer_offset`), so the monitor
/// frequency follows the host timebase.
package let timebaseNumer: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.numer == 0 ? 1 : info.numer
}()

package let timebaseDenom: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.denom == 0 ? 1 : info.denom
}()

package func ticksToNanos(_ ticks: UInt64) -> UInt64 {
    let product = Double(ticks) * Double(timebaseNumer)
    return UInt64(product / Double(timebaseDenom))
}

package func nanosToTicks(_ nanos: UInt64) -> UInt64 {
    let product = Double(nanos) * Double(timebaseDenom)
    return UInt64(product / Double(timebaseNumer))
}

package func monotonicNanos() -> UInt64 {
    var spec = timespec()
    clock_gettime(CLOCK_MONOTONIC, &spec)
    return UInt64(spec.tv_sec) * 1_000_000_000 &+ UInt64(spec.tv_nsec)
}
