// IntersectApp: library container wiring LibraryModel and SnapshotListModel to the views.

import SwiftUI
import IntersectAppModel
import IntersectCore
import IntersectRuntime
import AppKit

@MainActor
struct LibraryView: View {
    @State private var model = LibraryModel(store: previewStore, sessions: previewSessions)
    @State private var createSheetPresented = false
    @State private var deleteTarget: VMItem?
    @State private var snapshotCreateTarget: VMItem?
    @State private var restoreTarget: (snapshotID: String, name: String)?
    @State private var snapshotDeleteTarget: (snapshotID: String, name: String)?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationSplitView {
            SidebarContent(
                items: model.items,
                brokenBundles: model.brokenBundles,
                selection: $model.selection,
                onCreate: { createSheetPresented = true },
                onDelete: { deleteTarget = $0 },
                onDeleteBroken: { url in
                    deleteBrokenBundle(url)
                }
            )
            .frame(minWidth: 200)
        } detail: {
            if let selectedID = model.selection, let item = model.items.first(where: { $0.id == selectedID }) {
                detail(for: item)
            } else {
                EmptyLibraryContent(onCreate: { createSheetPresented = true })
            }
        }
        .sheet(isPresented: $createSheetPresented) {
            CreateSheetContainer(model: model, isPresented: $createSheetPresented)
        }
        .task {
            model.refresh()
        }
        .onChange(of: model.items) { _, newItems in
            if model.selection == nil, let first = newItems.first {
                model.selection = first.id
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                model.refresh()
            }
        }
        .onChange(of: createSheetPresented) { _, isPresented in
            if !isPresented {
                model.refresh()
            }
        }
        .alert("Error", isPresented: errorPresentation) {
            Button("OK", role: .cancel) { model.presentedError = nil }
        } message: {
            Text(model.presentedError ?? "")
        }
        .alert("Delete \"\(deleteTarget?.name ?? "")\"?", isPresented: deleteAlertPresentation) {
            Button("Cancel", role: .cancel) { deleteTarget = nil }
            Button("Move to Bin") {
                if let item = deleteTarget {
                    model.delete(item.id, permanently: false)
                }
                deleteTarget = nil
            }
            Button("Delete Permanently", role: .destructive) {
                if let item = deleteTarget {
                    model.delete(item.id, permanently: true)
                }
                deleteTarget = nil
            }
        } message: {
            Text("Move it to the Bin, or delete it permanently. Permanent deletion cannot be undone.")
        }
        .alert("\"\(model.blankDiskPrompt ?? "")\" has no operating system yet", isPresented: blankDiskPresentation) {
            Button("Choose ISO…") {
                let id = model.blankDiskPrompt
                model.blankDiskPrompt = nil
                if let id { selectISO(for: id) }
            }
            Button("Start Anyway") {
                let id = model.blankDiskPrompt
                model.blankDiskPrompt = nil
                if let id { model.start(id, allowBlankDisk: true) }
            }
            Button("Cancel", role: .cancel) { model.blankDiskPrompt = nil }
        } message: {
            Text("Its disk is empty, so there is nothing to start. Choose the installation ISO to install an operating system.")
        }
    }

    private var errorPresentation: Binding<Bool> {
        Binding(
            get: { model.presentedError != nil },
            set: { if !$0 { model.presentedError = nil } }
        )
    }

    private var blankDiskPresentation: Binding<Bool> {
        Binding(
            get: { model.blankDiskPrompt != nil },
            set: { if !$0 { model.blankDiskPrompt = nil } }
        )
    }

    private var deleteAlertPresentation: Binding<Bool> {
        Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )
    }

    private func detail(for item: VMItem) -> some View {
        DetailContainer(
            model: model,
            item: item,
            snapshotModel: snapshotModel(for: item),
            snapshotCreateTarget: $snapshotCreateTarget,
            restoreTarget: $restoreTarget,
            snapshotDeleteTarget: $snapshotDeleteTarget,
            onStart: { model.start(item.id) },
            onStartWithISO: { selectISO(for: item.id) },
            onRequestPowerOff: { model.requestPowerOff(item.id) },
            onForceStop: { model.forceStop(item.id) },
            onShowDisplay: { model.showDisplay(item.id) }
        )
    }

    private func snapshotModel(for item: VMItem) -> SnapshotListModel {
        // TODO: replace with a model lookup once LibraryModel exposes the selected bundle.
        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(item.name).intersectvm", isDirectory: true)
        return SnapshotListModel(bundle: VMBundle(url: bundleURL, definition: placeholderDefinition(for: item)))
    }

    private func placeholderDefinition(for item: VMItem) -> VMDefinition {
        VMDefinition(
            name: item.name,
            guest: item.guest,
            backend: item.backend,
            cpuCount: item.cpuCount,
            memoryMiB: item.memoryMiB,
            disks: [DiskDefinition(path: "disk.img", sizeGiB: item.diskSizeGiB)]
        )
    }

    private func selectISO(for id: VMItem.ID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!, .init(filenameExtension: "img")!]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            model.start(id, installMedia: [url])
        }
    }

    private func deleteBrokenBundle(_ url: URL) {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            model.presentedError = error.localizedDescription
        }
    }
}

