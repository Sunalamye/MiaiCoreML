import MiaiCoreML
import SwiftUI

/// Use the host view's language override, including in a sheet with its own locale.
enum ModelLabels {
    static func text(_ key: String, locale: Locale) -> String {
        String(localized: LocalizedStringResource(String.LocalizationValue(stringLiteral: key),
            locale: locale, bundle: .atURL(Bundle.module.bundleURL)))
    }
}

/// Shows the signed cache first. Only a download, update or repair button transfers weights.
@MainActor
public struct MiaiModelSettings: View {
    @Environment(\.locale) private var locale
    @StateObject private var state: DownloadState
    @State private var removing: String?
    private let onUse: (@MainActor (MiaiDownload) -> Void)?
    private let onRemove: @MainActor (String) -> Void

    public init(store: MiaiModelStore, modelID: String = MiaiVariant.fourPlayer.rawValue,
                onUse: (@MainActor (MiaiDownload) -> Void)? = nil,
                onRemove: @escaping @MainActor (String) -> Void = { _ in }) {
        _state = StateObject(wrappedValue: DownloadState(store: store, modelID: modelID))
        self.onUse = onUse
        self.onRemove = onRemove
    }

    private func label(_ key: String) -> String { ModelLabels.text(key, locale: locale) }

    private var origin: URL {
        let releases = URL(string: "https://github.com/nanomena/mikiri/releases")!
        guard let item = state.item else { return releases }
        return releases.appending(path: "tag/v\(item.version)")
    }

    public var body: some View {
        Form {
            Section {
                if state.refreshing {
                    ProgressView(label("refreshing"))
                } else {
                    Button(label("retry")) { Task { await state.refreshCatalog() } }
                        .accessibilityIdentifier("miai-refresh")
                        .disabled(state.working)
                }
                if state.refreshFailed || state.models.isEmpty {
                    Text(label(state.models.isEmpty ? "empty" : "cached"))
                        .foregroundStyle(.secondary)
                }
                ForEach(state.assets) { file in
                    Button { state.select(file.modelID) } label: {
                        HStack {
                            Image(systemName: state.modelID == file.modelID ? "checkmark.circle.fill" : "circle")
                            Text("Miai \(file.modelID)")
                            Spacer()
                            Text(description(state.statuses[file.id])).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(state.working)
                    .accessibilityIdentifier("miai-model-" + file.modelID)
                }
            } header: {
                Text(label("catalog"))
            } footer: {
                Text(label("automaticHelp"))
            }
            if let item = state.item { details(item) }
            if !state.unlisted.isEmpty {
                Section(label("unlisted")) {
                    ForEach(state.unlisted, id: \.self) { model in
                        LabeledContent("Miai \(model)") {
                            Button(label("remove"), role: .destructive) { removing = model }
                                .disabled(state.working)
                        }
                    }
                }
            }
            if let problem = state.problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
            if let preserved = state.preserved {
                Text(label("preserved") + " " + preserved.path).textSelection(.enabled)
            }
            Section {
                Picker(label("hardware"), selection: Binding(
                    get: { state.preferences.hardware }, set: { state.change($0) })) {
                    ForEach(MiaiHardware.allCases, id: \.self) { hardware in
                        Text(label(hardware.rawValue)).tag(hardware)
                    }
                }
                .accessibilityIdentifier("miai-hardware")
            } header: {
                Text(label("advanced"))
            } footer: {
                Text(label("hardwareHelp"))
            }
            .disabled(state.working)
            Section {
                Link("Miai Mahjong by nanomena", destination: URL(string: "https://riichi.miai.moe/")!)
                Link(label("origin"), destination: origin)
                Link("Miai Model License 1.0", destination: URL(string: "https://github.com/Sunalamye/MiaiCoreML/blob/main/licenses/MODEL-LICENSE.txt")!)
                Link(label("conversion"), destination: URL(string: "https://github.com/Sunalamye/MiaiCoreML/blob/main/docs/CONVERSION.md")!)
            } header: {
                Text(label("source"))
            } footer: {
                Text(label("fairPlay"))
            }
        }
        .formStyle(.grouped)
        .onAppear { state.refresh() }
        .task { await state.refreshCatalog() }
        .onDisappear { state.cancel() }
        .confirmationDialog(label("removePrompt"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { model in
                Button(label("remove"), role: .destructive) { state.remove(model, onRemove: onRemove) }
                Button(label("cancel"), role: .cancel) {}
            } message: { model in
                Text("Miai \(model)")
            }
    }

    private func details(_ item: MiaiDownload) -> some View {
        Section {
            if state.canDownload {
                LabeledContent(label("size"), value: ByteCountFormatter.string(fromByteCount: item.byteCount,
                                                                             countStyle: .file))
            } else {
                Text(label("unlisted"))
            }
            if let progress = state.progress {
                installation(progress)
            } else if state.working {
                ProgressView(label("verifying"))
            } else if let status = state.status {
                controls(item, status)
            }
        } header: {
            Text("Miai \(item.modelID) · \(item.version) · FP32")
        }
    }

    private func description(_ status: MiaiStatus?) -> String {
        switch status {
        case .notInstalled: return label("available")
        case .busy: return label("busy")
        case .damaged: return label("damaged")
        case .installed(let version): return "\(label("installed")) \(version)"
        case .updateAvailable(let old, let new): return "\(label("update")) \(old) → \(new)"
        case nil: return label("verifying")
        }
    }

    @ViewBuilder
    private func controls(_ item: MiaiDownload, _ status: MiaiStatus) -> some View {
        switch status {
        case .notInstalled:
            if state.canDownload {
                Button(label("download")) { state.install() }.accessibilityIdentifier("miai-download")
            }
        case .installed, .updateAvailable:
            if let onUse {
                Button(label("use")) { state.activate(onUse) }
                    .buttonStyle(.borderedProminent).disabled(state.settingsFailed)
                    .accessibilityIdentifier("miai-use")
            }
            if case .updateAvailable = status, state.canDownload {
                Button(label("update")) { state.install() }.accessibilityIdentifier("miai-update")
            }
        case .damaged:
            if state.canDownload {
                Button(label("repair")) { state.install() }.accessibilityIdentifier("miai-repair")
            }
        case .busy:
            Button(label("retry")) { state.refresh() }
        }
        if status != .notInstalled && status != .busy {
            Button(label("remove"), role: .destructive) { removing = item.modelID }
                .accessibilityIdentifier("miai-remove")
        }
    }

    @ViewBuilder
    private func installation(_ progress: MiaiProgress) -> some View {
        switch progress {
        case let .downloading(n, total):
            ProgressView(label("downloading"), value: Double(n), total: Double(total))
        case .verifying: ProgressView(label("verifying"))
        case .compiling: ProgressView(label("compiling"))
        case .validating: ProgressView(label("validating"))
        case .installed: Text(label("installed"))
        }
        Button(label(state.cancelling ? "cancelling" : "cancel")) { state.cancel() }
            .accessibilityIdentifier("miai-cancel")
            .disabled(state.cancelling || progress == .installed)
    }
}
