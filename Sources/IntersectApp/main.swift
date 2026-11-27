// IntersectApp: entry point. The app's own executable also runs as a Secant helper
// process (`--secant-helper`), which must not start the SwiftUI app.

import Foundation
import IntersectRuntime

switch SecantHelperArguments.parse(CommandLine.arguments) {
case .notHelper:
    break
case .helper(let arguments):
    runSecantHelper(arguments)
case .invalid(let message):
    FileHandle.standardError.write(Data("intersect: secant helper: \(message)\n".utf8))
    exit(64)
}

IntersectApp.main()