// MARK: - Create sheet container

@MainActor
private struct CreateSheetContainer: View {
    let model: LibraryModel
    @Binding var isPresented: Bool
    @State private var draft = VMDraft.defaults(
        for: .windowsARM,
        limits: VMDraftLimits.host(),
        existingNames: []
    )
    @State private var install = WindowsInstallForm()
    @State private var isInspecting = false
    @State private var installProblem: String?

    var body: some View {
        CreateSheetContent(
            draft: $draft,
            issues: draft.issues(existingNames: Set(model.items.map(\.name))),
            install: $install,
            installProblem: installProblem,
            isInspecting: isInspecting,
            onChooseISO: selectWindowsISO,
            onCreate: create,
            onCancel: { isPresented = false }
        )
    }

    private func selectWindowsISO() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task { await inspectWindowsISO(url) }
        }
    }

    /// Reads the ISO's editions. The form changes only when the ISO has an ARM64 edition.
    private func inspectWindowsISO(_ url: URL) async {
        isInspecting = true
        installProblem = nil
        defer { isInspecting = false }
        do {
            let images = try await model.inspectWindowsMedia(url)
            guard !images.isEmpty else {
                installProblem = String(localized: "This ISO has no Windows installation image")
                return
            }
            install.chooseISO(url, images: images, vmName: draft.name)
        } catch WindowsMediaInspectorError.noInstallImage {
            installProblem = String(localized: "This ISO has no Windows installation image")
        } catch {
            installProblem = error.localizedDescription
        }
    }

    private func create() {
        do {
            let usesInstall = draft.guest == .windowsARM && draft.backend == .intersect && install.isEnabled
            if usesInstall {
                guard let choice = install.choice else { return }
                _ = try model.createAndInstall(draft, install: choice)
            } else {
                _ = try model.create(draft)
            }
            isPresented = false
        } catch {
            model.presentedError = error.localizedDescription
        }
    }
}

// MARK: - Detail container

@MainActor
private struct DetailContainer: View {
    @State private var snapshotModel: SnapshotListModel
    let model: LibraryModel
    let item: VMItem
    @Binding var snapshotCreateTarget: VMItem?
    @Binding var restoreTarget: (snapshotID: String, name: String)?
    @Binding var snapshotDeleteTarget: (snapshotID: String, name: String)?
    let onStart: () -> Void
    let onStartWithISO: () -> Void
    let onRequestPowerOff: () -> Void
    let onForceStop: () -> Void
    let onShowDisplay: () -> Void

    init(
        model: LibraryModel,
        item: VMItem,
        snapshotModel: SnapshotListModel,
        snapshotCreateTarget: Binding<VMItem?>,
        restoreTarget: Binding<(snapshotID: String, name: String)?>,
        snapshotDeleteTarget: Binding<(snapshotID: String, name: String)?>,
        onStart: @escaping () -> Void,
        onStartWithISO: @escaping () -> Void,
        onRequestPowerOff: @escaping () -> Void,
        onForceStop: @escaping () -> Void,
        onShowDisplay: @escaping () -> Void
    ) {
        self.model = model
        self.item = item
        self._snapshotModel = State(wrappedValue: snapshotModel)
        self._snapshotCreateTarget = snapshotCreateTarget
        self._restoreTarget = restoreTarget
        self._snapshotDeleteTarget = snapshotDeleteTarget
        self.onStart = onStart
        self.onStartWithISO = onStartWithISO
        self.onRequestPowerOff = onRequestPowerOff
        self.onForceStop = onForceStop
        self.onShowDisplay = onShowDisplay
    }

