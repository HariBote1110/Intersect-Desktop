// secant-restart-check: builds, starts and stops two Linux machines in one process.
//
// Each round is a new SecantMachine, so the second round shows that the first
// round's VM was destroyed and that a new one can be created by the same process.
// Hypervisor.framework allows one VM per process, so this is the check that matters.
//
// It is not run by the build. Run it only when no other VM is running:
//   .build/release/secant-restart-check --kernel <Image> --initrd <initramfs> [--seconds N]

import Foundation
import SecantMachine

private func usage() -> Never {
    FileHandle.standardError.write(Data(
        "usage: secant-restart-check --kernel <Image> --initrd <initramfs> [--seconds N]\n".utf8))
    exit(2)
}

private func parseArguments() -> (kernel: String, initrd: String, seconds: Double) {
    var kernel: String?
    var initrd: String?
    var seconds = 5.0
    var arguments = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = arguments.next() {
        switch argument {
        case "--kernel":
            guard let value = arguments.next() else { usage() }
            kernel = value
        case "--initrd":
            guard let value = arguments.next() else { usage() }
            initrd = value
        case "--seconds":
            guard let value = arguments.next(), let number = Double(value), number >= 0 else { usage() }
            seconds = number
        default:
            usage()
        }
    }
    guard let kernel, let initrd else { usage() }
    return (kernel, initrd, seconds)
}

private func runRestartCheck() -> Int32 {
    let arguments = parseArguments()
    var configuration = SecantMachineConfiguration()
    configuration.kernelPath = arguments.kernel
    configuration.initrdPath = arguments.initrd
    configuration.append = "console=ttyAMA0"
    configuration.memoryMiB = 512
    configuration.cpuCount = 1

    for round in 1 ... 2 {
        let machine = SecantMachine(configuration: configuration)
        do {
            try machine.build(diagnostics: SecantDiagnostics())
            try machine.start()
        } catch {
            FileHandle.standardError.write(Data("round \(round): could not start: \(error)\n".utf8))
            machine.stop()
            _ = machine.waitUntilStopped()
            return 1
        }
        Thread.sleep(forTimeInterval: arguments.seconds)
        machine.stop()
        let code = machine.waitUntilStopped()
        print("round \(round): exit=\(code)")
    }
    return 0
}

exit(runRestartCheck())
