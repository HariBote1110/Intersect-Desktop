import Testing

@testable import SecantCore

/// V4f: a secondary vCPU that is waiting for PSCI CPU_ON never reaches the top
/// of the run loop, so it cannot report. The dump says so instead of "no
/// report", and such a vCPU counts as quiescent.
@Suite("Powered-off vCPU in a state dump")
struct PoweredOffVCPUDumpTests {
    @Test("A powered-off vCPU is written with the fixed wording")
    func poweredOffLine() {
        #expect(stateDumpPoweredOffLine(index: 2)
            == "vcpu 2: powered off (waiting for PSCI CPU_ON)\n")
    }

    @Test("A dump is quiescent when every vCPU reported")
    func allReported() {
        #expect(isStateDumpQuiescent(vcpuCount: 4, reported: 4, poweredOff: 0))
    }

    @Test("Powered-off vCPUs count towards quiescence")
    func poweredOffCountsAsQuiescent() {
        #expect(isStateDumpQuiescent(vcpuCount: 4, reported: 1, poweredOff: 3))
    }

    @Test("A vCPU that neither reported nor is powered off makes the dump not quiescent")
    func missingVCPUIsNotQuiescent() {
        #expect(!isStateDumpQuiescent(vcpuCount: 4, reported: 1, poweredOff: 2))
        #expect(!isStateDumpQuiescent(vcpuCount: 4, reported: 0, poweredOff: 0))
    }
}