    var body: some View {
        DetailContent(
            item: item,
            snapshots: snapshotModel.snapshots,
            snapshotBusy: snapshotModel.isBusy,
            onStart: onStart,
            onStartWithISO: onStartWithISO,
            onRequestPowerOff: onRequestPowerOff,
            onForceStop: onForceStop,
            onShowDisplay: onShowDisplay,
            onCreateSnapshot: { snapshotCreateTarget = item },
            onRestoreSnapshot: { id in
                restoreTarget = (snapshotID: id, name: snapshotName(for: id) ?? id)
            },
            onDeleteSnapshot: { id in
                snapshotDeleteTarget = (snapshotID: id, name: snapshotName(for: id) ?? id)
            },
            onUpdateConfiguration: { cpuCount, memoryMiB, diskGiB, display, virtioGPU3D, retinaDisplay in
                model.updateConfiguration(
                    item.id,
                    cpuCount: cpuCount,
                    memoryMiB: memoryMiB,
                    diskGiB: diskGiB,
                    display: display,
                    virtioGPU3D: virtioGPU3D,
                    retinaDisplay: retinaDisplay
                )
            }
        )
        .alert("Create Snapshot", isPresented: createSnapshotPresentation) {
            TextField("Name", text: Binding(
                get: { snapshotCreateName },
                set: { snapshotCreateName = $0 }
            ))
            Button("Cancel", role: .cancel) {
                snapshotCreateTarget = nil
                snapshotCreateName = ""
            }
            Button("Create") {
                let name = snapshotCreateName
                snapshotCreateTarget = nil
                snapshotCreateName = ""
                createSnapshot(name: name)
            }
            .disabled(snapshotCreateName.isEmpty)
        } message: {
            Text("Enter a name for the snapshot.")
        }
        .alert("Restore Snapshot", isPresented: restorePresentation) {
            Button("Cancel", role: .cancel) { restoreTarget = nil }
            Button("Restore", role: .destructive) {
                if let target = restoreTarget {
                    restoreSnapshot(id: target.snapshotID)
                }
                restoreTarget = nil
            }
        } message: {
            if let target = restoreTarget {
                Text("Are you sure you want to restore \"\(target.name)\"?")
            }
        }
        .alert("Delete Snapshot", isPresented: deleteSnapshotPresentation) {
            Button("Cancel", role: .cancel) { snapshotDeleteTarget = nil }
            Button("Delete", role: .destructive) {
                if let target = snapshotDeleteTarget {
                    deleteSnapshot(id: target.snapshotID)
                }
                snapshotDeleteTarget = nil
            }
        } message: {
            if let target = snapshotDeleteTarget {
                Text("Are you sure you want to delete \"\(target.name)\"?")
            }
        }
        .task {
            await snapshotModel.refresh()
        }
        .onChange(of: item.name) { _, _ in
            Task { await snapshotModel.refresh() }
        }
    }

    @State private var snapshotCreateName: String = ""

    private var createSnapshotPresentation: Binding<Bool> {
        Binding(
            get: { snapshotCreateTarget != nil },
            set: { if !$0 { snapshotCreateTarget = nil; snapshotCreateName = "" } }
        )
    }

    private var restorePresentation: Binding<Bool> {
        Binding(
            get: { restoreTarget != nil },
            set: { if !$0 { restoreTarget = nil } }
        )
    }

    private var deleteSnapshotPresentation: Binding<Bool> {
        Binding(
            get: { snapshotDeleteTarget != nil },
            set: { if !$0 { snapshotDeleteTarget = nil } }
        )
    }

    private func snapshotName(for id: String) -> String? {
        snapshotModel.snapshots.first(where: { $0.id == id })?.name
    }

    private func createSnapshot(name: String) {
        Task {
            do {
                try await snapshotModel.create(name: name)
            } catch {
                model.presentedError = error.localizedDescription
            }
        }
    }

    private func restoreSnapshot(id: String) {
        Task {
            do {
                try await snapshotModel.restore(id: id)
            } catch {
                model.presentedError = error.localizedDescription
            }
        }
    }

    private func deleteSnapshot(id: String) {
        Task {
            do {
                try await snapshotModel.delete(id: id)
            } catch {
                model.presentedError = error.localizedDescription
            }
        }
    }
}

// MARK: - Live environment wiring

extension LibraryView {
    init(model: LibraryModel) {
        _model = State(wrappedValue: model)
    }

    init(store: VMStore, sessions: VMSessionFactory) {
        _model = State(wrappedValue: LibraryModel(store: store, sessions: sessions))
    }
}

// MARK: - Fakes for previews

@MainActor
private let previewStore: VMStore = VMStore(rootDirectory: FileManager.default.temporaryDirectory)
@MainActor
private let previewSessions: VMSessionFactory = VMSessionFactory { _, _ in
    fatalError("Preview session factory is not usable")
}
