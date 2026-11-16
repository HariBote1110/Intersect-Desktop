import Foundation
import IntersectCLI

// Thin entry point: all behaviour lives in IntersectCLI.CommandRunner.
let status = CommandRunner.run(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: ProcessInfo.processInfo.environment,
    standardOutput: { FileHandle.standardOutput.write(Data($0.utf8)) },
    standardError: { FileHandle.standardError.write(Data($0.utf8)) }
)
exit(status)
