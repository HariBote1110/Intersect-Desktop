// IntersectApp: entry point. Supports a hidden `--render-previews <dir>` mode.

import SwiftUI
import AppKit
import IntersectAppModel
import IntersectCore
import IntersectRuntime

// The entry point is main.swift, which runs the Secant helper mode before this app starts.
struct IntersectApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup {
            LibraryContainer(appDelegate: appDelegate)
        }

        Settings {
            IntersectSettingsView()
        }
    }

    init() {
        guard CommandLine.arguments.contains("--render-previews") else { return }
        NSApplication.shared.setActivationPolicy(.prohibited)
    }
}

// MARK: - App delegate

/// Handles the application's lifecycle, including graceful VM shutdown and preview rendering.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    weak var libraryModel: LibraryModel?

    /// The directory to render previews into, or `nil` for normal launch.
    private let previewDirectory: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--render-previews"), index + 1 < args.count else {
            return nil
        }
        return URL(fileURLWithPath: args[index + 1])
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        if previewDirectory != nil {
            NSApplication.shared.setActivationPolicy(.prohibited)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let directory = previewDirectory {
            renderPreviews(into: directory)
            exit(0)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = libraryModel, model.hasRunningVMs else {
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "Shut down running virtual machines?")
        alert.informativeText = String(localized: "Intersect will ask every running VM to shut down before quitting.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Shut Down and Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Force Stop and Quit"))
        if #available(macOS 15.0, *) {
            alert.buttons[2].hasDestructiveAction = true
        }

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            model.requestPowerOffAll()
            Task {
                try? await Task.sleep(for: .seconds(30))
                stopRemainingRunningVMs(model: model)
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        case .alertThirdButtonReturn:
            model.requestPowerOffAll()
            stopRemainingRunningVMs(model: model)
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    private func stopRemainingRunningVMs(model: LibraryModel) {
        model.items.filter { item in
            switch item.state {
            case .running, .starting, .stopping, .paused:
                return true
            default:
                return false
            }
        }.forEach { model.forceStop($0.id) }
    }
}

// MARK: - Live library container

@MainActor
struct LibraryContainer: View {
    let appDelegate: AppDelegate
    @State private var model: LibraryModel? = nil

    init(appDelegate: AppDelegate) {
        self.appDelegate = appDelegate
    }

    var body: some View {
        Group {
            if let model {
                LibraryView(model: model)
                    .onAppear {
                        appDelegate.libraryModel = model
                    }
            } else {
                ProgressView("Loading…")
                    .onAppear { model = makeLiveModel() }
            }
        }
    }

    private func makeLiveModel() -> LibraryModel {
        let environment = ProcessInfo.processInfo.environment
        let rootURL = defaultStoreRootURL(environment: environment)
        let store = VMStore(rootDirectory: rootURL)
        let sessions = VMSessionFactory.live(environment: .live) { bundle in
            AppSecantDisplay(name: bundle.definition.name)
        }
        let helperSessions = Bundle.main.executableURL.map { SecantHelperSessionFactory.live(executable: $0) }
        let model = LibraryModel(store: store, sessions: sessions, helperSessions: helperSessions)
        model.displayPresenter = { name in SecantDisplayRegistry.shared.show(name) }
        return model
    }
}
