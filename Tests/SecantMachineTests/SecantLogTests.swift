import Foundation
import Testing

@testable import SecantMachine

/// The log sink tests never reach Hypervisor.framework. They use the set-up paths that
/// fail before `hv_vm_create`, and the pure failure recording.
@Suite("SecantMachine log sink")
struct SecantLogTests {

    /// Collects every write the machine makes, in order.
    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(SecantLogStream, String)] = []

        var sink: SecantLogSink {
            SecantLogSink { stream, text in
                self.lock.lock()
                self.items.append((stream, text))
                self.lock.unlock()
            }
        }

        var all: [(SecantLogStream, String)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private func makeMachine(logging capture: Capture) -> SecantMachine {
        let machine = SecantMachine(configuration: SecantMachineConfiguration())
        machine.logSink = capture.sink
        return machine
    }

    /// A 8 KiB file with a valid arm64 Image header: "ARMd" at offset 56, image_size at 16.
    private func writeKernelImage(in directory: URL) throws -> String {
        var bytes = [UInt8](repeating: 0, count: 8192)
        bytes[16] = 0x00; bytes[17] = 0x10 // image_size = 0x1000
        bytes[56] = 0x41; bytes[57] = 0x52; bytes[58] = 0x4d; bytes[59] = 0x64
        let url = directory.appendingPathComponent("Image")
        try Data(bytes).write(to: url)
        return url.path
    }

    @Test("a build that fails after the kernel header reports its line on stdout")
    func buildReportsKernelLineBeforeFailing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let kernelPath = try writeKernelImage(in: directory)
        let missingInitrd = directory.appendingPathComponent("no-such-initrd").path

        var configuration = SecantMachineConfiguration()
        configuration.kernelPath = kernelPath
        configuration.initrdPath = missingInitrd
        let capture = Capture()
        let machine = SecantMachine(configuration: configuration)
        machine.logSink = capture.sink

        #expect(throws: SecantMachineError.self) {
            try machine.build(diagnostics: SecantDiagnostics())
        }

        let lines = capture.all.filter { $0.0 == .standardOutput }.map(\.1)
        #expect(lines.first == "[v2] kernel: \(kernelPath) 8192 bytes\n")
    }

    @Test("a run failure is reported on stderr, verbatim, through the sink")
    func runFailureGoesToStandardError() {
        let capture = Capture()
        let machine = makeMachine(logging: capture)

        machine.failRun(SecantMachineError.failed("vCPU 0 fell over"))

        let errors = capture.all.filter { $0.0 == .standardError }.map(\.1)
        #expect(errors == ["ERROR: \(SecantMachineError.failed("vCPU 0 fell over"))\n"])
        #expect(capture.all.filter { $0.0 == .standardOutput }.isEmpty)
    }

    @Test("the discard sink drops every write without failing the run")
    func discardSinkDropsEverything() {
        let machine = SecantMachine(configuration: SecantMachineConfiguration())
        machine.logSink = .discard

        machine.failRun(SecantMachineError.failed("silent"))

        // The failure is still recorded for the caller; only the console text is dropped.
        #expect(machine.runFailure != nil)
        SecantLogSink.discard.write(.standardOutput, "ignored\n")
        SecantLogSink.discard.write(.standardError, "ignored\n")
    }

    @Test("log() appends exactly one newline; logError() writes its text verbatim")
    func helpersWriteExactText() {
        let capture = Capture()
        let machine = makeMachine(logging: capture)

        machine.log("[v2] hello")
        machine.log("")
        machine.logError("ERROR: raw\n")

        #expect(capture.all.count == 3)
        #expect(capture.all[0].0 == .standardOutput && capture.all[0].1 == "[v2] hello\n")
        #expect(capture.all[1].0 == .standardOutput && capture.all[1].1 == "\n")
        #expect(capture.all[2].0 == .standardError && capture.all[2].1 == "ERROR: raw\n")
    }
}
