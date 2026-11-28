// IntersectApp: preview rendering helper for --render-previews.
//
// `ImageRenderer` cannot draw SwiftUI interactive controls such as `List`, `ScrollView`,
// `TextField`, `Picker`, and `Stepper`, so this file supplies ImageRenderer-friendly
// static approximations of the same scenes for the PNG previews. The real app continues
// to use `SidebarContent`, `DetailContent`, and `CreateSheetContent` from the other files.

import SwiftUI
import AppKit
import IntersectAppModel
import IntersectCore
import IntersectRuntime

/// Renders the six preview scenes in light and dark modes into the given directory.
@MainActor
func renderPreviews(into directoryURL: URL) {
    let fileManager = FileManager.default
    try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

    let scenes: [(name: String, view: AnyView)] = [
        ("sidebar-empty", AnyView(sidebarEmpty)),
        ("sidebar-three", AnyView(sidebarThree)),
        ("detail-stopped", AnyView(detailStopped)),
        ("detail-running", AnyView(detailRunning)),
        ("create-valid", AnyView(createValid)),
        ("create-issues", AnyView(createIssues)),
        ("create-windows-install", AnyView(createWindowsInstall))
    ]

    let size = CGSize(width: 900, height: 600)

    for (name, view) in scenes {
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let imageRenderer = ImageRenderer(
                content: view
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
            )
            imageRenderer.scale = 2

            guard let nsImage = imageRenderer.nsImage else {
                fatalError("Failed to render \(name) in \(scheme == .light ? "light" : "dark")")
            }
            guard let png = pngData(from: nsImage) else {
                fatalError("Failed to encode PNG for \(name) in \(scheme == .light ? "light" : "dark")")
            }
            let suffix = scheme == .dark ? "dark" : "light"
            let url = directoryURL.appendingPathComponent("\(name)-\(suffix).png")
            try? png.write(to: url)
        }
    }
}

private func pngData(from image: NSImage) -> Data? {
    guard let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
    return bitmap.representation(using: .png, properties: [:])
}

// MARK: - Preview scenes

@MainActor
private var sidebarEmpty: some View {
    SidebarPreviewBody(
        items: [],
        brokenBundles: [],
        selection: .constant(nil),
        onCreate: {},
        onDeleteBroken: { _ in }
    )
}

@MainActor
private var sidebarThree: some View {
    let items = [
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
    return SidebarPreviewBody(
        items: items,
        brokenBundles: [URL(fileURLWithPath: "/tmp/broken-vm.intersectvm")],
        selection: .constant(items[1].id),
        onCreate: {},
        onDeleteBroken: { _ in }
    )
}

@MainActor
private var detailStopped: some View {
    DetailPreviewBody(
        item: VMItem(
            name: "W11",
            guest: .windowsARM,
            backend: .qemu,
            cpuCount: 4,
            memoryMiB: 4096,
            diskSizeGiB: 64,
            state: .stopped,
            canStart: true
        ),
        snapshots: previewSnapshots,
        snapshotBusy: false
    )
}

@MainActor
private var detailRunning: some View {
    DetailPreviewBody(
        item: VMItem(
            name: "Ubu",
            guest: .linuxARM,
            backend: .qemu,
            cpuCount: 2,
            memoryMiB: 2048,
            diskSizeGiB: 32,
            state: .running,
            canStart: false
        ),
        snapshots: [],
        snapshotBusy: false
    )
}

private let previewSnapshots = [
    VMSnapshot(
        id: "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
        name: "fresh install",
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

@MainActor
private var createValid: some View {
    CreatePreviewBody(
        draft: VMDraft(
            name: "W11",
            guest: .windowsARM,
            backend: .qemu,
            cpuCount: 4,
            memoryMiB: 4096,
            diskSizeGiB: 64,
            limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)
        ),
        issues: []
    )
}

/// The real create sheet with the Windows install section on, for the render check.
@MainActor
private var createWindowsInstall: some View {
    CreateInstallPreviewHost(
        draft: VMDraft(
            name: "Windows 11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 4,
            memoryMiB: 4096,
            diskSizeGiB: 64,
            limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)
        ),
        install: previewWindowsInstallForm
    )
}

@MainActor
private struct CreateInstallPreviewHost: View {
    @State var draft: VMDraft
    @State var install: WindowsInstallForm

    var body: some View {
        CreateSheetContent(
            draft: $draft,
            issues: [],
            install: $install,
            installProblem: nil,
            isInspecting: false,
            onChooseISO: {},
            onCreate: {},
            onCancel: {}
        )
    }
}

@MainActor
private var previewWindowsInstallForm: WindowsInstallForm {
    var form = WindowsInstallForm()
    form.chooseISO(
        URL(fileURLWithPath: "/Downloads/Win11_ARM64.iso"),
        images: [
            WindowsImageInfo(
                index: 6,
                name: "Windows 11 Pro",
                displayName: "Windows 11 Pro",
                architecture: 12,
                languages: ["en-US", "ja-JP"],
                defaultLanguage: "en-US"
            )
        ],
        vmName: "Windows 11",
        preferredLanguage: "ja-JP",
        timeZoneIdentifier: "Asia/Tokyo",
        userName: "yuki"
    )
    return form
}

@MainActor
private var createIssues: some View {
    CreatePreviewBody(
        draft: VMDraft(
            name: "",
            guest: .windowsARM,
            backend: .qemu,
            cpuCount: 16,
            memoryMiB: 4096,
            diskSizeGiB: 64,
            limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)
        ),
        issues: [.emptyName, .cpuOutOfRange(1...8)]
    )
}

