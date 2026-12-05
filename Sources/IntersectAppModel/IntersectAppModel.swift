// IntersectAppModel: observable state for the app, free of SwiftUI and AppKit.
// The public surface below is fixed by progress/gui-app.md.
import Foundation
import Observation
import IntersectCore
import IntersectRuntime
import IntersectUnattend

/// One row of the VM list.
public struct VMItem: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int
    public var state: VMSessionState
    public var canStart: Bool
    /// The stored display size, or nil when the backend default applies.
    public var display: DisplayDefinition?
    /// Whether the stored Secant configuration runs the virtio-gpu device in 3D.
    public var virtioGPU3D: Bool
    /// Whether Retina (HiDPI) scaling is enabled for a Secant VM.
    public var retinaDisplay: Bool

    public init(name: String, guest: GuestOS, backend: VMBackend, cpuCount: Int, memoryMiB: Int,
                diskSizeGiB: Int, state: VMSessionState, canStart: Bool, display: DisplayDefinition? = nil,
                virtioGPU3D: Bool = false, retinaDisplay: Bool = true) {
        self.name = name
        self.guest = guest
        self.backend = backend
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.diskSizeGiB = diskSizeGiB
        self.state = state
        self.canStart = canStart
        self.display = display
        self.virtioGPU3D = virtioGPU3D
        self.retinaDisplay = retinaDisplay
    }
}

/// Why a configuration change is refused before anything is written.
private enum ConfigurationRefusal: Error {
    case multipleDisks

    var message: String {
        switch self {
        case .multipleDisks:
            return String(localized: "Only a VM with one disk can change its disk size.")
        }
    }
}

/// How sessions are made (faked in tests).
public struct VMSessionFactory: Sendable {
    public var make: @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String])

    public init(make: @escaping @Sendable (VMLaunchRequest, VMStore) throws -> (session: VMSession, warnings: [String])) {
        self.make = make
    }

    /// `secantDisplay` supplies the display for a Secant VM's bundle, or nil for none.
    public static func live(
        environment: VMLaunchEnvironment,
        secantDisplay: @escaping @Sendable (VMBundle) -> (any SecantSessionDisplay)? = { _ in nil }
    ) -> VMSessionFactory {
        VMSessionFactory { request, store in
            let preparation = try VMLauncher.prepare(request, store: store, environment: environment)
            switch preparation.plan {
            case .qemu:
                return (QEMUVMSession(preparation: preparation), preparation.warnings)
            case .secant(let plan):
                let session = SecantVMSession(
                    bundle: preparation.bundle,
                    plan: plan,
                    display: secantDisplay(preparation.bundle)
                )
                return (session, preparation.warnings)
            }
        }
    }
}

/// How the second and later Secant VMs are made: each runs in a helper process (I4).
public struct SecantHelperSessionFactory: Sendable {
    /// `request` names the VM and its install media, `root` is the store it lives in.
    /// The session is not started.
    public var make: @Sendable (_ request: VMLaunchRequest, _ root: URL) -> any SecantHelperSession

    public init(make: @escaping @Sendable (_ request: VMLaunchRequest, _ root: URL) -> any SecantHelperSession) {
        self.make = make
    }

    /// Helpers are this app's own executable started with `--secant-helper`.
    public static func live(executable: URL) -> SecantHelperSessionFactory {
        SecantHelperSessionFactory { request, root in
            HelperVMSession(
                name: request.name,
                executable: executable,
                arguments: SecantHelperArguments(
                    rootPath: root.path,
                    name: request.name,
                    installMedia: request.installMedia.map(\.path),
                    answerMedia: request.answerMedia?.path
                ).commandLineArguments,
                launcher: FoundationSecantHelperProcessLauncher()
            )
        }
    }
}

extension VMBackend {
    /// The name shown on screen.
    public var displayName: String {
        switch self {
        case .qemu: return "QEMU"
        case .vz: return "Apple Virtualization"
        case .intersect: return "Secant Engine"
        }
    }
}

