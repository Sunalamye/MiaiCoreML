import Foundation
import MiaiCoreML
import XCTest
@testable import MiaiDownloads

final class SettingsTests: XCTestCase {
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
        state.change(.init(precision: .mixed, hardware: .cpuAndNeuralEngine))
        XCTAssertEqual(try store.preferences(), .init(precision: .mixed, hardware: .cpuAndNeuralEngine))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["preferences.json"])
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
        let item = try await store.install(.threePlayer, precision: .mixed, from: source)
        let state = DownloadState(store: store, modelID: "3p")
        XCTAssertEqual(state.models, ["3p", "4p", "4p-H"])
        XCTAssertEqual(state.assets.count, 6)
        XCTAssertEqual(state.statuses.count, 6)
        XCTAssertEqual(state.statuses.values.filter { $0 == .notInstalled }.count, 5)
        XCTAssertEqual(state.item, item)
        XCTAssertEqual(state.status, .installed(version: "2613"))
        state.change(.init(precision: .fp32, hardware: .cpuAndGPU))
        XCTAssertEqual(state.status, .notInstalled)
        state.remove(item)
        XCTAssertEqual(store.status(item), .installed(version: "2613"))
        state.select("4p-H")
        XCTAssertEqual(state.item?.variant, .fourPlayerH)
        state.select("3p")
        state.change(.init(precision: .automatic, hardware: .cpuAndGPU))
        state.remove(item)
        XCTAssertEqual(store.status(item), .notInstalled)
        XCTAssertEqual(state.status, .notInstalled)
        XCTAssertEqual(try store.preferences().hardware, .cpuAndGPU)
    }
}
