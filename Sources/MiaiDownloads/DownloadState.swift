import Foundation
import MiaiCoreML
import SwiftUI

/// Cache reads do not trigger transfers. Integrity checks, loading, and retirement
/// run off the UI actor. A superseded inspection must never re-enable an old item.
@MainActor
final class DownloadState: ObservableObject {
    @Published private(set) var modelID: String
    @Published private(set) var assets: [MiaiDownload] = []
    @Published private(set) var unlisted: [String] = []
    @Published private(set) var statuses: [String: MiaiStatus] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var refreshFailed = false
    @Published private(set) var settingsFailed = false
    @Published private(set) var preferences = MiaiPreferences()
    @Published private(set) var progress: MiaiProgress?
    @Published private(set) var problem: String?
    @Published private(set) var preserved: URL?
    @Published private(set) var cancelling = false
    @Published private(set) var working = false

    private let store: MiaiModelStore
    private var task: Task<Void, Never>?
    private var inspection: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var listed = Set<MiaiDownload.ID>()
    var models: [String] { assets.map(\.modelID) }
    var item: MiaiDownload? { assets.first { $0.modelID == modelID } }
    var status: MiaiStatus? { item.flatMap { statuses[$0.id] } }
    var canDownload: Bool { item.map { listed.contains($0.id) } ?? false }

    init(store: MiaiModelStore, modelID: String) {
        self.store = store
        self.modelID = modelID
        refresh()
    }

    func refresh() {
        guard !working else { return }
        generation &+= 1
        inspection?.cancel()
        let token = generation
        listed = Set(store.cachedCatalog?.models.map(\.id) ?? [])
        assets = store.downloads
        unlisted = store.unlistedModelIDs
        if !models.contains(modelID) { modelID = models.first ?? "" }
        do {
            preferences = try store.preferences()
            settingsFailed = false
        } catch {
            settingsFailed = true
            problem = error.localizedDescription
        }
        statuses = [:]
        inspection = Task { [weak self, store, assets] in
            for file in assets {
                guard !Task.isCancelled else { return }
                let status = await Task.detached(priority: .utility) { store.status(file) }.value
                guard !Task.isCancelled, let self, token == self.generation else { return }
                self.statuses[file.id] = status
            }
        }
    }

    func refreshCatalog(from folder: URL? = nil) async {
        guard !refreshing, !working else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await store.refreshCatalog(from: folder)
            refreshFailed = false
        } catch {
            if !Task.isCancelled { refreshFailed = true }
        }
        // An operation in flight will refresh using the latest signed revision
        // when it finishes, including after cancellation or a catalog conflict.
        refresh()
    }

    func select(_ modelID: String) {
        guard !working, models.contains(modelID) else { return }
        problem = nil
        self.modelID = modelID
    }

    func change(_ hardware: MiaiHardware) {
        guard !working else { return }
        problem = nil
        do {
            let next = MiaiPreferences(hardware: hardware)
            preserved = try store.savePreferences(next)
            preferences = next
            settingsFailed = false
        } catch { problem = error.localizedDescription }
    }

    private func start(_ body: @escaping @MainActor () async throws -> Void) {
        generation &+= 1
        inspection?.cancel()
        working = true
        problem = nil
        preserved = nil
        cancelling = false
        task = Task { [self] in
            defer {
                progress = nil
                cancelling = false
                working = false
                task = nil
                refresh()
            }
            do {
                try Task.checkCancellation()
                try await body()
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    func install(from folder: URL? = nil) {
        guard !working, let item, canDownload, let status else { return }
        switch status {
        case .notInstalled, .damaged, .updateAvailable: break
        case .installed, .busy: return
        }
        progress = .downloading(received: 0, total: item.byteCount)
        start { [self] in
            let (events, continuation) = AsyncStream<MiaiProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = Task { @MainActor in
                for await value in events { progress = value }
            }
            let result: Result<MiaiDownload, Error>
            do {
                result = .success(try await store.install(item, from: folder) { continuation.yield($0) })
            } catch { result = .failure(error) }
            continuation.finish()
            await observer.value
            _ = try result.get()
        }
    }

    func activate(_ use: @escaping @MainActor (MiaiDownload) -> Void) {
        guard !working, !settingsFailed, let item, let status else { return }
        switch status {
        case .installed, .updateAvailable: break
        default: return
        }
        start { [store, preferences] in
            let verified = try await Self.background {
                let model = try store.open(modelID: item.modelID, preferences: preferences)
                guard model.variant == item.variant else { throw MiaiError.wrongModel }
                return model.descriptor
            }
            try Task.checkCancellation()
            use(verified)
        }
    }

    func remove(_ model: String, onRemove: @escaping @MainActor (String) -> Void = { _ in }) {
        guard !working else { return }
        let expected = item
        let orphaned = unlisted.contains(model)
        guard orphaned || expected?.modelID == model else { return }
        start { [self, store] in
            preserved = try await Self.background {
                if orphaned { return try store.removeLocal(modelID: model) }
                guard let expected else { throw MiaiError.catalogChanged }
                return try store.remove(expected)
            }
            onRemove(model)
        }
    }

    func cancel() {
        guard let task else { return }
        cancelling = true
        task.cancel()
    }

    func waitUntilIdle() async {
        await task?.value
        await inspection?.value
    }

    private static func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let job = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}