@MainActor @Observable
public final class LibraryModel {
    public init(
        store: VMStore,
        sessions: VMSessionFactory,
        helperSessions: SecantHelperSessionFactory? = nil,
        windows: WindowsInstallDependencies = .live()
    ) {
        self.store = store
        self.sessions = sessions
        self.helperSessions = helperSessions
        self.windows = windows
    }

    public private(set) var items: [VMItem] = []
    public private(set) var brokenBundles: [URL] = []
    public var selection: VMItem.ID?
    public var presentedError: String?
    /// Set when a start is held back because the VM's disk is blank and no install media was
    /// given. The app asks the user, then starts again with `allowBlankDisk` or with media.
    public var blankDiskPrompt: VMItem.ID?
    public private(set) var lastWarnings: [String] = []
    /// Shows or reopens the display window of a running VM. Set by the app, which owns the windows.
    public var displayPresenter: (@MainActor (VMItem.ID) -> Void)?

    private let store: VMStore
    private let sessions: VMSessionFactory
    private let helperSessions: SecantHelperSessionFactory?
    private let windows: WindowsInstallDependencies

    /// Sessions that are alive (created and not yet released), by VM name.
    private var liveSessions: [VMItem.ID: any VMSession] = [:]
    /// The answer media of the VMs started by `createAndInstall`. Each is removed when its session ends.
    private var answerMediaByVM: [VMItem.ID: URL] = [:]

    // MARK: - Listing

    public func refresh() {
        do {
            let listing = try store.list()
            brokenBundles = listing.brokenBundleURLs
            items = listing.bundles
                .map { item(for: $0) }
                .sorted { $0.name < $1.name }
            removeStaleAnswerMedia(in: listing.bundles)
        } catch {
            items = []
            brokenBundles = []
            presentedError = VMLaunchMessages.describe(error, name: "")
        }
    }

    public func create(_ draft: VMDraft) throws -> VMItem.ID {
        let bundle = try store.create(draft.makeDefinition())
        refresh()
        selection = bundle.definition.name
        return bundle.definition.name
    }

    /// Creates a Windows VM and starts its unattended install from `install.isoURL`. The answer
    /// media is built first; the VM is created only when every input is ready.
    @discardableResult
    public func createAndInstall(_ draft: VMDraft, install: WindowsInstallChoice) throws -> VMItem.ID {
        guard draft.guest == .windowsARM, draft.backend == .intersect else {
            throw WindowsInstallError.requiresSecantWindows
        }
        guard install.options.issues().isEmpty else {
            throw WindowsInstallError.invalidOptions
        }
        let guestTools = try windows.guestTools()

        let id = try create(draft)
        let bundleURL = try store.load(named: id).url
        let secantDirectory = bundleURL.appendingPathComponent("secant", isDirectory: true)
        let answer = Self.answerMediaURL(inBundle: bundleURL)
        do {
            try FileManager.default.createDirectory(at: secantDirectory, withIntermediateDirectories: true)
            try windows.buildAnswerMedia(
                [
                    "autounattend.xml": Data(UnattendGenerator.autounattendXML(install.options).utf8),
                    "setup/first-logon.cmd": Data(UnattendGenerator.firstLogonScript(install.options).utf8),
                ],
                ["GuestTools": guestTools],
                "INTERSECT",
                answer
            )
        } catch {
            // Nothing has started, so the VM made a moment ago is removed again.
            try? store.delete(named: id, mode: .permanent)
            refresh()
            throw error
        }

        answerMediaByVM[id] = answer
        start(id, installMedia: [install.isoURL], answerMedia: answer)
        return id
    }

    /// The editions of a Windows ISO that can be installed on arm64, read off the main actor.
    public func inspectWindowsMedia(_ iso: URL) async throws -> [WindowsImageInfo] {
        let inspect = windows.inspectImage
        let images = try await Task.detached { try inspect(iso) }.value
        return images.filter { $0.architecture == 12 || $0.architecture == nil }
    }

