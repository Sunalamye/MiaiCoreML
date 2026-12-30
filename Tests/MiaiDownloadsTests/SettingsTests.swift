import Foundation
import MiaiCoreML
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
        let state = DownloadState(store: store, modelID: "4p")
        XCTAssertNil(state.item)
        XCTAssertTrue(state.models.isEmpty)
        state.install()
        XCTAssertNil(state.progress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        state.change(.cpuAndGPU)
        XCTAssertEqual(try store.preferences(), .init(hardware: .cpuAndGPU))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["preferences.json"])
        let relaunched = DownloadState(store: store, modelID: "3p")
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

    @MainActor
    func testSignedCacheShownBeforeRefreshAndRemovalTargetsOnlySelection() async throws {
        guard let folder = ProcessInfo.processInfo.environment["MIAI_DOWNLOADS"] else {
            throw XCTSkip("Set MIAI_DOWNLOADS for installed-model checks.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: folder)
        let store = try MiaiModelStore(directory: root)
        try await store.refreshCatalog(from: source)
        let state = DownloadState(store: store, modelID: "3p")
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertEqual(state.models, ["3p", "4p", "4p-H"])
        let fallback = DownloadState(store: store, modelID: "delisted")
        XCTAssertEqual(fallback.modelID, "3p")
        XCTAssertEqual(fallback.item?.modelID, "3p")
        await fallback.waitUntilIdle()
        XCTAssertEqual(state.assets.count, 3)
        XCTAssertEqual(state.statuses.count, 3)
        XCTAssertEqual(state.statuses.values.filter { $0 == .notInstalled }.count, 3)
        XCTAssertEqual(state.status, .notInstalled)
        let absent = root.appendingPathComponent("absent")
        let item = try XCTUnwrap(state.item)
        var selected = [MiaiDownload]()
        state.activate { selected.append($0) }
        XCTAssertFalse(state.working)
        state.install(from: absent)
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertNotNil(state.problem)
        XCTAssertEqual(state.status, .notInstalled)
        state.install(from: source)
        state.select("4p")
        state.change(.cpuAndGPU)
        state.install(from: absent)
        XCTAssertEqual(state.modelID, "3p")
        XCTAssertEqual(state.preferences.hardware, .all)
        XCTAssertTrue(state.working)
        XCTAssertNotNil(state.progress)
        state.cancel()
        XCTAssertTrue(state.cancelling)
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertNil(state.problem)
        XCTAssertFalse(state.cancelling)
        XCTAssertEqual(state.status, .notInstalled)
        state.install(from: source)
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertEqual(state.status, .installed(version: "2613"))
        state.change(.cpuOnly)
        state.activate { selected.append($0) }
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertEqual(selected, [item])
        state.activate { selected.append($0) }
        state.cancel()
        await state.waitUntilIdle()
        XCTAssertNil(state.problem)
        XCTAssertNil(state.progress)
        XCTAssertFalse(state.working)
        XCTAssertFalse(state.cancelling)
        XCTAssertEqual(selected, [item])
        XCTAssertEqual(state.status, .installed(version: "2613"))
        state.select("4p-H")
        XCTAssertEqual(state.item?.variant, .fourPlayerH)
        state.remove("3p")
        XCTAssertFalse(state.working)
        state.select("3p")
        await state.refreshCatalog(from: absent)
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertTrue(state.refreshFailed)
        XCTAssertEqual(state.status, .installed(version: "2613"))
        await state.refreshCatalog(from: source)
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertFalse(state.refreshFailed)
        try Data([9]).write(to: root.appendingPathComponent(item.id + "/active/NOTICE.txt"))
        state.activate { selected.append($0) }
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertEqual(selected, [item])
        XCTAssertEqual(state.status, .damaged)
        XCTAssertNotNil(state.problem)
        var removed = [String]()
        state.remove("3p") { removed.append($0) }
        await state.waitUntilIdle()
        XCTAssertNil(state.progress)
        XCTAssertEqual(removed, ["3p"])
        XCTAssertEqual(store.status(item), .notInstalled)
        XCTAssertEqual(state.status, .notInstalled)
        XCTAssertEqual(try store.preferences().hardware, .cpuOnly)
    }
}
