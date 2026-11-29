// IntersectApp: create-VM sheet content.

import SwiftUI
import IntersectAppModel
import IntersectCore
import IntersectUnattend

struct CreateSheetContent: View {
    @Binding var draft: VMDraft
    let issues: [VMDraftIssue]
    @Binding var install: WindowsInstallForm
    /// Why the chosen ISO cannot be used, shown under the ISO row. Nil when there is no problem.
    let installProblem: String?
    /// True while the ISO's editions are being read.
    let isInspecting: Bool
    let onChooseISO: () -> Void
    let onCreate: () -> Void
    let onCancel: () -> Void

    /// The install section is offered only for a Windows VM on the Secant Engine.
    private var showsInstall: Bool {
        draft.guest == .windowsARM && draft.backend == .intersect
    }

    /// The Advanced section is collapsed until the user opens it.
    @State private var isAdvancedExpanded = false

    /// A Windows VM on QEMU is not the preferred choice, so the sheet says so.
    private var showsQEMUNote: Bool {
        draft.guest == .windowsARM && draft.backend == .qemu
    }

    /// True when Create runs the unattended install rather than a plain create.
    private var usesInstall: Bool {
        showsInstall && install.isEnabled
    }

    private var canCreate: Bool {
        issues.isEmpty && (!usesInstall || install.isReady)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create Virtual Machine")
                .font(.title2)
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 16) {
                Picker("Operating System", selection: $draft.guest) {
                    Text("Windows").tag(GuestOS.windowsARM)
                    Text("Linux").tag(GuestOS.linuxARM)
                }
                .pickerStyle(.segmented)
                .onChange(of: draft.guest) { _, newGuest in
                    if !newGuest.supportedBackends.contains(draft.backend) {
                        draft.backend = newGuest.preferredBackend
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

                if showsInstall {
                    installSection
                }

                DisclosureGroup("Advanced", isExpanded: $isAdvancedExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Backend", selection: $draft.backend) {
                            ForEach(draft.guest.supportedBackends, id: \.self) { backend in
                                Text(backend.displayName).tag(backend)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .pickerStyle(.segmented)
                        .foregroundStyle(.primary)

                        if showsQEMUNote {
                            Text("QEMU is kept for compatibility. Secant is recommended.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 6)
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
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: onCreate)
                    .disabled(!canCreate)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 360)
    }

    // MARK: - Install section

    @ViewBuilder
    private var installSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Install Windows automatically", isOn: $install.isEnabled)
                .foregroundStyle(.primary)

            if install.isEnabled {
                HStack {
                    Button("Choose ISO…", action: onChooseISO)
                        .disabled(isInspecting)
                    if isInspecting {
                        ProgressView()
                            .controlSize(.small)
                        Text("Reading ISO…")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(install.isoURL?.lastPathComponent ?? String(localized: "No ISO chosen"))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                if let installProblem {
                    Text(installProblem)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                if !install.images.isEmpty {
                    Picker("Edition", selection: Binding(
                        get: { install.options.imageIndex },
                        set: { install.chooseEdition(imageIndex: $0) }
                    )) {
                        ForEach(install.images, id: \.index) { image in
                            Text(image.displayName ?? image.name).tag(image.index)
                        }
                    }

                    Picker("Language", selection: Binding(
                        get: { install.options.uiLanguage },
                        set: { install.chooseLanguage($0) }
                    )) {
                        ForEach(install.languages, id: \.self) { language in
                            Text(language).tag(language)
                        }
                    }

                    Picker("Keyboard", selection: Binding(
                        get: { install.options.keyboard },
                        set: { install.chooseKeyboard($0) }
                    )) {
                        Text("Japanese (JIS)").tag(WindowsKeyboardLayout.japanese)
                        Text("US").tag(WindowsKeyboardLayout.us)
                    }

                    TextField("User name", text: $install.options.userName)
                        .textFieldStyle(.roundedBorder)

                    SecureField("Password", text: $install.options.password)
                        .textFieldStyle(.roundedBorder)

                    SecureField("Confirm password", text: $install.confirmPassword)
                        .textFieldStyle(.roundedBorder)

                    if !install.passwordsMatch {
                        Text("Passwords do not match")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }

                    TextField("Computer name", text: $install.options.computerName)
                        .textFieldStyle(.roundedBorder)

                    if !install.options.issues().isEmpty {
                        Text("Check the Windows settings.")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }

                    Text("The password is used only during installation and is not saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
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
    @Previewable @State var install = WindowsInstallForm()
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
    @Previewable @State var install = WindowsInstallForm()
    let issues: [VMDraftIssue] = [
        .emptyName,
        .cpuOutOfRange(1...8)
    ]
    CreateSheetContent(
        draft: $draft,
        issues: issues,
        install: $install,
        installProblem: nil,
        isInspecting: false,
        onChooseISO: {},
        onCreate: {},
        onCancel: {}
    )
    .frame(height: 420)
}
#endif