    public func delete(_ id: VMItem.ID, permanently: Bool) {
        if let session = liveSessions[id], !Self.isQuiescent(session.state) {
            presentedError = String(localized: "'\(id)' is already running.")
            return
        }

        let mode: VMDeletionMode = permanently ? .permanent : .moveToTrash
        do {
            try store.delete(named: id, mode: mode)
        } catch {
            // A broken bundle is not loadable by name, so it is removed by its URL. Only a
            // bundle whose resolved parent is the store root itself is touched; a bundle that
            // resolves elsewhere (e.g. through a symlink) is left alone.
            guard let broken = brokenBundles.first(where: {
                $0.deletingPathExtension().lastPathComponent == id
            }) else {
                presentedError = VMLaunchMessages.describe(error, name: id)
                return
            }
            let target = broken.standardizedFileURL.resolvingSymlinksInPath()
            let root = store.rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
            guard target.deletingLastPathComponent() == root else {
                presentedError = String(
                    localized: "'\(id)' is not inside the VM store and was not deleted."
                )
                return
            }
            do {
                switch mode {
                case .moveToTrash:
                    try FileManager.default.trashItem(at: target, resultingItemURL: nil)
                case .permanent:
                    try FileManager.default.removeItem(at: target)
                }
            } catch {
                presentedError = VMLaunchMessages.describe(error, name: id)
                return
            }
        }

        liveSessions[id] = nil
        if selection == id { selection = nil }
        refresh()
    }

    // MARK: - Configuration

    /// Saves a stopped VM's CPU count, memory, disk size and display size, then refreshes the list.
    ///
    /// CPU and memory must lie in `limits`. The disk may grow up to `limits.diskGiB`'s upper
    /// bound and never shrink. `display` and `virtioGPU3D` are written only when given. Returns false, with
    /// `presentedError` set, when the change is refused; nothing is written then.
    @discardableResult
    public func updateConfiguration(
        _ id: VMItem.ID,
        cpuCount: Int,
        memoryMiB: Int,
        diskGiB: Int,
        display: (width: Int, height: Int)?,
        virtioGPU3D: Bool? = nil,
        retinaDisplay: Bool? = nil,
        limits: VMDraftLimits = .host()
    ) -> Bool {
        guard let item = items.first(where: { $0.name == id }) else { return false }

        guard Self.isQuiescent(item.state) else {
            presentedError = String(localized: "Stop '\(id)' before changing its configuration.")
            return false
        }
        guard limits.cpu.contains(cpuCount) else {
            presentedError = String(
                localized: "CPU must be between \(limits.cpu.lowerBound) and \(limits.cpu.upperBound)."
            )
            return false
        }
        guard limits.memoryMiB.contains(memoryMiB) else {
            presentedError = String(
                localized: "Memory must be between \(limits.memoryMiB.lowerBound / 1024) and \(limits.memoryMiB.upperBound / 1024) GiB."
            )
            return false
        }
        guard (item.diskSizeGiB...max(item.diskSizeGiB, limits.diskGiB.upperBound)).contains(diskGiB) else {
            presentedError = String(
                localized: "Disk size must be between \(item.diskSizeGiB) and \(limits.diskGiB.upperBound) GiB."
            )
            return false
        }

        do {
            try store.update(named: id) { definition in
                guard definition.disks.count == 1 else {
                    throw ConfigurationRefusal.multipleDisks
                }
                definition.cpuCount = cpuCount
                definition.memoryMiB = memoryMiB
                definition.disks[0].sizeGiB = diskGiB
                if let display {
                    definition.display = DisplayDefinition(width: display.width, height: display.height)
                }
                if let virtioGPU3D {
                    definition.virtioGPU3D = virtioGPU3D
                }
                if let retinaDisplay {
                    definition.retinaDisplay = retinaDisplay
                }
            }
        } catch let refusal as ConfigurationRefusal {
            presentedError = refusal.message
            return false
        } catch {
            presentedError = VMLaunchMessages.describe(error, name: id)
            return false
        }

        refresh()
        return true
    }

