// IntersectApp: create-VM sheet content.

import SwiftUI
import IntersectAppModel
import IntersectCore

struct CreateSheetContent: View {
    @Binding var draft: VMDraft
    let issues: [VMDraftIssue]
    let onCreate: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create Virtual Machine")
                .font(.title2)
                .foregroundStyle(.primary)

            Picker("Operating System", selection: $draft.guest) {
                Text("Windows").tag(GuestOS.windowsARM)
                Text("Linux").tag(GuestOS.linuxARM)
            }
            .pickerStyle(.segmented)
            .onChange(of: draft.guest) { _, newGuest in
                if !newGuest.supportedBackends.contains(draft.backend) {
                    draft.backend = newGuest.defaultBackend
                }
            }

            TextField("Name", text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .foregroundStyle(.primary)

            Stepper(value: $draft.cpuCount, in: draft.limits.cpu, step: 1) {
                LabeledContent("CPU", value: String(localized: "\(draft.cpuCount) cores"))
                    .foregroundStyle(.primary)
            }

            Stepper(value: $draft.memoryMiB, in: draft.limits.memoryMiB, step: 1024) {
                LabeledContent("Memory", value: "\(draft.memoryMiB / 1024) GiB")
                    .foregroundStyle(.primary)
            }

            Stepper(value: $draft.diskSizeGiB, in: draft.limits.diskGiB, step: 1) {
                LabeledContent("Disk", value: "\(draft.diskSizeGiB) GiB")
                    .foregroundStyle(.primary)
            }

            Picker("Backend", selection: $draft.backend) {
                ForEach(draft.guest.supportedBackends, id: \.self) { backend in
                    Text(backend.displayName).tag(backend)
                        .foregroundStyle(.primary)
                }
            }
            .pickerStyle(.segmented)
            .foregroundStyle(.primary)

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
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: onCreate)
                    .disabled(!issues.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 360)
    }

    private func issueText(for issue: VMDraftIssue) -> String {
        switch issue {
        case .emptyName:
            return String(localized: "Name is required.")
        case .invalidName(let reason):
            return String(localized: "Invalid name: \(reason)")
        case .duplicateName:
            return String(localized: "A virtual machine with this name already exists.")
        case .cpuOutOfRange(let range):
            return String(localized: "CPU must be between \(range.lowerBound) and \(range.upperBound).")
        case .memoryOutOfRange(let range):
            return String(localized: "Memory must be between \(range.lowerBound / 1024) and \(range.upperBound / 1024) GiB.")
        case .diskOutOfRange(let range):
            return String(localized: "Disk size must be between \(range.lowerBound) and \(range.upperBound) GiB.")
        case .backendNotAllowed(let backend, let guest):
            return String(localized: "\(backend.displayName) is not available for \(guest.rawValue).")
        }
    }
}

#if DEBUG
#Preview("Create Valid") {
    @Previewable @State var draft = VMDraft(
        name: "W11 Preview",
        guest: .windowsARM,
        backend: .qemu,
        cpuCount: 4,
        memoryMiB: 4096,
        diskSizeGiB: 64,
        limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)
    )
    CreateSheetContent(
        draft: $draft,
        issues: [],
        onCreate: {},
        onCancel: {}
    )
    .frame(height: 420)
}

#Preview("Create Issues") {
    @Previewable @State var draft = VMDraft(
        name: "",
        guest: .windowsARM,
        backend: .qemu,
        cpuCount: 16,
        memoryMiB: 4096,
        diskSizeGiB: 64,
        limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)
    )
    let issues: [VMDraftIssue] = [
        .emptyName,
        .cpuOutOfRange(1...8)
    ]
    CreateSheetContent(
        draft: $draft,
        issues: issues,
        onCreate: {},
        onCancel: {}
    )
    .frame(height: 420)
}
#endif