// MARK: - ImageRenderer-friendly sidebar preview

@MainActor
private struct SidebarPreviewBody: View {
    let items: [VMItem]
    let brokenBundles: [URL]
    @Binding var selection: String?
    let onCreate: () -> Void
    let onDeleteBroken: (URL) -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Virtual Machines")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .padding(.horizontal)
                    .padding(.top, 12)

                ForEach(items) { item in
                    HStack(spacing: 8) {
                        Image(systemName: icon(for: item.guest))
                            .frame(width: 20)
                            .foregroundStyle(.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                            Text(item.backend.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        StateDot(state: item.state)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                    .background(selection == item.id ? Color.accentColor.opacity(0.2) : Color.clear)
                    .cornerRadius(6)
                }

                if !brokenBundles.isEmpty {
                    Text("Broken Bundles")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .padding(.horizontal)
                        .padding(.top, 16)

                    ForEach(brokenBundles, id: \.self) { url in
                        HStack {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                            Text(url.lastPathComponent)
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Delete")
                                .foregroundStyle(.red)
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 4)
                    }
                }

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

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
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }

    private func icon(for guest: GuestOS) -> String {
        switch guest {
        case .windowsARM: return "display"
        case .linuxARM: return "server.rack"
        }
    }
}

// MARK: - ImageRenderer-friendly detail preview

@MainActor
private struct DetailPreviewBody: View {
    let item: VMItem
    let snapshots: [VMSnapshot]
    let snapshotBusy: Bool

    private var isStopped: Bool {
        switch item.state {
        case .stopped, .exited, .failed: return true
        default: return false
        }
    }

    private var isRunning: Bool {
        if case .running = item.state { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: icon(for: item.guest))
                    .font(.title)
                    .foregroundStyle(.primary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.title)
                        .foregroundStyle(.primary)
                    Text("\(item.guest.rawValue) · \(item.backend.displayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    StateDot(state: item.state)
                    Text(stateLabel(for: item.state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                previewButton("Start", enabled: item.canStart)
                previewButton("Start with ISO…", enabled: item.canStart)
                Spacer()
                previewButton("Shut Down", enabled: isRunning)
                previewButton("Force Stop", enabled: !isStopped)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Configuration")
                    .font(.headline)
                    .foregroundStyle(.primary)
                configRow("CPU", value: "\(item.cpuCount) cores")
                configRow("Memory", value: "\(item.memoryMiB) MiB")
                configRow("Disk", value: "\(item.diskSizeGiB) GiB")
                configRow("Network", value: "NAT")
                configRow("Backend", value: item.backend.displayName)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Snapshots")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Spacer()
                    previewButton("Create", enabled: isStopped && !snapshotBusy)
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
                                        .foregroundStyle(.primary)
                                    Text(snapshotDate(snapshot.createdAt))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 4) {
                                    previewButton("Restore", enabled: isStopped && !snapshotBusy)
                                    previewButton("Delete", enabled: !snapshotBusy)
                                }
                            }
                        }
                    }
                }

                if !isStopped {
                    Text("Snapshots are only available while the VM is stopped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func configRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.primary)
            Spacer()
            Text(value)
                .foregroundStyle(.primary)
        }
    }

    private func previewButton(_ title: String, enabled: Bool) -> some View {
        Text(title)
            .font(.body)
            .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(6)
            .opacity(enabled ? 1.0 : 0.5)
    }

    private func icon(for guest: GuestOS) -> String {
        switch guest {
        case .windowsARM: return "display"
        case .linuxARM: return "server.rack"
        }
    }

    private func stateLabel(for state: VMSessionState) -> String {
        switch state {
        case .starting: return "Starting"
        case .running: return "Running"
        case .paused: return "Paused"
        case .stopping: return "Stopping"
        case .stopped: return "Stopped"
        case .exited: return "Exited"
        case .failed: return "Failed"
        }
    }
}

private func snapshotDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

// MARK: - ImageRenderer-friendly create preview

@MainActor
private struct CreatePreviewBody: View {
    let draft: VMDraft
    let issues: [VMDraftIssue]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create Virtual Machine")
                .font(.title2)
                .foregroundStyle(.primary)