    // MARK: - Starting and stopping

    /// True when the VM's first disk has no boot signature or GPT header. An unreadable bundle
    /// is not blank here: the start proceeds and reports its own error.
    private func hasBlankFirstDisk(_ id: VMItem.ID) -> Bool {
        guard let bundle = try? store.load(named: id),
              let disk = bundle.definition.disks.first else { return false }
        return DiskContents.looksBlank(at: bundle.diskURL(for: disk))
    }

    /// Starts a VM. With no install media and a blank first disk, nothing starts: `blankDiskPrompt`
    /// is set so the app can ask first. `allowBlankDisk` skips that check.
    public func start(_ id: VMItem.ID, installMedia: [URL] = [], answerMedia: URL? = nil, allowBlankDisk: Bool = false) {
        guard let item = items.first(where: { $0.name == id }) else { return }

        guard item.canStart else {
            presentedError = item.backend == .qemu || item.backend == .intersect
                ? String(localized: "'\(id)' is already running.")
                : String(localized: "\(item.backend.displayName) is not available yet.")
            return
        }

        if installMedia.isEmpty, !allowBlankDisk, hasBlankFirstDisk(id) {
            blankDiskPrompt = id
            return
        }

        // Hypervisor.framework allows one VM per process: the first Secant VM runs in this
        // process, and any other runs in a helper process (I4).
        let usesHelper = item.backend == .intersect && hasInProcessSecantSession(except: id)
        var request = VMLaunchRequest(name: id, installMedia: installMedia, answerMedia: answerMedia)
        if item.backend == .intersect {
            request.clipboard = true
        }
        // A Secant VM whose definition turns 3D on needs the virtio-gpu display; others keep the default.
        if item.virtioGPU3D {
            request.graphics = .virtioGPU
        }
        let session: any VMSession
        do {
            if usesHelper {
                guard let helperSessions else {
                    presentedError = String(localized: "The Secant helper process is not available.")
                    releaseAnswerMedia(for: id)
                    return
                }
                session = helperSessions.make(request, store.rootDirectory)
                lastWarnings = []
            } else {
                let made = try sessions.make(request, store)
                session = made.session
                lastWarnings = made.warnings
            }
        } catch {
            presentedError = VMLaunchMessages.describe(error, name: id)
            releaseAnswerMedia(for: id)
            return
        }

        liveSessions[id] = session
        update(id, state: .starting)

        let notifier: @Sendable (VMSessionState) -> Void = { [weak self] state in
            Task { @MainActor in
                self?.apply(state, for: id, from: session)
            }
        }
        let onFailure: @Sendable (any Error) -> Void = { [weak self] error in
            Task { @MainActor in
                self?.applyStartFailure(error, for: id, from: session)
            }
        }

        Task.detached {
            do {
                try session.start(onStateChange: notifier)
            } catch {
                onFailure(error)
            }
        }
    }

    /// Asks the app to show the display of a running VM.
    public func showDisplay(_ id: VMItem.ID) {
        if let helper = liveSessions[id] as? any SecantHelperSession {
            helper.showDisplay()
        } else {
            displayPresenter?(id)
        }
    }

    public func requestPowerOff(_ id: VMItem.ID) {
        guard let session = liveSessions[id] else { return }
        do {
            try session.requestPowerOff()
        } catch {
            presentedError = VMLaunchMessages.describe(error, name: id)
        }
    }

    public func forceStop(_ id: VMItem.ID) {
        liveSessions[id]?.stop()
    }

    public var hasRunningVMs: Bool {
        liveSessions.values.contains { !Self.isQuiescent($0.state) }
    }

