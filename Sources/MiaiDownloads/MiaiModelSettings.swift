import MiaiCoreML
import SwiftUI

enum ModelLabels {
    static func text(_ key: String, locale: Locale) -> String {
        String(localized: LocalizedStringResource(String.LocalizationValue(stringLiteral: key),
            locale: locale, bundle: .atURL(Bundle.module.bundleURL)))
    }
}

/// Shared by the standalone manager and a host's device picker. A broken
/// preferences file never prompts the user to download a model again.
@MainActor
public struct MiaiPreferenceNotice: View {
    @Environment(\.locale) private var locale
    @ObservedObject private var library: MiaiLibrary

    public init(library: MiaiLibrary) { self.library = library }

    private func label(_ key: String) -> String { ModelLabels.text(key, locale: locale) }

    public var body: some View {
        if library.settingsFailed {
            Text(label("preferencesIssue"))
                .foregroundStyle(.red)
                .accessibilityIdentifier("miai-preferences-issue")
        }
        if let problem = library.problem {
            Text(verbatim: problem).foregroundStyle(.secondary).textSelection(.enabled)
        }
        if library.canRepairPreferences {
            Button(label("repairPreferences")) { library.repairPreferences() }
                .accessibilityIdentifier("miai-repair-preferences")
        }
        if let preserved = library.preserved {
            Text(verbatim: label("savedPreferences") + " " + preserved.path)
                .textSelection(.enabled).accessibilityIdentifier("miai-preferences-backup")
        }
    }
}

/// The host shares its library with the outer model pickers. Opening this page
/// refreshes metadata only. Each transfer must originate in a row action.
@MainActor
public struct MiaiModelSettings: View {
    @Environment(\.locale) private var locale
    @ObservedObject private var state: MiaiLibrary
    @State private var removing: String?
    @State private var details: MiaiDownload?
    private let preferred: Set<String>
    private let loaded: MiaiModelInfo?
    private let onRemove: @MainActor (String) -> Void

    public init(library: MiaiLibrary, preferred: Set<String> = [], loaded: MiaiModelInfo? = nil,
                onRemove: @escaping @MainActor (String) -> Void = { _ in }) {
        self.state = library
        self.preferred = preferred
        self.loaded = loaded
        self.onRemove = onRemove
    }

    private func label(_ key: String) -> String { ModelLabels.text(key, locale: locale) }

