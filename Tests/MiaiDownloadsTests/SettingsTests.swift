import CryptoKit
import Foundation
@testable import MiaiCoreML
import XCTest
@testable import MiaiDownloads

final class SettingsTests: XCTestCase {
    func testViewLocaleOverridesSystemLanguage() {
        for (locale, value) in ["en": "Download model", "zh-Hant": "下載模型", "zh-TW": "下載模型",
                                "zh-Hans": "下载模型", "zh-CN": "下载模型", "ja": "モデルをダウンロード",
                                "ko": "모델 다운로드", "ko-KR": "모델 다운로드"] {
            XCTAssertEqual(ModelLabels.text("download", locale: Locale(identifier: locale)), value, locale)
        }
    }

    @MainActor
    func testEmptyScreenCanChangePreferencesWithoutWeightsOrNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MiaiModelStore(directory: root)
        let state = MiaiLibrary(store: store)
        XCTAssertTrue(state.assets.isEmpty)
        XCTAssertEqual(state.installedCount, 0)
        XCTAssertFalse(state.inspecting)
        XCTAssertTrue(state.installed(players: 4).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        state.change(.cpuAndGPU)
        XCTAssertEqual(try store.preferences(), .init(hardware: .cpuAndGPU))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["preferences.json"])
        let relaunched = MiaiLibrary(store: store)
        XCTAssertEqual(relaunched.preferences.hardware, .cpuAndGPU)
        let url = root.appendingPathComponent("preferences.json")
        let invalid = Data("not JSON".utf8)
        try invalid.write(to: url)
        relaunched.refresh()
        XCTAssertTrue(relaunched.settingsFailed)
        XCTAssertNotNil(relaunched.problem)
        XCTAssertEqual(try Data(contentsOf: url), invalid)
        relaunched.change(.cpuOnly)
        XCTAssertFalse(relaunched.settingsFailed)
        XCTAssertNil(relaunched.problem)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(relaunched.preserved)), invalid)
        XCTAssertEqual(try store.preferences().hardware, .cpuOnly)
        await relaunched.waitUntilIdle()
    }

    private func mirror() throws -> URL {
        guard let folder = ProcessInfo.processInfo.environment["MIAI_DOWNLOADS"] else {
            throw XCTSkip("Set MIAI_DOWNLOADS for installed-model checks.")
        }
        return URL(fileURLWithPath: folder)
    }

    @MainActor
    func testSignedCacheShownBeforeRefreshAndRemovalTargetsOnlySelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try mirror()
        let store = try MiaiModelStore(directory: root)
        try await store.refreshCatalog(from: source)
        let state = MiaiLibrary(store: store)
        XCTAssertEqual(state.assets.map(\.modelID), ["3p", "4p", "4p-H"])
        XCTAssertTrue(state.inspecting)
        let item = try XCTUnwrap(state.assets.first)
        let entry = { state.row(item) }
        XCTAssertNil(entry().status)
        XCTAssertNil(entry().action)
        XCTAssertFalse(entry().canRemove)
        XCTAssertFalse(entry().canRedownload)
        state.install(item, from: source)
        XCTAssertFalse(entry().working)
        await state.waitUntilIdle()
        XCTAssertEqual(state.rows(players: 3).map(\.id), ["3p"])
        XCTAssertEqual(state.rows(players: 4).map(\.id), ["4p", "4p-H"])
        XCTAssertTrue(state.rows(players: 2).isEmpty)
        XCTAssertFalse(state.inspecting)
        XCTAssertEqual(entry().status, .notInstalled)
        XCTAssertEqual(entry().versionText, "2613")
        XCTAssertEqual(entry().action, "download")
        XCTAssertTrue(entry().listed)
        XCTAssertFalse(entry().canRemove)
        XCTAssertFalse(entry().canRedownload)
        let absent = root.appendingPathComponent("absent")
        do {
            _ = try await state.verifySelection(item)
            XCTFail("An unavailable selection was accepted")
        } catch { XCTAssertEqual(error as? MiaiError, .notInstalled) }
        state.remove(item.modelID)
        state.install(item, from: source, redownload: true)
        XCTAssertFalse(entry().working)
        state.install(item, from: absent)
        XCTAssertTrue(entry().working)
        XCTAssertEqual(entry().progress, .downloading(received: 0, total: item.byteCount))
        XCTAssertNil(entry().action)
        await state.waitUntilIdle()
        XCTAssertNil(entry().progress)
        XCTAssertNotNil(state.problems[item.modelID])
        XCTAssertEqual(entry().status, .notInstalled)
        state.install(item, from: source)
        XCTAssertNil(state.problems[item.modelID])
        state.cancel(item.modelID)
        XCTAssertTrue(entry().cancelling)
        await state.waitUntilIdle()
        XCTAssertNil(entry().progress)
        XCTAssertNil(state.problems[item.modelID])
        XCTAssertFalse(entry().cancelling)
        XCTAssertFalse(entry().working)
        XCTAssertEqual(entry().status, .notInstalled)
        state.install(item, from: source)
        await state.waitUntilIdle()
        XCTAssertNil(entry().progress)
        XCTAssertEqual(entry().status, .installed(version: "2613"))
        XCTAssertTrue(entry().canRemove)
        XCTAssertTrue(entry().canRedownload)
        XCTAssertNil(entry().action)
        XCTAssertEqual(state.installedCount, 1)
        XCTAssertEqual(state.installed(players: 3), [item])
        XCTAssertTrue(state.installed(players: 4).isEmpty)
        state.change(.cpuOnly)
        let selection = try await state.verifySelection(item)
        XCTAssertEqual(selection, item)
        await state.waitUntilIdle()
        let cancelled = Task { @MainActor in try await state.verifySelection(item) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled activation should not change preferences")
        } catch { XCTAssertTrue(error is CancellationError) }
        await state.refreshCatalog(from: absent)
        await state.waitUntilIdle()
        XCTAssertTrue(state.refreshFailed)
        XCTAssertFalse(state.refreshing)
        XCTAssertEqual(entry().status, .installed(version: "2613"))
        await state.refreshCatalog(from: source)
        await state.waitUntilIdle()
        XCTAssertFalse(state.refreshFailed)
        try Data([9]).write(to: root.appendingPathComponent(item.id + "/active/NOTICE.txt"))
        do {
            _ = try await state.verifySelection(item)
            XCTFail("Corrupt selection")
        } catch { XCTAssertEqual(error as? MiaiError, .damaged) }
        await state.waitUntilIdle()
        XCTAssertEqual(entry().status, .damaged)
        XCTAssertEqual(entry().action, "repair")
        XCTAssertTrue(entry().canRemove)
        XCTAssertFalse(entry().canRedownload)
        XCTAssertEqual(state.installedCount, 0)
        var removed = [String]()
        state.remove("missing") { removed.append($0) }
        state.remove("3p") { removed.append($0) }
        state.remove("3p") { removed.append($0) }
        state.cancel("3p")
        XCTAssertFalse(entry().cancelling)
        await state.waitUntilIdle()
        XCTAssertEqual(removed, ["3p"])
        XCTAssertEqual(store.status(item), .notInstalled)
        XCTAssertEqual(entry().status, .notInstalled)
        XCTAssertEqual(try store.preferences().hardware, .cpuOnly)
    }

    func testRowSeparatesListedInstalledAndLoaded() throws {
        let data = try Data(contentsOf: mirror().appendingPathComponent("catalog.json"))
        let catalog = try JSONDecoder().decode(MiaiCatalog.self, from: data)
        let item = try XCTUnwrap(catalog.models.first)
        let loaded = MiaiModelInfo(modelID: item.modelID, displayName: "Previous Name", version: "2611",
                                   players: 3, source: item.info.source)
        func row(_ status: MiaiStatus?, listed: Bool = true, busy: Bool = false) -> MiaiModelRow {
            let record = status.map { MiaiInstallation($0, $0 == .busy ? nil : item) }
            return MiaiModelRow(item: item, installation: record, listed: listed, working: busy,
                                progress: nil, cancelling: false)
        }
        let update = MiaiStatus.updateAvailable(installed: "2612", available: "2613")
        XCTAssertEqual(row(update).versionText, "2612 → 2613")
        XCTAssertEqual(row(update).action, "update")
        XCTAssertEqual(row(update).stateLabel, "hasUpdate")
        XCTAssertEqual(row(update).loadedVersion(loaded), "2611")
        XCTAssertNil(row(update).loadedVersion(catalog.models.last?.info))
        XCTAssertNil(row(update).loadedVersion(nil))
        XCTAssertTrue(row(update).canRemove)
        XCTAssertTrue(row(update).canRedownload)
        XCTAssertNil(row(update, listed: false).action)
        XCTAssertNil(row(update, busy: true).action)
        XCTAssertFalse(row(update, listed: false).canRedownload)
        XCTAssertFalse(row(update, busy: true).canRedownload)
        XCTAssertTrue(row(update, listed: false).canRemove)
        XCTAssertFalse(row(.busy).canRemove)
        XCTAssertFalse(row(.busy).canRedownload)
        XCTAssertNil(row(.busy).action)
        XCTAssertEqual(row(nil).stateLabel, "verifying")
        XCTAssertEqual(row(.busy).stateLabel, "busy")
        XCTAssertEqual(row(.installed(version: "2613")).stateLabel, "installed")
        XCTAssertEqual(row(.damaged).stateLabel, "damaged")
        XCTAssertEqual(row(.notInstalled).stateLabel, "available")
    }

    @MainActor
    func testIndependentJobsAndRedownloadRollback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try mirror()
        let store = try MiaiModelStore(directory: root)
        let state = MiaiLibrary(store: store)
        await state.refreshCatalog(from: source)
        await state.waitUntilIdle()
        let a = try XCTUnwrap(state.rows(players: 3).first?.item)
        let b = try XCTUnwrap(state.rows(players: 4).first?.item)
        let absent = root.appendingPathComponent("missing")
        state.install(a, from: source)
        state.install(b, from: source)
        state.install(b, from: absent)
        XCTAssertTrue(state.working(a.modelID))
        XCTAssertTrue(state.working(b.modelID))
        state.change(.cpuAndGPU)
        XCTAssertEqual(state.preferences.hardware, .cpuAndGPU)
        state.cancel(a.modelID)
        XCTAssertTrue(state.row(a).cancelling)
        XCTAssertFalse(state.row(b).cancelling)
        state.refresh()
        await state.waitUntilIdle()
        XCTAssertFalse(state.row(a).working)
        XCTAssertFalse(state.row(b).working)
        XCTAssertTrue(state.problems.isEmpty)
        XCTAssertTrue(state.installed(players: 3).isEmpty)
        XCTAssertEqual(state.installed(players: 4), [b])
        XCTAssertEqual(state.installedCount, 1)
        state.install(b, from: absent)
        XCTAssertFalse(state.row(b).working)
        state.install(b, from: absent, redownload: true)
        XCTAssertTrue(state.row(b).working)
        XCTAssertFalse(state.row(b).canRedownload)
        XCTAssertFalse(state.row(b).canRemove)
        XCTAssertEqual(state.installedCount, 1)
        await state.waitUntilIdle()
        XCTAssertNotNil(state.problems[b.modelID])
        XCTAssertEqual(state.installed(players: 4), [b])
        state.install(b, from: source, redownload: true)
        state.install(a, from: source)
        state.cancelDownloads()
        XCTAssertTrue(state.row(a).cancelling)
        XCTAssertTrue(state.row(b).cancelling)
        await state.waitUntilIdle()
        XCTAssertEqual(state.installed(players: 4), [b])
        XCTAssertTrue(state.installed(players: 3).isEmpty)
        XCTAssertTrue(state.problems.isEmpty)
        let notes = root.appendingPathComponent(b.id + "/active/personal")
        try Data([1, 2]).write(to: notes)
        state.refresh()
        await state.waitUntilIdle()
        XCTAssertEqual(state.row(b).status, .damaged)
        state.remove(b.modelID)
        await state.waitUntilIdle()
        let retained = try XCTUnwrap(state.backups[b.modelID])
        XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent("personal")), Data([1, 2]))
        XCTAssertEqual(state.installedCount, 0)
    }

    @MainActor
    func testRefreshRetainsOnlyActiveRowsUntilCancelled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let signer = Curve25519.Signing.PrivateKey()
        let store = try MiaiModelStore(directory: root, key: signer.publicKey.rawRepresentation)
        let source = try mirror()
        let data = try Data(contentsOf: source.appendingPathComponent("catalog.json"))
        let catalog = try JSONDecoder().decode(MiaiCatalog.self, from: data)
        func publish(_ revision: UInt64, _ items: [MiaiDownload]) throws {
            let catalog = MiaiCatalog(schema: 1, revision: revision, minSDK: "0.2.0", models: items)
            let payload = try JSONEncoder().encode(catalog)
            _ = try store.accept(.init(payload: payload, signature: signer.signature(for: payload)))
        }
        func labeled(_ file: MiaiDownload, _ name: String) -> MiaiDownload {
            var next = file
            next.displayName = name
            next.players = file.variant.players
            next.source = file.info.source
            return next
        }
        let a = labeled(try XCTUnwrap(catalog.models.first { $0.modelID == "3p" }), "First")
        let b = labeled(try XCTUnwrap(catalog.models.first { $0.modelID == "4p" }), "Second")
        let c = labeled(try XCTUnwrap(catalog.models.first { $0.modelID == "4p-H" }), "Third")
        try publish(3, [a, b, c])
        try await store.install(a, from: source)
        try await store.install(b, from: source)
        let state = MiaiLibrary(store: store)
        await state.waitUntilIdle()
        XCTAssertEqual(state.assets, [a, b, c])
        XCTAssertEqual(state.installedCount, 2)

        // Hold the main actor through the catalog change. Jobs have registered
        // but cannot yet start I/O, so the intermediate state is deterministic.
        state.install(a, from: source, redownload: true)
        state.install(c, from: source)
        let updated = labeled(a, "New name")
        try publish(4, [updated, b])
        state.refresh()
        XCTAssertEqual(state.assets, [updated, b, c])
        XCTAssertEqual(state.installed(players: 3), [a])
        XCTAssertEqual(state.installed(players: 4), [b])
        XCTAssertEqual(state.installedCount, 2)
        XCTAssertTrue(state.row(updated).listed)
        XCTAssertFalse(state.row(c).listed)
        XCTAssertTrue(state.row(c).working)
        XCTAssertFalse(state.row(c).canRemove)
        XCTAssertTrue(state.row(updated).working)
        XCTAssertNil(state.row(c).action)
        let changed = labeled(b, "Second, renamed")
        try publish(5, [updated, changed])
        state.refresh()
        XCTAssertEqual(state.assets, [updated, changed, c])
        XCTAssertEqual(state.installedCount, 1)
        XCTAssertEqual(state.installed(players: 3), [a])
        XCTAssertNil(state.row(changed).status)
        XCTAssertTrue(state.inspecting)
        state.cancelDownloads()
        XCTAssertTrue(state.row(c).cancelling)
        XCTAssertTrue(state.row(updated).cancelling)
        await state.waitUntilIdle()
        XCTAssertEqual(state.assets, [updated, changed])
        XCTAssertEqual(state.installed(players: 3), [updated])
        XCTAssertEqual(state.installed(players: 4), [changed])
        XCTAssertEqual(state.installedCount, 2)
        XCTAssertFalse(state.working(c.modelID))
        XCTAssertTrue(state.problems.isEmpty)

        // Once there is no job or receipt, a removed listing must disappear.
        try publish(6, [updated, changed, c])
        state.refresh()
        await state.waitUntilIdle()
        XCTAssertEqual(state.row(c).status, .notInstalled)
        try publish(7, [updated, changed])
        state.refresh()
        XCTAssertEqual(state.assets, [updated, changed])
        XCTAssertNil(state.row(c).status)
        await state.waitUntilIdle()
    }
}
