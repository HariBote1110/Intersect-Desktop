// IntersectApp: status indicator used by the VM list.

import SwiftUI
import IntersectRuntime

/// A small coloured dot showing the VM state.
struct StateDot: View {
    let state: VMSessionState

    var body: some View {
        Circle()
            .fill(colour(for: state))
            .frame(width: 8, height: 8)
            .help(text(for: state))
    }

    private func colour(for state: VMSessionState) -> Color {
        switch state {
        case .running:
            return .green
        case .starting, .stopping:
            return .yellow
        case .paused, .stopped, .exited:
            return .gray
        case .failed:
            return .red
        }
    }

    private func text(for state: VMSessionState) -> String {
        switch state {
        case .starting: return "Starting"
        case .running: return "Running"
        case .paused: return "Paused"
        case .stopping: return "Stopping"
        case .stopped, .exited: return "Stopped"
        case .failed: return "Failed"
        }
    }
}
