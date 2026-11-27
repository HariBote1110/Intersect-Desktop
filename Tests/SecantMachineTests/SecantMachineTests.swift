import Testing

@testable import SecantMachine

@Suite("SecantMachine")
struct SecantMachineTests {

    // MARK: - Helpers

    private func freshMachine() -> SecantMachine {
        SecantMachine(configuration: SecantMachineConfiguration())
    }

    // MARK: - Initial state

    @Test("a fresh machine starts with the values the former globals had")
    func initialValues() {
        let machine = freshMachine()
        #expect(machine.configuration == SecantMachineConfiguration())

        #expect(machine.control.shouldExit == false)
        #expect(machine.control.currentExitCode() == 0)
        #expect(machine.control.currentResetEpoch == 0)
        #expect(machine.control.isResetRequested == false)

        #expect(machine.firmwareBootMode == false)
        #expect(machine.fwCfgBootMode == false)
        #expect(machine.msiRegionSizeValue == 0)
        #expect(machine.rebootOnReset == true)
        #expect(machine.fwCfgTrace == false)
        #expect(machine.lastDMATraceAddress == 0)
        #expect(machine.varsFlashMapping == nil)

        #expect(machine.xhciTraceBase == nil)
        #expect(machine.xhciTraceEnabled == false)

        #expect(machine.stateRound == nil)
        #expect(machine.stateDumpDirectory == nil)
        #expect(machine.stateDumpOriginNanos == 0)
        #expect(machine.stateDumpCount == 0)

        #expect(machine.mmioStatistics.isEnabled == false)
        #expect(machine.screenshot.summary() == nil)
    }

    // MARK: - Isolation

    @Test("two machines do not share state")
    func instancesAreIndependent() {
        let first = freshMachine()
        let second = freshMachine()

        first.firmwareBootMode = true
        first.fwCfgBootMode = true
        first.rebootOnReset = false
        first.fwCfgTrace = true
        first.xhciTraceBase = 0x1000
        first.xhciTraceEnabled = true
        first.stateDumpCount = 3
        first.control.requestExit()
        first.control.setExitCode(2)
        first.mmioStatistics.enable()

        #expect(second.firmwareBootMode == false)
        #expect(second.fwCfgBootMode == false)
        #expect(second.rebootOnReset == true)
        #expect(second.fwCfgTrace == false)
        #expect(second.xhciTraceBase == nil)
        #expect(second.xhciTraceEnabled == false)
        #expect(second.stateDumpCount == 0)
        #expect(second.control.shouldExit == false)
        #expect(second.control.currentExitCode() == 0)
        #expect(second.mmioStatistics.isEnabled == false)
    }
}