    public func requestPowerOffAll() {
        for session in liveSessions.values {
            try? session.requestPowerOff()
        }
    }

    // MARK: - Session updates

    /// Applies a state that arrived on any thread. Only the current session counts.
    private func apply(_ state: VMSessionState, for id: VMItem.ID, from session: any VMSession) {
        guard let current = liveSessions[id], current === session else { return }
        update(id, state: state)

        guard Self.isQuiescent(state) else { return }
        releaseAnswerMedia(for: id)
        if case .failed(let message) = state {
            presentedError = message
        }
        // The session is released so the next start makes a fresh one.
        liveSessions[id] = nil
    }

    /// A throwing `start` has already reported `.failed`; make sure one is shown either way.
    private func applyStartFailure(_ error: any Error, for id: VMItem.ID, from session: any VMSession) {
        guard let current = liveSessions[id], current === session else { return }
        if case .failed = session.state {
            apply(session.state, for: id, from: session)
        } else {
            apply(.failed(VMLaunchMessages.describe(error, name: id)), for: id, from: session)
        }
    }

    /// Deletes the answer media that `createAndInstall` made for `id`, if any.
    private func releaseAnswerMedia(for id: VMItem.ID) {
        guard let url = answerMediaByVM.removeValue(forKey: id) else { return }
        windows.removeAnswerMedia(url)
    }

    /// Deletes an answer.iso left behind by a crash, for VMs that are not running.
    private func removeStaleAnswerMedia(in bundles: [VMBundle]) {
        for bundle in bundles {
            let state = liveSessions[bundle.definition.name]?.state ?? .stopped
            guard Self.isQuiescent(state) else { continue }
            let answer = Self.answerMediaURL(inBundle: bundle.url)
            if FileManager.default.fileExists(atPath: answer.path) {
                windows.removeAnswerMedia(answer)
            }
        }
    }

    private static func answerMediaURL(inBundle bundleURL: URL) -> URL {
        bundleURL
            .appendingPathComponent("secant", isDirectory: true)
            .appendingPathComponent("answer.iso")
    }

    /// True when a Secant VM other than `id` runs in this process. Helper sessions do not count.
    /// The list's states are used, not the sessions': they change at once in `start`, while
    /// a session's own state changes only once its start has run.
    private func hasInProcessSecantSession(except id: VMItem.ID) -> Bool {
        items.contains { item in
            guard item.name != id, item.backend == .intersect, !Self.isQuiescent(item.state) else { return false }
            guard let session = liveSessions[item.name] else { return false }
            return !(session is any SecantHelperSession)
        }
    }

    private func update(_ id: VMItem.ID, state: VMSessionState) {
        guard let index = items.firstIndex(where: { $0.name == id }) else { return }
        items[index].state = state
        items[index].canStart = Self.canStart(backend: items[index].backend, state: state)
    }

    private func item(for bundle: VMBundle) -> VMItem {
        let definition = bundle.definition
        let state = liveSessions[definition.name]?.state ?? .stopped
        return VMItem(
            name: definition.name,
            guest: definition.guest,
            backend: definition.backend,
            cpuCount: definition.cpuCount,
            memoryMiB: definition.memoryMiB,
            diskSizeGiB: definition.disks.reduce(0) { $0 + $1.sizeGiB },
            state: state,
            canStart: Self.canStart(backend: definition.backend, state: state),
            display: definition.display,
            virtioGPU3D: definition.virtioGPU3D ?? false,
            retinaDisplay: definition.retinaDisplay ?? true
        )
    }

    private static func canStart(backend: VMBackend, state: VMSessionState) -> Bool {
        guard backend == .qemu || backend == .intersect else { return false }
        switch state {
        case .stopped, .exited, .failed: return true
        case .starting, .running, .paused, .stopping: return false
        }
    }

    /// States in which no session is running any more.
    private static func isQuiescent(_ state: VMSessionState) -> Bool {
        switch state {
        case .stopped, .exited, .failed: return true
        case .starting, .running, .paused, .stopping: return false
        }
    }
}

