// IntersectApp: sidebar view with the VM list and broken bundles.

import SwiftUI
import IntersectAppModel
import IntersectCore
import IntersectRuntime
import AppKit

struct SidebarContent: View {
    let items: [VMItem]
    let brokenBundles: [URL]
    @Binding var selection: String?
    let onCreate: () -> Void
    let onDelete: (VMItem) -> Void
    let onDeleteBroken: (URL) -> Void

    var body: some View {
        List(selection: $selection) {
            Section {
                ForEach(items) { item in
                    SidebarRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Delete…") {
                                onDelete(item)
                            }
                            .disabled(!isQuiescent(item.state))
                        }
                }
            } header: {
                Text("Virtual Machines")
                    .font(.headline)
            }

            if !brokenBundles.isEmpty {
                Section {
                    ForEach(brokenBundles, id: \.self) { url in
                        BrokenBundleRow(url: url) {
                            onDeleteBroken(url)
                        }
                    }
                } header: {
                    Text("Broken Bundles")
                        .font(.headline)
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            guard let id = selection, let item = items.first(where: { $0.id == id }),
                  isQuiescent(item.state) else { return }
            onDelete(item)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button(action: onCreate) {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.trailing, 8)
            }
            .padding(.vertical, 4)
            .background(.ultraThickMaterial)
        }
    }
}

/// A VM can be deleted only once its session has come to rest. Mirrors the model's refusal.
private func isQuiescent(_ state: VMSessionState) -> Bool {
    switch state {
    case .stopped, .exited, .failed: return true
    case .starting, .running, .paused, .stopping: return false
    }
}

struct SidebarRow: View {
    let item: VMItem

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon(for: item.guest))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                Text(item.backend.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StateDot(state: item.state)
        }
        .padding(.vertical, 2)
    }

    private func icon(for guest: GuestOS) -> String {
        switch guest {
        case .windowsARM: return "display"
        case .linuxARM: return "server.rack"
        }
    }
}

struct BrokenBundleRow: View {
    let url: URL
    let onDelete: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            Text(url.lastPathComponent)
                .lineLimit(1)
                .foregroundStyle(.secondary)
            Spacer()
            Button(action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

#if DEBUG
#Preview("Sidebar Empty") {
    SidebarContent(
        items: [],
        brokenBundles: [],
        selection: .constant(nil),
        onCreate: {},
        onDelete: { _ in },
        onDeleteBroken: { _ in }
    )
    .frame(width: 260, height: 400)
}

#Preview("Sidebar Three") {
    SidebarContent(
        items: previewItems(),
        brokenBundles: [],
        selection: .constant(previewItems()[1].id),
        onCreate: {},
        onDelete: { _ in },
        onDeleteBroken: { _ in }
    )
    .frame(width: 260, height: 400)
}

private func previewItems() -> [VMItem] {
    [
        VMItem(
            name: "Ubu",
            guest: .linuxARM,
            backend: .vz,
            cpuCount: 2,
            memoryMiB: 2048,
            diskSizeGiB: 32,
            state: .stopped,
            canStart: false
        ),
        VMItem(
            name: "W11",
            guest: .windowsARM,
            backend: .qemu,
            cpuCount: 4,
            memoryMiB: 4096,
            diskSizeGiB: 64,
            state: .running,
            canStart: true
        ),
        VMItem(
            name: "Lab",
            guest: .linuxARM,
            backend: .qemu,
            cpuCount: 2,
            memoryMiB: 2048,
            diskSizeGiB: 16,
            state: .failed("QEMU exited unexpectedly"),
            canStart: true
        )
    ]
}
#endif
