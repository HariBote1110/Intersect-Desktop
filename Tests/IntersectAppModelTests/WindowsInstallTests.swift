import Foundation
import Testing
import IntersectCore
import IntersectRuntime
import IntersectUnattend
@testable import IntersectAppModel

// MARK: - Fakes and helpers

/// Records what the install code asks of its dependencies. Shared with the `@Sendable` closures.
private final class WindowsFakes: @unchecked Sendable {
    struct Build {
        let files: [String: Data]
        let copying: [String: URL]
        let volumeName: String
        let destination: URL
    }

    private let lock = NSLock()
    private var buildStorage: [Build] = []
    private var removedStorage: [URL] = []
    private var inspectedStorage: [URL] = []

    /// nil makes the GuestTools lookup fail.
    var guestTools: URL?
    var images: [WindowsImageInfo] = []

    var builds: [Build] {
        lock.lock()
        defer { lock.unlock() }
        return buildStorage
    }

    var removed: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return removedStorage
    }

    var inspected: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return inspectedStorage
    }

    func dependencies() -> WindowsInstallDependencies {
        WindowsInstallDependencies(
            guestTools: { [self] in
                guard let url = self.guestTools else { throw WindowsInstallError.guestToolsMissing }
                return url
            },
            buildAnswerMedia: { [self] files, copying, volumeName, destination in
                self.lock.lock()
                self.buildStorage.append(Build(files: files, copying: copying, volumeName: volumeName, destination: destination))
                self.lock.unlock()
                FileManager.default.createFile(atPath: destination.path, contents: Data())
            },
            removeAnswerMedia: { [self] url in
                self.lock.lock()
                self.removedStorage.append(url)
                self.lock.unlock()
                try? FileManager.default.removeItem(at: url)
            },
            inspectImage: { [self] iso in
                self.lock.lock()
                self.inspectedStorage.append(iso)
                let found = self.images
                self.lock.unlock()
                return found
            }
        )
    }
}

private func windowsTempRoot() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("WindowsInstallTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let windowsLimits = VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048)

private func windowsDraft(name: String = "Win", backend: VMBackend = .intersect) -> VMDraft {
    VMDraft(
        name: name,
        guest: .windowsARM,
        backend: backend,
        cpuCount: 4,
        memoryMiB: 4096,
        diskSizeGiB: 64,
        limits: windowsLimits
    )
}

private func windowsDefinition(name: String) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 4096,
        disks: [DiskDefinition(path: "disk.img", sizeGiB: 8)]
    )
}

private func windowsOptions(password: String = "") -> WindowsInstallOptions {
    WindowsInstallOptions(
        imageIndex: 3,
        uiLanguage: "ja-JP",
        inputLocale: "0411:00000411",
        keyboard: .japanese,
        timeZone: "Tokyo Standard Time",
        computerName: "INTERSECT-PC",
        userName: "yuki",
        password: password
    )
}

private func windowsFactory(_ recorder: SessionRecorder) -> VMSessionFactory {
    VMSessionFactory { request, _ in
        let session = FakeSession(name: request.name)
        recorder.record(session, request: request)
        return (session, recorder.warnings)
    }
}

private func windowsImage(index: Int, name: String, architecture: Int?, languages: [String] = [], defaultLanguage: String? = nil) -> WindowsImageInfo {
    WindowsImageInfo(
        index: index,
        name: name,
        displayName: name,
        architecture: architecture,
        languages: languages,
        defaultLanguage: defaultLanguage
    )
}

