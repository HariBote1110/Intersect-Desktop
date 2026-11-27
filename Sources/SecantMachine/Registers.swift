import Hypervisor

package func exitReasonName(_ reason: hv_exit_reason_t) -> String {
    switch reason {
    case HV_EXIT_REASON_CANCELED: return "CANCELED"
    case HV_EXIT_REASON_EXCEPTION: return "EXCEPTION"
    case HV_EXIT_REASON_VTIMER_ACTIVATED: return "VTIMER_ACTIVATED"
    case HV_EXIT_REASON_UNKNOWN: return "UNKNOWN"
    default: return "unknown (\(reason.rawValue))"
    }
}

/// System registers a PSCI CPU_ON target sees in their reset state. At reset
/// the MMU is off, no exception vector is installed, floating point is trapped
/// and the virtual timer is disabled. Only registers whose reset value is a
/// plain zero are listed: the architecture keeps reserved bits set in a few
/// others, and writing zero there is refused.
package let resetSystemRegisters: [(hv_sys_reg_t, UInt64)] = [
    (HV_SYS_REG_SCTLR_EL1, 0),
    (HV_SYS_REG_TTBR0_EL1, 0),
    (HV_SYS_REG_TTBR1_EL1, 0),
    (HV_SYS_REG_TCR_EL1, 0),
    (HV_SYS_REG_MAIR_EL1, 0),
    (HV_SYS_REG_AMAIR_EL1, 0),
    (HV_SYS_REG_VBAR_EL1, 0),
    (HV_SYS_REG_SP_EL0, 0),
    (HV_SYS_REG_SP_EL1, 0),
    (HV_SYS_REG_ELR_EL1, 0),
    (HV_SYS_REG_SPSR_EL1, 0),
    (HV_SYS_REG_CPACR_EL1, 0),
    (HV_SYS_REG_CONTEXTIDR_EL1, 0),
    (HV_SYS_REG_CNTKCTL_EL1, 0),
    (HV_SYS_REG_TPIDR_EL0, 0),
    (HV_SYS_REG_TPIDR_EL1, 0),
    (HV_SYS_REG_CNTV_CTL_EL0, 0),
    (HV_SYS_REG_CNTV_CVAL_EL0, 0),
]
