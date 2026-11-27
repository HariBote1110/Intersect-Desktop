// MARK: - PSCI (HVC), function IDs from DEN 0022

package let psciVersion: UInt64 = 0x8400_0000
package let psciCpuSuspend: UInt64 = 0xc400_0001
package let psciCpuOff: UInt64 = 0x8400_0002
package let psciCpuOn: UInt64 = 0xc400_0003
package let psciCpuOn32: UInt64 = 0x8400_0003
package let psciAffinityInfo: UInt64 = 0xc400_0004
package let psciAffinityInfo32: UInt64 = 0x8400_0004
package let psciMigrateInfoType: UInt64 = 0x8400_0006
package let psciSystemOff: UInt64 = 0x8400_0008
package let psciSystemReset: UInt64 = 0x8400_0009
package let psciFeatures: UInt64 = 0x8400_000a
/// SMCCC_VERSION (DEN 0028). edk2 probes it before asking for PSCI features;
/// the machine has no monitor call interface to report, so it is answered with
/// NOT_SUPPORTED like the TRNG calls.
package let smcccVersion: UInt64 = 0x8000_0000
/// TRNG_VERSION / TRNG_FEATURES / TRNG_RND (0x8400_0050..0x8400_0053 and the
/// 0xC400_0053 form). edk2 probes these; answering NOT_SUPPORTED is fine.
package let psciTRNGRange: ClosedRange<UInt64> = 0x8400_0050 ... 0x8400_0053
package let psciTRNGRange64: ClosedRange<UInt64> = 0xc400_0050 ... 0xc400_0053

package let psciImplementedFunctions: Set<UInt64> = [
    psciVersion, psciCpuSuspend, psciCpuOff, psciCpuOn, psciCpuOn32,
    psciAffinityInfo, psciAffinityInfo32,
    psciMigrateInfoType, psciSystemOff, psciSystemReset, psciFeatures,
]

package let psciSuccess: UInt64 = 0
package let psciNotSupported: UInt64 = ~UInt64(0)  // -1, as a 64-bit return value
package let psciInvalidParameters: UInt64 = ~UInt64(1)  // -2
package let psciAlreadyOn: UInt64 = ~UInt64(3)  // -4

package enum RunOutcome {
    case keepRunning
    /// PSCI CPU_OFF: the vCPU stops and waits for the next CPU_ON.
    case park
    /// PSCI SYSTEM_RESET: the vCPU leaves the run loop and waits at the reset
    /// barrier (V4e).
    case reset
    /// The machine stops for good.
    case stop
}