/// Polls `condition` for up to 5 seconds while letting detached work and main-actor hops run.
@MainActor
private func windowsWaitUntil(
    _ condition: @MainActor () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Bool {
    for _ in 0..<2500 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    if condition() { return true }
    Issue.record("the condition was still false after 5 seconds", sourceLocation: sourceLocation)
    return false
}

// MARK: - createAndInstall

@Suite("LibraryModel createAndInstall")
@MainActor
struct LibraryCreateAndInstallTests {

    @Test("builds the answer media from the generated files and GuestTools, then starts with both media")
    func buildsAndStarts() async throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        let recorder = SessionRecorder()
        let fakes = WindowsFakes()
        fakes.guestTools = URL(fileURLWithPath: "/opt/GuestTools")
        let model = LibraryModel(store: store, sessions: windowsFactory(recorder), windows: fakes.dependencies())
        let iso = URL(fileURLWithPath: "/Volumes/src/Win11.iso")
        let options = windowsOptions()

        let id = try model.createAndInstall(windowsDraft(), install: WindowsInstallChoice(isoURL: iso, options: options))

        #expect(id == "Win")
        #expect(fakes.builds.count == 1)
        let build = try #require(fakes.builds.first)
        #expect(Set(build.files.keys) == ["autounattend.xml", "setup/first-logon.cmd"])
        #expect(build.files["autounattend.xml"] == Data(UnattendGenerator.autounattendXML(options).utf8))
        #expect(build.files["setup/first-logon.cmd"] == Data(UnattendGenerator.firstLogonScript(options).utf8))
        #expect(build.copying == ["GuestTools": URL(fileURLWithPath: "/opt/GuestTools")])
        #expect(build.volumeName == "INTERSECT")
        #expect(build.destination.lastPathComponent == "answer.iso")
        #expect(build.destination.deletingLastPathComponent().lastPathComponent == "secant")

        #expect(await windowsWaitUntil { !recorder.requests.isEmpty })
        let request = try #require(recorder.requests.first)
        #expect(request.name == "Win")
        #expect(request.installMedia == [iso])
        #expect(request.answerMedia == build.destination)
    }

    @Test("invalid install options are refused and no VM is created")
    func invalidOptionsRefused() throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        let fakes = WindowsFakes()
        fakes.guestTools = URL(fileURLWithPath: "/opt/GuestTools")
        let model = LibraryModel(store: store, sessions: windowsFactory(SessionRecorder()), windows: fakes.dependencies())
        var options = windowsOptions()
        options.computerName = ""

        #expect(throws: WindowsInstallError.invalidOptions) {
            try model.createAndInstall(windowsDraft(), install: WindowsInstallChoice(isoURL: URL(fileURLWithPath: "/x.iso"), options: options))
        }
        #expect(model.items.isEmpty)
        #expect(try store.list().bundles.isEmpty)
        #expect(fakes.builds.isEmpty)
    }

    @Test("a missing GuestTools folder is refused before the VM is created")
    func missingGuestToolsRefused() throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        let fakes = WindowsFakes()
        let model = LibraryModel(store: store, sessions: windowsFactory(SessionRecorder()), windows: fakes.dependencies())

        #expect(throws: WindowsInstallError.guestToolsMissing) {
            try model.createAndInstall(windowsDraft(), install: WindowsInstallChoice(isoURL: URL(fileURLWithPath: "/x.iso"), options: windowsOptions()))
        }
        #expect(try store.list().bundles.isEmpty)
    }

    @Test("automatic install needs a Windows VM on the Secant Engine")
    func requiresSecantWindows() throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        let fakes = WindowsFakes()
        fakes.guestTools = URL(fileURLWithPath: "/opt/GuestTools")
        let model = LibraryModel(store: store, sessions: windowsFactory(SessionRecorder()), windows: fakes.dependencies())

        #expect(throws: WindowsInstallError.requiresSecantWindows) {
            try model.createAndInstall(windowsDraft(backend: .qemu), install: WindowsInstallChoice(isoURL: URL(fileURLWithPath: "/x.iso"), options: windowsOptions()))
        }
        #expect(try store.list().bundles.isEmpty)
    }

    @Test("the answer media is removed when the session reaches a terminal state")
    func removedOnTerminalState() async throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        let recorder = SessionRecorder()
        let fakes = WindowsFakes()
        fakes.guestTools = URL(fileURLWithPath: "/opt/GuestTools")
        let model = LibraryModel(store: store, sessions: windowsFactory(recorder), windows: fakes.dependencies())

        _ = try model.createAndInstall(windowsDraft(), install: WindowsInstallChoice(isoURL: URL(fileURLWithPath: "/x.iso"), options: windowsOptions()))
        let destination = try #require(fakes.builds.first?.destination)
        #expect(await windowsWaitUntil { recorder.latest?.startCount == 1 })
        #expect(FileManager.default.fileExists(atPath: destination.path))

        recorder.latest?.advance(to: .running)
        recorder.latest?.advance(to: .exited(0))

        #expect(await windowsWaitUntil { !FileManager.default.fileExists(atPath: destination.path) })
        #expect(fakes.removed == [destination])
    }

    @Test("refresh removes a stale answer.iso of a stopped VM")
    func refreshRemovesStaleAnswerMedia() throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(windowsDefinition(name: "stale"))
        let stale = try store.load(named: "stale").url.appendingPathComponent("secant/answer.iso")
        try FileManager.default.createDirectory(at: stale.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stale.path, contents: Data())
        let fakes = WindowsFakes()
        let model = LibraryModel(store: store, sessions: windowsFactory(SessionRecorder()), windows: fakes.dependencies())

        model.refresh()

        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test("refresh keeps the answer.iso of a running VM")
    func refreshKeepsRunningAnswerMedia() async throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VMStore(rootDirectory: root)
        _ = try store.create(windowsDefinition(name: "busy"))
        let recorder = SessionRecorder()
        let fakes = WindowsFakes()
        let model = LibraryModel(store: store, sessions: windowsFactory(recorder), windows: fakes.dependencies())
        model.refresh()
        model.start("busy", installMedia: [URL(fileURLWithPath: "/x.iso")])
        #expect(await windowsWaitUntil { recorder.latest?.startCount == 1 })
        recorder.latest?.advance(to: .running)
        #expect(await windowsWaitUntil { model.items.first?.state == .running })

        let answer = try store.load(named: "busy").url.appendingPathComponent("secant/answer.iso")
        try FileManager.default.createDirectory(at: answer.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: answer.path, contents: Data())

        model.refresh()

        #expect(FileManager.default.fileExists(atPath: answer.path))
        #expect(fakes.removed.isEmpty)
    }

    @Test("inspectWindowsMedia keeps only arm64 editions and editions without an architecture")
    func inspectFiltersArm64() async throws {
        let root = try windowsTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakes = WindowsFakes()
        fakes.images = [
            windowsImage(index: 1, name: "Home x64", architecture: 9),
            windowsImage(index: 2, name: "Pro arm64", architecture: 12),
            windowsImage(index: 3, name: "Unknown", architecture: nil),
            windowsImage(index: 4, name: "Old x86", architecture: 0),
        ]
        let model = LibraryModel(store: VMStore(rootDirectory: root), sessions: windowsFactory(SessionRecorder()), windows: fakes.dependencies())
        let iso = URL(fileURLWithPath: "/x.iso")

        let kept = try await model.inspectWindowsMedia(iso)

        #expect(kept.map(\.index) == [2, 3])
        #expect(fakes.inspected == [iso])
    }
}

