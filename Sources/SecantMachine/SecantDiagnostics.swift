/// The diagnostic switches the machine's set-up reads. They are not part of
/// `SecantMachineConfiguration`, because they change what is logged and written
/// rather than what the machine is.
package struct SecantDiagnostics: Equatable, Sendable {
    /// `--trace-fw-cfg`: log every fw_cfg access.
    package var traceFwCfg: Bool
    /// `--trace-mmio-stats`: count MMIO accesses per address.
    package var traceMMIOStats: Bool
    /// `--screenshot <path.png>`: where the ramfb frame is written.
    package var screenshotPath: String?
    /// `--state-dump-dir <dir>`: where the vCPU state dumps are written.
    package var stateDumpDirectory: String?

    package init(traceFwCfg: Bool = false, traceMMIOStats: Bool = false,
                 screenshotPath: String? = nil, stateDumpDirectory: String? = nil) {
        self.traceFwCfg = traceFwCfg
        self.traceMMIOStats = traceMMIOStats
        self.screenshotPath = screenshotPath
        self.stateDumpDirectory = stateDumpDirectory
    }
}
