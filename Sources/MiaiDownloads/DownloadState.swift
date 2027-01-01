import Foundation
import MiaiCoreML
import SwiftUI

/// One independent row per signed family. The host owns the user's preference.
/// The latest listing, installed revision and loaded session can all differ.
public struct MiaiModelRow: Identifiable, Equatable, Sendable {
    public let item: MiaiDownload
    public let installation: MiaiInstallation?
    public let listed: Bool
    public let working: Bool
    public let progress: MiaiProgress?
    public let cancelling: Bool

    public var id: String { item.modelID }
    public var status: MiaiStatus? { installation?.status }
    public var installed: MiaiDownload? { installation?.installed }
    public var versionText: String {
        if case let .updateAvailable(old, new) = status { return "\(old) → \(new)" }
        return item.version
    }
    public var stateLabel: String {
        switch status {
        case .notInstalled: return "available"
        case .busy: return "busy"
        case .damaged: return "damaged"
        case .installed: return "installed"
        case .updateAvailable: return "hasUpdate"
        case nil: return "verifying"
        }
    }

    public func loadedVersion(_ session: MiaiModelInfo?) -> String? {
        guard let session, session.modelID == id else { return nil }
        return session.version
    }

    public var canRemove: Bool {
        switch status {
        case .installed, .damaged, .updateAvailable: return !working
        default: return false
        }
    }
    public var canRedownload: Bool { listed && !working && installed != nil }
    public var action: String? {
        guard listed, !working else { return nil }
        switch status {
        case .notInstalled: return "download"
        case .damaged: return "repair"
        case .updateAvailable: return "update"
        default: return nil
        }
    }
}

@MainActor
public final class MiaiLibrary: ObservableObject {
    @Published public private(set) var assets: [MiaiDownload] = []
    @Published public private(set) var unlisted: [String] = []
    @Published public private(set) var refreshing = false
    @Published public private(set) var refreshFailed = false
    @Published public private(set) var settingsFailed = false
    @Published public private(set) var canRepairPreferences = false
    @Published public private(set) var preferences = MiaiPreferences()
    @Published public private(set) var problem: String?
    @Published public private(set) var preserved: URL?
    @Published public private(set) var problems: [String: String] = [:]
    @Published public private(set) var backups: [String: URL] = [:]
    @Published private var inspections: [String: MiaiInstallation] = [:]
    @Published private var progress: [String: MiaiProgress] = [:]
    @Published private var cancelling = Set<String>()
    @Published private var jobs: [String: Task<Void, Never>] = [:]

    private let store: MiaiModelStore
    private var inspection: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var listed = Set<String>()

    public init(store: MiaiModelStore) {
        self.store = store
        refresh()
    }

    public func row(_ item: MiaiDownload) -> MiaiModelRow {
        let id = item.modelID
        return MiaiModelRow(item: item, installation: inspections[id], listed: listed.contains(id),
                            working: jobs[id] != nil, progress: progress[id], cancelling: cancelling.contains(id))
    }

    public func rows(players: Int) -> [MiaiModelRow] {
        assets.filter { $0.variant.players == players }.map(row)
    }

    public func installed(players: Int) -> [MiaiDownload] {
        rows(players: players).compactMap(\.installed)
    }

    public var installedCount: Int { inspections.values.compactMap(\.installed).count }
    public var inspecting: Bool { assets.contains { inspections[$0.modelID] == nil && jobs[$0.modelID] == nil } }
    public func working(_ id: String) -> Bool { jobs[id] != nil }

    /// Disk only. A superseded CPU probe cannot republish stale state.
    public func refresh() {
        generation &+= 1
        inspection?.cancel()
        let token = generation
        listed = Set(store.cachedCatalog?.models.map(\.modelID) ?? [])
        let latest = store.downloads
        let pending = assets.filter { old in
            working(old.modelID) && !latest.contains(where: { $0.modelID == old.modelID })
        }
        inspections = inspections.filter { id, _ in
            working(id) || assets.contains(where: { $0.modelID == id && latest.contains($0) })
        }
        assets = latest + pending
        unlisted = store.unlistedModelIDs
        do {
            preferences = try store.preferences()
            settingsFailed = false
            canRepairPreferences = false
            problem = nil
        } catch {
            settingsFailed = true
            canRepairPreferences = error is DecodingError
            problem = error.localizedDescription
        }
        inspection = Task { [weak self, store, assets] in
            for file in assets {
                guard !Task.isCancelled, let self else { return }
                if self.working(file.modelID) { continue }
                let result = await Task.detached(priority: .utility) { store.inspect(file) }.value
                guard !Task.isCancelled, token == self.generation else { return }
                if !self.working(file.modelID) { self.inspections[file.modelID] = result }
            }
        }
    }