// MARK: - Defaults

@Suite("WindowsInstallDefaults")
struct WindowsInstallDefaultsTests {

    private let images = [
        windowsImage(index: 1, name: "Windows 11 Home", architecture: 12, languages: ["en-US", "ja-JP"], defaultLanguage: "en-US"),
        windowsImage(index: 2, name: "Windows 11 Pro", architecture: 12, languages: ["en-US", "ja-JP"], defaultLanguage: "en-US"),
    ]

    @Test("a Japanese Mac gets ja-JP, the JIS keyboard, the Tokyo time zone and the selected edition")
    func japaneseMac() {
        let options = WindowsInstallDefaults.make(
            vmName: "Windows 11",
            images: images,
            selectedIndex: 1,
            preferredLanguage: "ja-JP",
            timeZoneIdentifier: "Asia/Tokyo",
            userName: "yuki"
        )

        #expect(options.imageIndex == 2)
        #expect(options.uiLanguage == "ja-JP")
        #expect(options.keyboard == .japanese)
        #expect(options.inputLocale == "0411:00000411")
        #expect(options.timeZone == "Tokyo Standard Time")
        #expect(options.userName == "yuki")
        #expect(options.computerName == "Windows11")
        #expect(options.password == "")
        #expect(options.issues().isEmpty)
    }

    @Test("an English Mac gets en-US and the US keyboard")
    func englishMac() {
        let options = WindowsInstallDefaults.make(
            vmName: "Windows 11",
            images: images,
            selectedIndex: 0,
            preferredLanguage: "en-US",
            timeZoneIdentifier: "America/Los_Angeles",
            userName: "yuki"
        )

        #expect(options.imageIndex == 1)
        #expect(options.uiLanguage == "en-US")
        #expect(options.keyboard == .us)
        #expect(options.inputLocale == "0409:00000409")
        #expect(options.timeZone == "Pacific Standard Time")
    }

    @Test("a preferred language the image lacks falls back to the image default")
    func fallsBackToImageDefault() {
        let options = WindowsInstallDefaults.make(
            vmName: "VM",
            images: [windowsImage(index: 1, name: "Pro", architecture: 12, languages: ["en-US", "fr-FR"], defaultLanguage: "fr-FR")],
            selectedIndex: 0,
            preferredLanguage: "ja-JP",
            timeZoneIdentifier: "Asia/Tokyo",
            userName: "yuki"
        )

        #expect(options.uiLanguage == "fr-FR")
        #expect(options.inputLocale == "040c:00000409")
        #expect(options.keyboard == .us)
    }

