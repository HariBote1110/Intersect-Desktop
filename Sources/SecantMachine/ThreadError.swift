import Darwin
import Foundation
import SecantCore

extension SecantMachine {
/// TEMPORARY, until S7: a background thread cannot hand an error back to main(),
/// so it ends the process exactly as the CLI always has. S7 removes this.
/// The host terminal is restored through `restoreHostTerminal`, which the CLI sets.
package func exitOnThreadError(_ error: Error) -> Never {
    let description = (error as? CustomStringConvertible)?.description ?? "\(error)"
    FileHandle.standardError.write(Data(("ERROR: " + description + "\n").utf8))
    restoreHostTerminal()
    exit(1)
}
}
