import Foundation
import MiaiCoreML
import SwiftUI

@MainActor
final class DownloadState: ObservableObject {
    @Published private(set) var modelID: String
    @Published private(set) var models: [String] = []
    @Published private(set) var assets: [MiaiDownload] = []
    @Published private(set) var statuses: [String: MiaiStatus] = [:]
    @Published private(set) var precisions: [MiaiPrecision] = []
    @Published private(set) var refreshing = false
    @Published private(set) var refreshFailed = false
    @Published private(set) var preferences = MiaiPreferences()
    @Published private(set) var item: MiaiDownload?
    @Published private(set) var status: MiaiStatus = .notInstalled
    @Published private(set) var progress: MiaiProgress?
    @Published private(set) var problem: String?
    @Published private(set) var cancelling = false
    private let store: MiaiModelStore
    private var task: Task<Void, Never>?

    init(store: MiaiModelStore, modelID: String) {
        self.store = store
        self.modelID = modelID
        refresh()
    }

    func refresh() {
        guard task == nil else { return }
        do {
            preferences = try store.preferences()
            let downloads = store.downloads
            assets = downloads
            statuses = Dictionary(uniqueKeysWithValues: downloads.map { ($0.id, store.status($0)) })
            models = downloads.map(\.modelID).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            guard let first = models.first else {
                item = nil
                precisions = []
                status = .notInstalled
                return
            }
            if !models.contains(modelID) { modelID = first }
            precisions = [.automatic] + downloads.filter { $0.modelID == modelID }.map(\.precision)
            guard precisions.contains(preferences.precision) else {
                item = nil
                status = .notInstalled
                return
            }
            item = try store.resolve(modelID: modelID, precision: preferences.precision)
            if let item { status = statuses[item.id] ?? .notInstalled }
        } catch {
            item = nil
            problem = error.localizedDescription
        }
    }

    func refreshCatalog() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await store.refreshCatalog()
            refreshFailed = false
        } catch {
            if !Task.isCancelled { refreshFailed = true }
        }
        refresh()
    }

    func select(_ modelID: String) {
        guard task == nil, models.contains(modelID) else { return }
        problem = nil
        self.modelID = modelID
        refresh()
    }

    func change(_ settings: MiaiPreferences) {
        guard task == nil else { return }
        problem = nil
        do {
            try store.savePreferences(settings)
            refresh()
        } catch { problem = error.localizedDescription }
    }

    func install() {
        guard task == nil, let item else { return }
        problem = nil
        cancelling = false
        progress = .downloading(received: 0, total: item.byteCount)
        task = Task { [self] in
            let (events, continuation) = AsyncStream<MiaiProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = Task { @MainActor in
                for await value in events { progress = value }
            }
            do {
                try await store.install(item) {
                    continuation.yield($0)
                }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
            continuation.finish()
            await observer.value
            progress = nil
            cancelling = false
            task = nil
            refresh()
        }
    }

    func cancel() {
        guard let task else { return }
        cancelling = true
        task.cancel()
    }

    func remove(_ target: MiaiDownload) {
        guard task == nil, target == item else { return }
        problem = nil
        do {
            try store.remove(target)
            refresh()
        } catch { problem = error.localizedDescription }
    }
}
