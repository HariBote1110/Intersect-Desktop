/// A set-up or run-time failure of the VMM. The CLI prints `description` after
/// `ERROR: ` and exits with status 1.
public enum SecantMachineError: Error, Equatable, CustomStringConvertible {
    /// A refused step. The message is the text the CLI has always printed.
    case failed(String)
    /// A Hypervisor.framework call returned a non-zero status.
    case hypervisor(call: String, status: Int32)

    public var description: String {
        switch self {
        case .failed(let message):
            return message
        case .hypervisor(let call, let status):
            return "\(call) failed with \(hex32(UInt32(bitPattern: status)))"
        }
    }
}