/// Ranges decided by the host. Tests build the values directly.
public struct VMDraftLimits: Equatable, Sendable {
    public var cpu: ClosedRange<Int>
    public var memoryMiB: ClosedRange<Int>
    public var diskGiB: ClosedRange<Int>

    public init(cpu: ClosedRange<Int>, memoryMiB: ClosedRange<Int>, diskGiB: ClosedRange<Int>) {
        self.cpu = cpu
        self.memoryMiB = memoryMiB
        self.diskGiB = diskGiB
    }

    public static func host() -> VMDraftLimits {
        let info = ProcessInfo.processInfo
        return limits(processorCount: info.processorCount, physicalMemoryBytes: info.physicalMemory)
    }

    /// The ranges for a machine with `processorCount` cores and `physicalMemoryBytes` of RAM.
    static func limits(processorCount: Int, physicalMemoryBytes: UInt64) -> VMDraftLimits {
        let cpuCount = max(1, processorCount)

        // Three quarters of physical memory, in MiB, rounded down to whole GiB.
        let physicalMiB = Int(physicalMemoryBytes / (1024 * 1024))
        let memoryCeiling = max(1024, physicalMiB * 3 / 4 / 1024 * 1024)

        return VMDraftLimits(
            cpu: 1...cpuCount,
            memoryMiB: 1024...memoryCeiling,
            diskGiB: 16...2048
        )
    }
}

/// The input of the create sheet.
public struct VMDraft: Equatable, Sendable {
    /// The relative disk path a draft creates its single disk at.
    private static let diskPath = "disk.img"

    public var name: String
    public var guest: GuestOS
    public var backend: VMBackend
    public var cpuCount: Int
    public var memoryMiB: Int
    public var diskSizeGiB: Int
    public var limits: VMDraftLimits

    public init(name: String, guest: GuestOS, backend: VMBackend, cpuCount: Int, memoryMiB: Int,
                diskSizeGiB: Int, limits: VMDraftLimits) {
        self.name = name
        self.guest = guest
        self.backend = backend
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        self.diskSizeGiB = diskSizeGiB
        self.limits = limits
    }

    public static func defaults(for guest: GuestOS, limits: VMDraftLimits, existingNames: Set<String>) -> VMDraft {
        let baseName: String
        let preferredCPU: Int
        let preferredMemoryMiB: Int
        let preferredDiskGiB: Int

        switch guest {
        case .windowsARM:
            baseName = "Windows 11"
            preferredCPU = 4
            preferredMemoryMiB = 4096
            preferredDiskGiB = 64
        case .linuxARM:
            baseName = "Linux"
            preferredCPU = 2
            preferredMemoryMiB = 2048
            preferredDiskGiB = 32
        }

        return VMDraft(
            name: untakenName(basedOn: baseName, existingNames: existingNames),
            guest: guest,
            backend: guest.preferredBackend,
            cpuCount: limits.cpu.clamping(preferredCPU),
            memoryMiB: limits.memoryMiB.clamping(preferredMemoryMiB),
            diskSizeGiB: limits.diskGiB.clamping(preferredDiskGiB),
            limits: limits
        )
    }

