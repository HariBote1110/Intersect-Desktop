// IntersectApp: detail view for a selected VM.

import SwiftUI
import IntersectAppModel
import IntersectCore
import IntersectRuntime

struct DetailContent: View {
    let item: VMItem
    let snapshots: [VMSnapshot]
    let snapshotBusy: Bool
    let onStart: () -> Void
    let onStartWithISO: () -> Void
    let onRequestPowerOff: () -> Void
    let onForceStop: () -> Void
    let onShowDisplay: () -> Void
    let onCreateSnapshot: () -> Void
    let onRestoreSnapshot: (String) -> Void
    let onDeleteSnapshot: (String) -> Void
    /// Saves a stopped VM's configuration; returns false when the change is refused.
    let onUpdateConfiguration: (Int, Int, Int, (width: Int, height: Int)?, Bool?, Bool?) -> Bool

    @State private var isEditingConfiguration = false

    private var isStopped: Bool {
        switch item.state {
        case .stopped, .exited, .failed:
            return true
        default:
            return false
        }
    }

    private var isRunning: Bool {
        if case .running = item.state { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(item: item)
                ActionButtons(
                    item: item,
                    isStopped: isStopped,
                    isRunning: isRunning,
                    onStart: onStart,
                    onStartWithISO: onStartWithISO,
                    onRequestPowerOff: onRequestPowerOff,
                    onForceStop: onForceStop,
                    onShowDisplay: onShowDisplay
                )
                ConfigurationSection(
                    item: item,
                    canEdit: isStopped,
                    onEdit: { isEditingConfiguration = true }
                )
                SnapshotSection(
                    snapshots: snapshots,
                    isStopped: isStopped,
                    snapshotBusy: snapshotBusy,
                    onCreate: onCreateSnapshot,
                    onRestore: onRestoreSnapshot,
                    onDelete: onDeleteSnapshot
                )
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(item.name)
        .sheet(isPresented: $isEditingConfiguration) {
            EditConfigurationSheet(
                item: item,
                limits: VMDraftLimits.host(),
                onSave: onUpdateConfiguration,
                onDismiss: { isEditingConfiguration = false }
            )
        }
    }
}

private struct DetailHeader: View {
    let item: VMItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon(for: item.guest))
                .font(.title)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.title)
                Text("\(item.guest.rawValue) · \(item.backend.displayName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(.none)
            }
            Spacer()
            HStack(spacing: 6) {
                StateDot(state: item.state)
                Text(stateLabel(for: item.state))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func icon(for guest: GuestOS) -> String {
        switch guest {
        case .windowsARM: return "display"
        case .linuxARM: return "server.rack"
        }
    }
}

private struct ActionButtons: View {
    let item: VMItem
    let isStopped: Bool
    let isRunning: Bool
    let onStart: () -> Void
    let onStartWithISO: () -> Void
    let onRequestPowerOff: () -> Void
    let onForceStop: () -> Void
    let onShowDisplay: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button("Start", action: onStart)
                .disabled(!item.canStart)
            Button("Start with ISO…", action: onStartWithISO)
                .disabled(!item.canStart)
            Spacer()
            if item.backend == .intersect {
                Button("Show Display", action: onShowDisplay)
                    .disabled(!isRunning)
            }
            Button("Shut Down", action: onRequestPowerOff)
                .disabled(!isRunning)
            Button("Force Stop", action: onForceStop)
                .disabled(isStopped)
        }
        .controlSize(.regular)
    }
}

private struct ConfigurationSection: View {
    let item: VMItem
    let canEdit: Bool
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Configuration")
                    .font(.headline)
                Spacer()
                Button("Edit…", action: onEdit)
                    .disabled(!canEdit)
            }
            LabeledContent("CPU", value: String(localized: "\(item.cpuCount) cores"))
            LabeledContent("Memory", value: "\(item.memoryMiB) MiB")
            LabeledContent("Disk", value: "\(item.diskSizeGiB) GiB")
            if item.backend == .intersect {
                let display = item.display ?? DisplayDefinition.defaultFrame
                let scaleLabel = item.retinaDisplay ? "Retina" : "1x"
                LabeledContent("Display", value: "\(display.width) × \(display.height) (\(scaleLabel))")
            }
            LabeledContent("Network", value: "NAT")
            LabeledContent("Backend", value: item.backend.displayName)
        }
    }
}

private struct SnapshotSection: View {
    let snapshots: [VMSnapshot]
    let isStopped: Bool
    let snapshotBusy: Bool
    let onCreate: () -> Void
    let onRestore: (String) -> Void
    let onDelete: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Snapshots")
                    .font(.headline)
                Spacer()
                Button("Create") {
                    onCreate()
                }
                .disabled(!isStopped || snapshotBusy)
            }

            if snapshots.isEmpty {
                Text("No snapshots yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(snapshots) { snapshot in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snapshot.name)
                                    .font(.callout)
                                Text(snapshotDate(snapshot.createdAt))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Button("Restore") {
                                    onRestore(snapshot.id)
                                }
                                .disabled(!isStopped || snapshotBusy)
                                Button("Delete") {
                                    onDelete(snapshot.id)
                                }
                                .disabled(snapshotBusy)
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if !isStopped {
                Text("Snapshots are only available while the VM is stopped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension VMSnapshot: Identifiable {}

private func snapshotDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

private func stateLabel(for state: VMSessionState) -> String {
    switch state {
    case .starting: return String(localized: "Starting")
    case .running: return String(localized: "Running")
    case .paused: return String(localized: "Paused")
    case .stopping: return String(localized: "Stopping")
    case .stopped: return String(localized: "Stopped")
    case .exited: return String(localized: "Exited")
    case .failed: return String(localized: "Failed")
    }
}

#if DEBUG
private let previewStoppedItem = VMItem(
    name: "W11",
    guest: .windowsARM,
    backend: .qemu,
    cpuCount: 4,
    memoryMiB: 4096,
    diskSizeGiB: 64,
    state: .stopped,
    canStart: true
)

private let previewRunningItem = VMItem(
    name: "Ubu",
    guest: .linuxARM,
    backend: .qemu,
    cpuCount: 2,
    memoryMiB: 2048,
    diskSizeGiB: 32,
    state: .running,
    canStart: true
)

private let previewSnapshots = [
    VMSnapshot(
        id: "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
        name: "fresh",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        definition: VMDefinition(
            name: "W11",
            guest: .windowsARM,
            backend: .qemu,
            cpuCount: 4,
            memoryMiB: 4096,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: 64)]
        )
    )
]

#Preview("Detail Stopped") {
    DetailContent(
        item: previewStoppedItem,
        snapshots: previewSnapshots,
        snapshotBusy: false,
        onStart: {},
        onStartWithISO: {},
        onRequestPowerOff: {},
        onForceStop: {},
        onShowDisplay: {},
        onCreateSnapshot: {},
        onRestoreSnapshot: { _ in },
        onDeleteSnapshot: { _ in },
        onUpdateConfiguration: { _, _, _, _, _, _ in true }
    )
    .frame(width: 500, height: 500)
}



#Preview("Detail Running") {
    DetailContent(
        item: previewRunningItem,
        snapshots: previewSnapshots,
        snapshotBusy: false,
        onStart: {},
        onStartWithISO: {},
        onRequestPowerOff: {},
        onForceStop: {},
        onShowDisplay: {},
        onCreateSnapshot: {},
        onRestoreSnapshot: { _ in },
        onDeleteSnapshot: { _ in },
        onUpdateConfiguration: { _, _, _, _, _, _ in true }
    )
    .frame(width: 500, height: 500)
}
#endif