    public var body: some View {
        Form {
            MiaiPreferenceNotice(library: state)
            Section {
                if state.refreshing {
                    ProgressView(label("refreshing"))
                } else {
                    Button(label("retry")) { Task { await state.refreshCatalog() } }
                        .accessibilityIdentifier("miai-refresh")
                }
                if state.refreshFailed || (state.assets.isEmpty && !state.refreshing) {
                    Text(label(state.assets.isEmpty ? "empty" : "cached"))
                        .foregroundStyle(.secondary)
                }
            } footer: { Text(label("automaticHelp")) }
            group(players: 4)
            group(players: 3)
            if !state.unlisted.isEmpty {
                Section(label("unlisted")) {
                    ForEach(state.unlisted, id: \.self) { model in
                        LabeledContent(model) {
                            Button(label("remove"), role: .destructive) { removing = model }
                                .disabled(state.working(model))
                        }
                    }
                }
            }
            ForEach(state.problems.keys.sorted(), id: \.self) { id in
                if let problem = state.problems[id] {
                    Text(verbatim: name(id) + " · " + problem).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            ForEach(state.backups.keys.sorted(), id: \.self) { id in
                if let url = state.backups[id] {
                    Text(label("preserved") + " " + url.path).textSelection(.enabled)
                }
            }
            Section {
                Link("Miai Mahjong by nanomena", destination: URL(string: "https://riichi.miai.moe/")!)
                license
            } header: {
                Text(label("source"))
            } footer: { Text(label("fairPlay")) }
        }
        .formStyle(.grouped)
        .task { await state.refreshCatalog() }
        .onDisappear { state.cancelDownloads() }
        .sheet(item: $details) { item in information(item) }
        .confirmationDialog(label("removePrompt"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { model in
                Button(label("remove"), role: .destructive) { state.remove(model, onRemove: onRemove) }
                Button(label("cancel"), role: .cancel) {}
            } message: { model in
                Text(verbatim: name(model))
            }
    }

    private func name(_ id: String) -> String {
        state.assets.first { $0.modelID == id }?.info.displayName ?? id
    }

    @ViewBuilder
    private var license: some View {
        Link("Miai Model License 1.0", destination: URL(string: "https://github.com/Sunalamye/MiaiCoreML/blob/main/licenses/MODEL-LICENSE.txt")!)
        Link(label("conversion"), destination: URL(string: "https://github.com/Sunalamye/MiaiCoreML/blob/main/docs/CONVERSION.md")!)
    }

    private func information(_ item: MiaiDownload) -> some View {
        let row = state.row(item)
        return NavigationStack {
            Form {
                Section {
                    LabeledContent("ID", value: item.modelID)
                    if let installed = row.installed {
                        LabeledContent(label("installed"), value: installed.info.title)
                        if installed.info.source != item.info.source {
                            Link(installed.info.source.name, destination: installed.info.source.url)
                        }
                    }
                    if row.listed {
                        LabeledContent(label("latest"), value: item.info.title)
                    }
                    LabeledContent(label("size"), value: size(item))
                    Text(verbatim: "SHA-256  " + item.sha256)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                Section {
                    Link(item.info.source.name, destination: item.info.source.url)
                    license
                } header: {
                    Text(label("source"))
                } footer: { Text(label("fairPlay")) }
            }
            .formStyle(.grouped)
            .navigationTitle(item.info.displayName)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(label("done")) { details = nil }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 430)
        #endif
    }

    private func size(_ item: MiaiDownload) -> String {
        ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file)
    }

    @ViewBuilder
    private func group(players: Int) -> some View {
        let rows = state.rows(players: players)
        if !rows.isEmpty {
            Section(label(players == 4 ? "yonma" : "sanma")) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: row.item.info.displayName).fontWeight(.medium)
                            Spacer()
                            if let key = row.action {
                                Button(label(key)) { state.install(row.item) }
                                    .accessibilityIdentifier("miai-" + key + "-" + row.id)
                            } else if row.status == .busy {
                                Button(label("retry")) { state.refresh() }
                            }
                            menu(row)
                        }
                        Text(verbatim: [row.versionText, size(row.item), description(row)].joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let progress = row.progress { installation(row, progress) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("miai-model-" + row.id)
                }
            }
        }
    }

    private func menu(_ row: MiaiModelRow) -> some View {
        Menu {
            Button(label("info")) { details = row.item }
            if row.canRedownload {
                Button(label("redownload")) { state.install(row.item, redownload: true) }
            }
            if row.canRemove {
                Button(label("remove"), role: .destructive) { removing = row.id }
                    .accessibilityIdentifier("miai-remove-" + row.id)
            }
        } label: {
            Label(label("more"), systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("miai-more-" + row.id)
    }

    private func description(_ row: MiaiModelRow) -> String {
        var fields = [String]()
        if !row.listed { fields.append(label("unlisted")) }
        if preferred.contains(row.id) { fields.append(label("preferred")) }
        if let version = row.loadedVersion(loaded) { fields.append(label("loaded") + " " + version) }
        fields.append(label(row.stateLabel))
        return fields.joined(separator: " · ")
    }

    private func installation(_ row: MiaiModelRow, _ progress: MiaiProgress) -> some View {
        HStack {
            switch progress {
            case let .downloading(n, total):
                ProgressView(value: Double(n), total: Double(total)) {
                    Text(label("downloading"))
                } currentValueLabel: { Text(Double(n) / Double(total), format: .percent.precision(.fractionLength(0))) }
            case .verifying: ProgressView(label("verifying"))
            case .compiling: ProgressView(label("compiling"))
            case .validating: ProgressView(label("validating"))
            case .installed: Text(label("installed"))
            }
            Spacer()
            Button(label(row.cancelling ? "cancelling" : "cancel")) { state.cancel(row.id) }
                .accessibilityIdentifier("miai-cancel-" + row.id)
                .disabled(row.cancelling || progress == .installed)
        }
    }
}