    public func issues(existingNames: Set<String>) -> [VMDraftIssue] {
        var issues: [VMDraftIssue] = []

        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.emptyName)
        } else if !Self.isValidName(name) {
            issues.append(.invalidName(name))
        }

        if existingNames.contains(name) {
            issues.append(.duplicateName)
        }

        if !limits.cpu.contains(cpuCount) {
            issues.append(.cpuOutOfRange(limits.cpu))
        }
        if !limits.memoryMiB.contains(memoryMiB) {
            issues.append(.memoryOutOfRange(limits.memoryMiB))
        }
        if !limits.diskGiB.contains(diskSizeGiB) {
            issues.append(.diskOutOfRange(limits.diskGiB))
        }

        if !guest.supportedBackends.contains(backend) {
            issues.append(.backendNotAllowed(backend, guest))
        }

        return issues
    }

    public func makeDefinition() throws -> VMDefinition {
        let definition = VMDefinition(
            name: name,
            guest: guest,
            backend: backend,
            cpuCount: cpuCount,
            memoryMiB: memoryMiB,
            disks: [DiskDefinition(path: Self.diskPath, sizeGiB: diskSizeGiB)]
        )
        try definition.validate()
        return definition
    }

    /// `"Windows 11"`, then `"Windows 11 2"` … `"Windows 11 99"`.
    private static func untakenName(basedOn base: String, existingNames: Set<String>) -> String {
        guard existingNames.contains(base) else { return base }
        for number in 2...99 {
            let candidate = "\(base) \(number)"
            if !existingNames.contains(candidate) { return candidate }
        }
        return base
    }

    /// The bundle-name rules the store applies (`VMStore.isValidBundleName`), mirrored so
    /// the sheet can explain a name before anything is written.
    private static func isValidName(_ name: String) -> Bool {
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard !name.contains("/"), !name.contains(":") else { return false }
        guard !name.hasPrefix(".") else { return false }
        // 200 is `VMStore.maximumNameByteCount`, which is private; the store applies the
        // same limit in `isValidBundleName`.
        guard name.utf8.count <= 200 else { return false }
        return !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

public enum VMDraftIssue: Equatable, Sendable {
    case emptyName, invalidName(String), duplicateName
    case cpuOutOfRange(ClosedRange<Int>), memoryOutOfRange(ClosedRange<Int>), diskOutOfRange(ClosedRange<Int>)
    case backendNotAllowed(VMBackend, GuestOS)
}

/// Snapshots (only while the VM is stopped).
@MainActor @Observable
public final class SnapshotListModel {
    public init(bundle: VMBundle) {
        self.bundle = bundle
    }

    public private(set) var snapshots: [VMSnapshot] = []
    public private(set) var isBusy: Bool = false

    private let bundle: VMBundle

    public func refresh() async {
        isBusy = true
        defer { isBusy = false }
        do {
            snapshots = Self.newestFirst(try await Self.list(in: bundle))
        } catch {
            // Listing a bundle that cannot be read keeps the last known list.
        }
    }

    public func create(name: String) async throws {
        isBusy = true
        defer { isBusy = false }
        let bundle = self.bundle
        snapshots = Self.newestFirst(try await Task.detached {
            let manager = VMSnapshotManager(bundle: bundle)
            _ = try manager.create(name: name)
            return try manager.list()
        }.value)
    }

    public func restore(id: String) async throws {
        isBusy = true
        defer { isBusy = false }
        let bundle = self.bundle
        snapshots = Self.newestFirst(try await Task.detached {
            let manager = VMSnapshotManager(bundle: bundle)
            try manager.restore(id: id)
            return try manager.list()
        }.value)
    }

    public func delete(id: String) async throws {
        isBusy = true
        defer { isBusy = false }
        let bundle = self.bundle
        snapshots = Self.newestFirst(try await Task.detached {
            let manager = VMSnapshotManager(bundle: bundle)
            try manager.delete(id: id)
            return try manager.list()
        }.value)
    }

    private static func list(in bundle: VMBundle) async throws -> [VMSnapshot] {
        try await Task.detached {
            try VMSnapshotManager(bundle: bundle).list()
        }.value
    }

    private static func newestFirst(_ snapshots: [VMSnapshot]) -> [VMSnapshot] {
        snapshots.sorted { lhs, rhs in
            lhs.createdAt == rhs.createdAt ? lhs.id > rhs.id : lhs.createdAt > rhs.createdAt
        }
    }
}

private extension ClosedRange where Bound == Int {
    /// The value brought inside the range.
    func clamping(_ value: Int) -> Int {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
