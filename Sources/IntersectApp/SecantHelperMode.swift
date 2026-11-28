// IntersectApp: the Secant helper process (I4). It runs one Secant VM and its window,
// without the library UI, and speaks the line protocol on stdin and stdout.

import AppKit
import Foundation
import IntersectRuntime

/// Writes protocol lines to stdout. Writes come from several threads.
private final class HelperOutput: @unchecked Sendable {
    private let lock = NSLock()

    func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
    }
}

/// Runs the helper for the VM in `arguments` and never returns: the process ends with the VM.
@MainActor
func runSecantHelper(_ arguments: SecantHelperArguments) -> Never {
    let name = arguments.name
    let output = HelperOutput()

    // No Dock icon and no menu bar: the helper only has the VM's window.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let made: (session: any VMSession, warnings: [String])
    do {
        made = try SecantHelperSessions.make(
            name: name,
            rootURL: URL(fileURLWithPath: arguments.rootPath, isDirectory: true),
            installMedia: arguments.installMedia.map { URL(fileURLWithPath: $0) },
            answerMedia: arguments.answerMedia.map { URL(fileURLWithPath: $0) },
            environment: .live,
            display: { _ in AppSecantDisplay(name: name) }
        )
    } catch {
        output.write(SecantHelperWire.line(for: .failed(VMLaunchMessages.describe(error, name: name))))
        exit(1)
    }
    for warning in made.warnings {
        output.write(SecantHelperWire.line(for: .warning(warning)))
    }

    let host = SecantHelperHost(
        session: made.session,
        emit: { output.write($0) },
        showDisplay: {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    SecantDisplayRegistry.shared.show(name)
                }
            }
        },
        exit: { code in exit(code) }
    )

    DispatchQueue.global().async {
        host.start()
    }

    // Commands arrive on stdin. End of input means the app is gone.
    let reader = Thread {
        var buffer = SecantHelperLineBuffer()
        while true {
            let data = FileHandle.standardInput.availableData
            if data.isEmpty {
                host.inputClosed()
                return
            }
            for line in buffer.append(data) {
                host.receive(line: line)
            }
        }
    }
    reader.start()

    app.run()
    exit(0)
}
