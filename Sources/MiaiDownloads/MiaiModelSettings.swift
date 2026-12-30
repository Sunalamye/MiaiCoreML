import MiaiCoreML
import SwiftUI

private func label(_ key: String) -> String {
    Bundle.module.localizedString(forKey: key, value: nil, table: nil)
}

/// Shows the signed cache immediately. Refreshes metadata only, never weights.
@MainActor
public struct MiaiModelSettings: View {
    @StateObject private var state: DownloadState
    @State private var removing: MiaiDownload?

    public init(store: MiaiModelStore, modelID: String = MiaiVariant.fourPlayer.rawValue) {
        _state = StateObject(wrappedValue: DownloadState(store: store, modelID: modelID))
    }

    public var body: some View {
        Form {
            if state.refreshing {
                ProgressView(label("refreshing"))
            } else if state.refreshFailed || state.models.isEmpty {
                Section {
                    Text(label(state.models.isEmpty ? "empty" : "cached"))
                    Button(label("retry")) { Task { await state.refreshCatalog() } }
                }
            }
            if !state.models.isEmpty {
                selection
            }
            if let item = state.item {
                details(item)
            } else if !state.models.isEmpty {
                Text(label("missingPrecision"))
            }
            if let problem = state.problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
            if !state.assets.isEmpty {
                Section {
                    DisclosureGroup(label("catalog")) {
                        ForEach(state.assets) { file in
                            LabeledContent("\(label(file.modelID)) · \(label(file.precision.rawValue))",
                                           value: description(state.statuses[file.id] ?? .notInstalled))
                        }
                    }
                }
            }
            advanced
        }
        .formStyle(.grouped)
        .onAppear { state.refresh() }
        .task { await state.refreshCatalog() }
        .onDisappear { state.cancel() }
        .confirmationDialog(label("removePrompt"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { item in
                Button(label("remove"), role: .destructive) { state.remove(item) }
                Button(label("cancel"), role: .cancel) {}
            } message: { item in
                Text("\(label(item.modelID)) · \(label(item.precision.rawValue))")
            }
    }

    private var selection: some View {
        Section {
            Picker(label("model"), selection: Binding(get: { state.modelID }, set: { state.select($0) })) {
                ForEach(state.models, id: \.self) { model in
                    Text(label(model)).tag(model)
                }
            }
            Picker(label("precision"), selection: Binding(
                get: { state.preferences.precision },
                set: { state.change(.init(precision: $0, hardware: state.preferences.hardware)) })) {
                ForEach(MiaiPrecision.allCases, id: \.self) { type in
                    Text(label(type.rawValue)).tag(type).disabled(!state.precisions.contains(type))
                }
            }
        } header: {
            Text("Miai")
        } footer: {
            Text(label("automaticHelp"))
        }
        .disabled(state.progress != nil)
    }

    private func details(_ item: MiaiDownload) -> some View {
        Section {
            LabeledContent(label("selected"), value: "\(label(item.modelID)) · \(label(item.precision.rawValue))")
            LabeledContent(label("size"), value: ByteCountFormatter.string(fromByteCount: item.byteCount,
                                                                         countStyle: .file))
            if let progress = state.progress {
                installation(progress)
            } else {
                controls(item)
            }
        } header: {
            Text("Miai \(item.version)")
        } footer: {
            Link("Miai Mahjong by nanomena", destination: URL(string: "https://riichi.miai.moe/")!)
        }
    }

    private func description(_ status: MiaiStatus) -> String {
        switch status {
        case .notInstalled: return label("available")
        case .damaged: return label("damaged")
        case .installed(let version): return "\(label("installed")) \(version)"
        case .updateAvailable(let old, let new): return "\(label("update")) \(old) → \(new)"
        }
    }

    private var advanced: some View {
        Section {
            Picker(label("hardware"), selection: Binding(
                get: { state.preferences.hardware },
                set: { state.change(.init(precision: state.preferences.precision, hardware: $0)) })) {
                ForEach(MiaiHardware.allCases, id: \.self) { hardware in
                    Text(label(hardware.rawValue)).tag(hardware)
                }
            }
        } header: {
            Text(label("advanced"))
        } footer: {
            Text(label("hardwareHelp"))
        }
        .disabled(state.progress != nil)
    }

    @ViewBuilder
    private func controls(_ item: MiaiDownload) -> some View {
        switch state.status {
        case .notInstalled:
            Button(label("download")) { state.install() }
        case let .installed(version):
            Label("\(label("installed")) \(version)", systemImage: "checkmark.circle")
        case let .updateAvailable(old, new):
            Button("\(label("update")) \(old) → \(new)") { state.install() }
        case .damaged:
            Button(label("repair")) { state.install() }
        }
        if state.status != .notInstalled {
            Button(label("remove"), role: .destructive) { removing = item }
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
            .disabled(state.cancelling || progress == .installed)
    }
}