    @Test("without an image default the first language is used")
    func fallsBackToFirstLanguage() {
        let options = WindowsInstallDefaults.make(
            vmName: "VM",
            images: [windowsImage(index: 1, name: "Pro", architecture: 12, languages: ["de-DE", "en-US"])],
            selectedIndex: 0,
            preferredLanguage: "ja-JP",
            timeZoneIdentifier: "Asia/Tokyo",
            userName: "yuki"
        )

        #expect(options.uiLanguage == "de-DE")
    }

    @Test("the user name is cleaned to a valid Windows name of at most 20 characters")
    func userNameSanitised() {
        #expect(WindowsInstallDefaults.sanitisedUserName("  yuki@home. ") == "yukihome")
        #expect(WindowsInstallDefaults.sanitisedUserName(String(repeating: "a", count: 30)) == String(repeating: "a", count: 20))
        #expect(WindowsInstallDefaults.sanitisedUserName("@@@") == "User")
    }

    @Test("the computer name keeps letters, digits and hyphens, at most 15 characters")
    func computerNameSanitised() {
        #expect(WindowsInstallDefaults.computerName(fromVMName: "Intersect Mac 2026!") == "IntersectMac202")
        #expect(WindowsInstallDefaults.computerName(fromVMName: "my-vm") == "my-vm")
    }

    @Test("a VM name that leaves nothing usable gets the fallback computer name")
    func computerNameFallback() {
        #expect(WindowsInstallDefaults.computerName(fromVMName: "12345") == "INTERSECT-VM")
        #expect(WindowsInstallDefaults.computerName(fromVMName: "日本語") == "INTERSECT-VM")
        #expect(WindowsInstallDefaults.computerName(fromVMName: "") == "INTERSECT-VM")
    }
}

// MARK: - Form

@Suite("WindowsInstallForm")
struct WindowsInstallFormTests {

    private let images = [
        windowsImage(index: 1, name: "Home", architecture: 12, languages: ["en-US", "ja-JP"], defaultLanguage: "en-US"),
        windowsImage(index: 2, name: "Pro", architecture: 12, languages: ["en-US"], defaultLanguage: "en-US"),
    ]

    private func chosenForm() -> WindowsInstallForm {
        var form = WindowsInstallForm()
        form.chooseISO(
            URL(fileURLWithPath: "/x.iso"),
            images: images,
            vmName: "Windows 11",
            preferredLanguage: "ja-JP",
            timeZoneIdentifier: "Asia/Tokyo",
            userName: "yuki"
        )
        return form
    }

    @Test("nothing is ready until an ISO with images is chosen")
    func notReadyWithoutISO() {
        var form = WindowsInstallForm()
        #expect(!form.isReady)
        #expect(form.choice == nil)

        form.chooseISO(URL(fileURLWithPath: "/x.iso"), images: [], vmName: "VM", preferredLanguage: "en-US", timeZoneIdentifier: "UTC", userName: "yuki")
        #expect(form.isoURL == nil)
        #expect(!form.isReady)
    }

    @Test("choosing an ISO fills the defaults and makes the form ready")
    func readyAfterISO() {
        let form = chosenForm()
        #expect(form.isReady)
        #expect(form.options.imageIndex == 1)
        #expect(form.choice == WindowsInstallChoice(isoURL: URL(fileURLWithPath: "/x.iso"), options: form.options))
    }

    @Test("mismatched passwords block the form")
    func passwordMismatch() {
        var form = chosenForm()
        form.options.password = "secret"
        form.confirmPassword = "secrev"
        #expect(!form.passwordsMatch)
        #expect(!form.isReady)

        form.confirmPassword = "secret"
        #expect(form.passwordsMatch)
        #expect(form.isReady)
    }

    @Test("choosing an edition without the chosen language falls back to its default language")
    func chooseEdition() {
        var form = chosenForm()
        form.chooseLanguage("ja-JP")
        form.chooseEdition(imageIndex: 2)
        #expect(form.options.imageIndex == 2)
        #expect(form.options.uiLanguage == "en-US")
        #expect(form.options.inputLocale == "0409:00000411")
    }

    @Test("choosing the keyboard updates the input locale")
    func chooseKeyboard() {
        var form = chosenForm()
        form.chooseKeyboard(.japanese)
        #expect(form.options.inputLocale == "0411:00000411")
        form.chooseKeyboard(.us)
        #expect(form.options.inputLocale == "0411:00000409")
    }

    @Test("a disabled form produces no choice")
    func disabledHasNoChoice() {
        var form = chosenForm()
        form.isEnabled = false
        #expect(form.choice == nil)
    }
}
