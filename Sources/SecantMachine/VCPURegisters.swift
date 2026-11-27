import Hypervisor
import SecantCore

extension SecantMachine {
package func readRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t) throws -> UInt64 {
    var value: UInt64 = 0
    try check("hv_vcpu_get_reg", hv_vcpu_get_reg(vcpu, which, &value))
    return value
}

package func writeRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t, _ value: UInt64) throws {
    try check("hv_vcpu_set_reg", hv_vcpu_set_reg(vcpu, which, value))
}

package func readSystemRegister(_ vcpu: hv_vcpu_t, _ which: hv_sys_reg_t) throws -> UInt64 {
    var value: UInt64 = 0
    try check("hv_vcpu_get_sys_reg", hv_vcpu_get_sys_reg(vcpu, which, &value))
    return value
}
}

extension SecantMachine {
/// X0..X30 are numbered consecutively from HV_REG_X0.
package func generalRegister(_ index: UInt64) throws -> hv_reg_t {
    guard index <= 30 else {
        throw SecantMachineError.failed("x\(index) is not a general purpose register")
    }
    return hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
}
}
