import SwiftUI
import IntersectAppModel

// The Settings window (Cmd-comma). Its only tab is Licences, which lists the third-party components
// packaged with the app and shows each one's licence text.

/// The contents of the Settings window.
struct IntersectSettingsView: View {
    var body: some View {
        TabView {
            LicenceSettingsView()
                .tabItem { Label("Licences", systemImage: "doc.text") }
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 440, idealHeight: 520)
    }
}

/// Loads the bundled manifest, then shows a searchable list of components and the selected one's details.
struct LicenceSettingsView: View {
    @State private var loaded: Result<LicenceCatalogue, LicenceCatalogueError>?
    @State private var selection: String?
    @State private var query = ""

    var body: some View {
        Group {
            switch loaded {
            case nil:
                ProgressView("Loading…")
            case .failure(let error):
                Text(Self.message(for: error))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
            case .success(let catalogue):
                browser(catalogue)
            }
        }
        .task { load() }
    }

    // MARK: - Browser

    private func browser(_ catalogue: LicenceCatalogue) -> some View {
        let shown = catalogue.components(matching: query)
        return NavigationSplitView {
            List(shown, selection: $selection) { component in
                VStack(alignment: .leading, spacing: 2) {
                    Text(component.name)
                    Text("\(component.version) · \(component.licence)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .tag(component.id)
            }
            .searchable(text: $query, prompt: Text("Search licences"))
            .overlay {
                if shown.isEmpty {
                    Text("No matching licences")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let component = catalogue.components.first(where: { $0.id == selection }) {
                LicenceDetailView(catalogue: catalogue, component: component)
            } else {
                Text("Select a component to see its licence.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Loading

    private func load() {
        guard loaded == nil else { return }
        guard let folder = Bundle.main.url(forResource: "Licenses", withExtension: nil) else {
            loaded = .failure(.manifestMissing(Bundle.main.bundleURL))
            return
        }
        do {
            let catalogue = try LicenceCatalogue.load(from: folder)
            selection = catalogue.components.first?.id
            loaded = .success(catalogue)
        } catch let error as LicenceCatalogueError {
            loaded = .failure(error)
        } catch {
            loaded = .failure(.manifestUnreadable(error.localizedDescription))
        }
    }

    /// The message for a load problem. The details go to the developer, not the user.
    static func message(for error: LicenceCatalogueError) -> String {
        switch error {
        case .manifestMissing:
            String(localized: "The licence list is missing from the app.")
        case .textMissing, .textUnreadable:
            String(localized: "The licence text is missing from the app.")
        default:
            String(localized: "The licence list could not be read. Reinstall Intersect.")
        }
    }
}

/// The details of one component: its facts, any required notice and source offer, then its licence text.
struct LicenceDetailView: View {
    let catalogue: LicenceCatalogue
    let component: LicenceComponent

    @State private var licenceText: Result<String, LicenceCatalogueError>?

    private var language: LicenceLanguage { LicenceLanguage.system }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(component.name)
                    .font(.title2.bold())
                    .textSelection(.enabled)
                LabeledContent("Version", value: component.version)
                LabeledContent("Licence", value: component.licence)
                if let usage = component.usage(in: language) {
                    LabeledContent("Usage", value: usage)
                }
                if let homepage = component.homepage {
                    LabeledContent("Homepage") {
                        Link(destination: homepage) {
                            Text(homepage.absoluteString)
                        }
                    }
                }
            }
            if let notice = component.notice(in: language) {
                NoteBox(title: "Notice", text: notice)
            }
            if let offer = component.sourceOffer(in: language) {
                NoteBox(title: "Source code", text: offer)
            }
            Text("Licence text")
                .font(.headline)
            licenceTextView
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: component.id) { loadText() }
    }

    @ViewBuilder private var licenceTextView: some View {
        switch licenceText {
        case nil:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failure(let error):
            Text(LicenceSettingsView.message(for: error))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .success(let text):
            LicenceTextView(text: text)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func loadText() {
        do {
            licenceText = .success(try catalogue.text(for: component))
        } catch let error as LicenceCatalogueError {
            licenceText = .failure(error)
        } catch {
            licenceText = .failure(.textUnreadable(componentID: component.id, file: ""))
        }
    }
}

/// A titled, shaded box for a notice or a source offer.
private struct NoteBox: View {
    let title: LocalizedStringKey
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
            Text(text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}
