import Darwin
import Foundation
import Testing

@testable import SecantMachine

/// The lifecycle tests stay away from Hypervisor.framework: they only use the
/// states that exist before `build` creates a VM, and the pure failure recording.
@Suite("SecantMachine lifecycle")
struct SecantMachineLifecycleTests {

    private func freshMachine() -> SecantMachine {
        SecantMachine(configuration: SecantMachineConfiguration())
    }

    @Test("a fresh machine is not running")
    func freshMachineIsNotRunning() {
        #expect(freshMachine().isRunning == false)
    }

    @Test("start() before build() throws and leaves the machine not running")
    func startBeforeBuildThrows() {
        let machine = freshMachine()
        #expect(throws: SecantMachineError.self) {
            try machine.start()
        }
        #expect(machine.isRunning == false)
    }

    @Test("stop() can be called twice on a machine that never ran")
    func stopIsIdempotent() {
        let machine = freshMachine()
        machine.stop()
        machine.stop()
        #expect(machine.isRunning == false)
        #expect(machine.control.shouldExit == true)
    }

    @Test("waitUntilStopped() on a machine that never started returns 0 at once")
    func waitOnNeverStartedReturnsZero() {
        let machine = freshMachine()
        #expect(machine.waitUntilStopped() == 0)
        machine.stop()
        #expect(machine.waitUntilStopped() == 0)
        #expect(machine.waitUntilStopped() == 0)
    }

    @Test("a stopped machine cannot be built or started again")
    func stoppedMachineCannotRestart() {
        let machine = freshMachine()
        machine.stop()
        #expect(throws: SecantMachineError.self) {
            try machine.start()
        }
        #expect(throws: SecantMachineError.self) {
            try machine.build(diagnostics: SecantDiagnostics())
        }
    }

    @Test("the first run failure is kept; later ones are reported as not first")
    func firstRunFailureWins() {
        let machine = freshMachine()
        #expect(machine.runFailure == nil)
        #expect(machine.recordRunFailure(SecantMachineError.failed("first")) == true)
        #expect(machine.recordRunFailure(SecantMachineError.failed("second")) == false)
        #expect(machine.runFailure as? SecantMachineError == .failed("first"))
    }

    @Test("a registered vCPU identifier is cleared when the lifecycle releases it")
    func vCPUIdentifiersCanBeCleared() {
        let machine = freshMachine()
        machine.control.configure(cpuCount: 2)
        machine.control.setVCpu(0, id: 7)
        machine.control.setVCpu(1, id: 9)
        #expect(machine.control.registeredVCpuIDs == [7, 9])
        machine.control.clearVCpuIDs()
        #expect(machine.control.registeredVCpuIDs.isEmpty)
    }

    @Test("startThread applies the requested pthread QoS class")
    func startThreadAppliesRequestedQoS() throws {
        final class Capture: @unchecked Sendable {
            var qos: qos_class_t = QOS_CLASS_UNSPECIFIED
        }
        let capture = Capture()
        let done = DispatchSemaphore(value: 0)
        let thread = try startThread(qos: QOS_CLASS_USER_INITIATED) {
            capture.qos = qos_class_self()
            done.signal()
        }
        done.wait()
        pthread_join(thread, nil)

        #expect(capture.qos == QOS_CLASS_USER_INITIATED)
    }
}