    public func refreshCatalog(from folder: URL? = nil) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await store.refreshCatalog(from: folder)
            refreshFailed = false
        } catch {
            if !Task.isCancelled { refreshFailed = true }
        }
        refresh()
    }

    public func change(_ hardware: MiaiHardware) {
        problem = nil
        do {
            let next = MiaiPreferences(hardware: hardware)
            preserved = try store.savePreferences(next)
            preferences = next
            settingsFailed = false
            canRepairPreferences = false
        } catch { problem = error.localizedDescription }
    }

    /// User initiated. Keep an exact copy before restoring automatic device selection.
    public func repairPreferences() {
        guard canRepairPreferences else { return }
        do {
            let repaired = try store.repairPreferences()
            preferences = repaired.value
            preserved = repaired.backup
            settingsFailed = false
            canRepairPreferences = false
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    /// Only a host selection calls this. Installation alone never activates a model.
    public func verifySelection(_ installed: MiaiDownload) async throws -> MiaiDownload {
        let id = installed.modelID
        guard !settingsFailed else { throw MiaiError.unreadablePreferences }
        guard !working(id), inspections[id]?.installed == installed else {
            throw MiaiError.notInstalled
        }
        defer { refresh() }
        let verified = try await Self.background { [store, preferences] in
            try store.open(modelID: id, preferences: preferences).descriptor
        }
        try Task.checkCancellation()
        guard verified == installed, !working(id) else { throw MiaiError.catalogChanged }
        return verified
    }

    private func start(_ id: String, _ body: @escaping @MainActor () async throws -> Void) {
        problems[id] = nil
        jobs[id] = Task { [self] in
            defer {
                progress[id] = nil
                cancelling.remove(id)
                jobs[id] = nil
                inspections[id] = nil
                refresh()
            }
            do {
                try Task.checkCancellation()
                try await body()
            } catch {
                if !Task.isCancelled { problems[id] = error.localizedDescription }
            }
        }
    }

    public func install(_ item: MiaiDownload, from folder: URL? = nil, redownload: Bool = false) {
        let entry = row(item)
        guard assets.contains(item), redownload ? entry.canRedownload : entry.action != nil else { return }
        let id = item.modelID
        progress[id] = .downloading(received: 0, total: item.byteCount)
        start(id) { [self] in
            let (events, continuation) = AsyncStream<MiaiProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = Task { @MainActor in
                for await value in events { progress[id] = value }
            }
            let result: Result<MiaiDownload, Error>
            do {
                result = .success(try await store.install(item, from: folder, redownload: redownload) {
                    continuation.yield($0)
                })
            } catch { result = .failure(error) }
            continuation.finish()
            await observer.value
            _ = try result.get()
        }
    }

    public func remove(_ model: String, onRemove: @escaping @MainActor (String) -> Void = { _ in }) {
        guard !working(model) else { return }
        let expected = assets.first { $0.modelID == model }
        let orphaned = unlisted.contains(model)
        guard orphaned || expected.map({ row($0).canRemove }) == true else { return }
        start(model) { [self, store] in
            backups[model] = try await Self.background {
                if orphaned { return try store.removeLocal(modelID: model) }
                guard let expected else { throw MiaiError.catalogChanged }
                return try store.remove(expected)
            }
            onRemove(model)
        }
    }

    public func cancel(_ id: String) {
        guard let task = jobs[id], let phase = progress[id], phase != .installed else { return }
        cancelling.insert(id)
        task.cancel()
    }

    public func cancelDownloads() {
        for id in progress.keys { cancel(id) }
    }

    func waitUntilIdle() async {
        for job in jobs.values { await job.value }
        await inspection?.value
    }

    private static func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let job = Task.detached(priority: .userInitiated, operation: body)
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}