            HStack {
                Text("Operating System")
                    .foregroundStyle(.primary)
                Spacer()
                segmentedPicker(
                    options: [("Windows", GuestOS.windowsARM == draft.guest),
                              ("Linux", GuestOS.linuxARM == draft.guest)]
                )
            }

            HStack {
                Text("Name")
                    .foregroundStyle(.primary)
                Spacer()
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.gray.opacity(0.4), lineWidth: 1)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                        .frame(width: 320, height: 28)
                    if draft.name.isEmpty {
                        Text("Name")
                            .foregroundStyle(.secondary)
                            .padding(.leading, 6)
                    } else {
                        Text(draft.name)
                            .foregroundStyle(.primary)
                            .padding(.leading, 6)
                    }
                }
            }

            stepperRow("CPU", value: "\(draft.cpuCount) cores")
            stepperRow("Memory", value: "\(draft.memoryMiB / 1024) GiB")
            stepperRow("Disk", value: "\(draft.diskSizeGiB) GiB")

            HStack {
                Text("Backend")
                    .foregroundStyle(.primary)
                Spacer()
                let options = draft.guest.supportedBackends.map { ($0.displayName, $0 == draft.backend) }
                segmentedPicker(options: options)
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(0..<issues.count, id: \.self) { index in
                        Text(issueText(for: issues[index]))
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }

            Spacer()

            HStack {
                Spacer()
                Text("Cancel")
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                Text("Create")
                    .foregroundStyle(issues.isEmpty ? Color.white : Color.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(issues.isEmpty ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(6)
            }
        }
        .padding()
        .frame(width: 500)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func stepperRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.primary)
            Spacer()
            HStack(spacing: 4) {
                Text(value)
                    .foregroundStyle(.primary)
                VStack(spacing: 0) {
                    Image(systemName: "chevron.up")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 14, height: 22)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(4)
            }
        }
    }

    private func segmentedPicker(options: [(String, Bool)]) -> some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                Text(options[index].0)
                    .foregroundStyle(options[index].1 ? Color.white : Color.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(options[index].1 ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
            }
        }
        .cornerRadius(6)
    }

    private func issueText(for issue: VMDraftIssue) -> String {
        switch issue {
        case .emptyName:
            return "Name is required."
        case .invalidName(let reason):
            return "Invalid name: \(reason)"
        case .duplicateName:
            return "A virtual machine with this name already exists."
        case .cpuOutOfRange(let range):
            return "CPU must be between \(range.lowerBound) and \(range.upperBound)."
        case .memoryOutOfRange(let range):
            return "Memory must be between \(range.lowerBound / 1024) and \(range.upperBound / 1024) GiB."
        case .diskOutOfRange(let range):
            return "Disk size must be between \(range.lowerBound) and \(range.upperBound) GiB."
        case .backendNotAllowed(let backend, let guest):
            return "\(backend.displayName) is not available for \(guest.rawValue)."
        }
    }
}
