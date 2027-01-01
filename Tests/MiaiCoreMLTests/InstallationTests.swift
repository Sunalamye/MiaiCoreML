import CoreML
import Foundation
import XCTest
@testable import MiaiCoreML

func fixtureDirectory() throws -> URL {
    guard let path = ProcessInfo.processInfo.environment["MIAI_DOWNLOADS"] else {
        throw XCTSkip("Set MIAI_DOWNLOADS to a signed release directory for integration tests.")
    }
    return URL(fileURLWithPath: path, isDirectory: true)
}

private func expectFailure(_ expected: MiaiError, operation: () async throws -> Void,
                           file: StaticString = #filePath, line: UInt = #line) async {
    do {
        try await operation()
        XCTFail("Unexpected success", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? MiaiError, expected, file: file, line: line)
    }
}

final class InstallationTests: XCTestCase {
    func testForgedDescriptorCannotSelectFilesOrWriteToDisk() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        _ = try store.accept(c.signed([c.item()]))
        let outsider = c.item("unlisted")
        await expectFailure(.catalogChanged) { try await store.install(outsider) }
        XCTAssertThrowsError(try store.remove(outsider))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: c.directory.path), ["catalog-v1.cache"])
    }

    func testDirtyDirectoryAndSymlinkAreNeverAdopted() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let item = c.item()
        _ = try store.accept(c.signed([item]))
        let fs = FileManager.default
        let parent = c.directory.appendingPathComponent(item.id)
        try fs.createDirectory(at: parent, withIntermediateDirectories: false)
        let notes = parent.appendingPathComponent("personal")
        try Data([1, 2, 3]).write(to: notes)
        await expectFailure(.unsafeDirectory) { try await store.install(item, from: c.directory) }
        XCTAssertThrowsError(try store.remove(item))
        XCTAssertEqual(try Data(contentsOf: notes), Data([1, 2, 3]))
        let backup = c.directory.appendingPathComponent("my-data")
        try fs.moveItem(at: parent, to: backup)
        try fs.createSymbolicLink(at: parent, withDestinationURL: backup)
        await expectFailure(.unsafeDirectory) { try await store.install(item, from: c.directory) }
        XCTAssertThrowsError(try store.remove(item))
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: backup.path), ["personal"])
        let file = c.directory.appendingPathComponent("preferences.json")
        try fs.createSymbolicLink(at: file, withDestinationURL: backup.appendingPathComponent("personal"))
        XCTAssertThrowsError(try store.savePreferences(.init()))
        XCTAssertEqual(try Data(contentsOf: notes), Data([1, 2, 3]))
    }

    func testReusesOneCopyForEveryDeviceAndRemovesIndependently() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try MiaiModelStore(directory: c.directory)
        let catalog = try await store.refreshCatalog(from: fixtures)
        XCTAssertEqual(catalog.models.count, 3)
        XCTAssertEqual(catalog.revision, 2)
        XCTAssertEqual(catalog.minSDK, "0.1.1")
        XCTAssertEqual(MiaiCatalog.sdkVersion, "0.2.1")
        XCTAssertEqual(Set(catalog.models.map(\.variant)), Set(MiaiVariant.allCases))
        let item = try await expectModelOperation("Install the three-player archive") {
            try await store.install(.threePlayer, from: fixtures)
        }
        let absent = c.directory.appendingPathComponent("absent")
        let receipt = c.directory.appendingPathComponent(item.id + "/active/receipt.json")
        let bytes = try Data(contentsOf: receipt)
        for hardware in MiaiHardware.allCases {
            try store.savePreferences(.init(hardware: hardware))
            let cached = try await expectModelOperation("Switching hardware must work offline") {
                try await store.install(.threePlayer, from: absent)
            }
            XCTAssertEqual(cached, item)
            let opened = try store.open(.threePlayer)
            XCTAssertEqual(opened.descriptor, item)
            XCTAssertEqual(opened.requestedHardware, hardware)
            let loaded = try XCTUnwrap(Mirror(reflecting: opened).descendant("model") as? MLModel)
            XCTAssertEqual(loaded.configuration.computeUnits, opened.configuredHardware.computeUnits)
            XCTAssertEqual(try Data(contentsOf: receipt), bytes)
        }
        let sibling = try await store.install(.fourPlayer, from: fixtures)
        XCTAssertNil(try store.remove(item))
        XCTAssertThrowsError(try store.open(.threePlayer))
        XCTAssertEqual(store.status(sibling), .installed(version: "2613"))
        XCTAssertEqual(try store.preferences().hardware, .cpuAndGPU)
        XCTAssertEqual(store.status(item), .notInstalled)
        XCTAssertEqual(try store.open(.fourPlayer).descriptor, sibling)
    }

    func testVerifiedReceiptSurvivesCacheLossAndCorruptionDoesNotMutateSibling() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try MiaiModelStore(directory: c.directory)
        try await store.refreshCatalog(from: fixtures)
        let fp = try await expectModelOperation("Install a recoverable model receipt") {
            try await store.install(.threePlayer, from: fixtures)
        }
        let sibling = try await store.install(.fourPlayer, from: fixtures)
        try Data([0, 1]).write(to: store.cacheURL, options: .atomic)
        let fresh = try MiaiModelStore(directory: c.directory)
        XCTAssertEqual(fresh.cachedCatalog?.revision, 2)
        XCTAssertEqual(try fresh.open(.threePlayer).descriptor, fp)
        let active = c.directory.appendingPathComponent(fp.id + "/active")
        let notice = active.appendingPathComponent("NOTICE.txt")
        try Data([9]).write(to: notice)
        XCTAssertEqual(fresh.status(fp), .damaged)
        XCTAssertThrowsError(try fresh.open(.threePlayer)) {
            XCTAssertEqual($0 as? MiaiError, .damaged)
        }
        XCTAssertEqual(try fresh.open(.fourPlayer).descriptor, sibling)
        try await fresh.install(fp, from: fixtures)
        XCTAssertEqual(try fresh.open(.threePlayer).descriptor, fp)
        try Data([7]).write(to: active.appendingPathComponent("personal"))
        XCTAssertEqual(fresh.status(fp), .damaged)
        try await fresh.install(fp, from: fixtures)
        let parent = active.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        let backup = try XCTUnwrap(files.first { $0.hasPrefix("Preserved-") })
        XCTAssertEqual(try Data(contentsOf: parent.appendingPathComponent(backup + "/personal")), Data([7]))
        XCTAssertEqual(fresh.status(fp), .installed(version: fp.version))
        try Data([8]).write(to: active.appendingPathComponent("Network.mlmodelc/notes"))
        XCTAssertEqual(fresh.status(fp), .damaged)
        let removed = try XCTUnwrap(fresh.remove(fp))
        XCTAssertEqual(try Data(contentsOf: removed.appendingPathComponent("Network.mlmodelc/notes")), Data([8]))
        XCTAssertEqual(fresh.status(fp), .notInstalled)
        XCTAssertEqual(fresh.status(sibling), .installed(version: sibling.version))
    }

    func testDelistedOrUpdatedAndUnreadableReceiptCanBeRemovedSafely() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let assets = try JSONDecoder().decode(MiaiCatalog.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("catalog.json")))
        let item = try XCTUnwrap(assets.models.first { $0.modelID == "3p" })
        let fs = FileManager.default
        _ = try store.accept(c.signed([item]))
        try await store.install(item, from: fixtures)
        _ = try store.accept(c.signed([c.item(version: "2614")], 2))
        XCTAssertEqual(store.status(item), .installed(version: "2613"))
        XCTAssertNil(try store.remove(item))
        XCTAssertEqual(store.status(item), .notInstalled)
        var another = try XCTUnwrap(assets.models.first { $0.modelID == "4p" })
        another.displayName = "Four"
        another.source = another.info.source
        another.players = 4
        _ = try store.accept(c.signed([another], 3))
        try await store.install(another, from: fixtures)
        _ = try store.accept(c.signed([c.item("future")], 4))
        XCTAssertEqual(try store.open(.fourPlayer).descriptor, another)
        let current = c.directory.appendingPathComponent(another.id + "/active")
        try fs.removeItem(at: current.appendingPathComponent("receipt.json"))
        XCTAssertEqual(store.unlistedModelIDs, ["4p"])
        XCTAssertThrowsError(try store.removeLocal(modelID: "../4p"))
        let retained = try XCTUnwrap(store.removeLocal(modelID: "4p"))
        XCTAssertTrue(fs.fileExists(atPath: retained.appendingPathComponent("Network.mlmodelc").path))
        XCTAssertTrue(store.unlistedModelIDs.isEmpty)
        XCTAssertEqual(store.cachedCatalog?.revision, 4)
    }

    func testRetiringOlderInstalledVersionFromNewListing() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let assets = try JSONDecoder().decode(MiaiCatalog.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("catalog.json")))
        let old = try XCTUnwrap(assets.models.first { $0.modelID == "3p" })
        _ = try store.accept(c.signed([old]))
        try await store.install(old, from: fixtures)
        let future = c.item(version: "2614")
        _ = try store.accept(c.signed([future], 2))
        XCTAssertEqual(store.status(future), .updateAvailable(installed: "2613", available: "2614"))
        XCTAssertNil(try store.remove(future))
        XCTAssertEqual(store.status(future), .notInstalled)
    }

    func testChangedCatalogDuringCompileCannotActivateStaleSelection() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let assets = try JSONDecoder().decode(MiaiCatalog.self,
                                               from: Data(contentsOf: fixtures.appendingPathComponent("catalog.json")))
        let item = try XCTUnwrap(assets.models.first)
        _ = try store.accept(c.signed([item]))
        let replacement = try c.signed([c.item("new-family")], 2)
        await expectFailure(.catalogChanged) {
            try await store.install(item, from: fixtures) { progress in
                if progress == .validating { _ = try? store.accept(replacement) }
            }
        }
        XCTAssertEqual(store.cachedCatalog?.revision, 2)
        XCTAssertEqual(store.status(item), .notInstalled)
        let parent = c.directory.appendingPathComponent(item.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [".miai"])
    }
}
