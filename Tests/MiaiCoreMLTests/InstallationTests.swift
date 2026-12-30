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

    func testAutomaticReusesOneCopyThenPrefersReferenceAndRemovesIndependently() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try MiaiModelStore(directory: c.directory)
        let catalog = try await store.refreshCatalog(from: fixtures)
        XCTAssertEqual(catalog.models.count, 6)
        XCTAssertEqual(try store.resolve(.threePlayer).precision, .fp32)
        let mixed = try await store.install(.threePlayer, precision: .mixed, from: fixtures)
        XCTAssertEqual(try store.resolve(.threePlayer).precision, .mixed)
        let absent = c.directory.appendingPathComponent("absent")
        let cached = try await store.install(.threePlayer, from: absent)
        XCTAssertEqual(cached, mixed)
        XCTAssertEqual(try store.open(.threePlayer).descriptor, mixed)
        XCTAssertThrowsError(try store.open(.threePlayer, preferences: .init(precision: .fp32))) {
            XCTAssertEqual($0 as? MiaiError, .notInstalled)
        }
        let precise = try await store.install(.threePlayer, precision: .fp32, from: fixtures)
        XCTAssertEqual(try store.resolve(.threePlayer), precise)
        try store.savePreferences(.init(precision: .mixed, hardware: .cpuOnly))
        XCTAssertEqual(try store.open(.threePlayer).descriptor.precision, .mixed)
        XCTAssertEqual(try store.open(.threePlayer).configuredHardware, .cpuOnly)
        try store.remove(mixed)
        XCTAssertThrowsError(try store.open(.threePlayer))
        XCTAssertEqual(store.status(precise), .installed(version: "2613"))
        XCTAssertEqual(try store.preferences().precision, .mixed)
        try store.remove(precise)
        XCTAssertEqual(store.status(precise), .notInstalled)
    }

    func testVerifiedReceiptSurvivesCacheLossAndCorruptionDoesNotMutateSibling() async throws {
        let fixtures = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try MiaiModelStore(directory: c.directory)
        try await store.refreshCatalog(from: fixtures)
        let fp = try await store.install(.threePlayer, precision: .fp32, from: fixtures)
        let mixed = try await store.install(.threePlayer, precision: .mixed, from: fixtures)
        try Data([0, 1]).write(to: store.cacheURL, options: .atomic)
        let fresh = try MiaiModelStore(directory: c.directory)
        XCTAssertEqual(fresh.cachedCatalog?.revision, 1)
        XCTAssertEqual(try fresh.open(.threePlayer).descriptor, fp)
        let active = c.directory.appendingPathComponent(fp.id + "/active")
        let notice = active.appendingPathComponent("NOTICE.txt")
        try Data([9]).write(to: notice)
        XCTAssertThrowsError(try fresh.open(.threePlayer, preferences: .init(precision: .fp32))) {
            XCTAssertEqual($0 as? MiaiError, .damaged)
        }
        XCTAssertEqual(try fresh.open(.threePlayer).descriptor, mixed)
        try await fresh.install(fp, from: fixtures)
        XCTAssertEqual(try fresh.open(.threePlayer).descriptor, fp)
        try Data([7]).write(to: active.appendingPathComponent("not-a-model"))
        XCTAssertThrowsError(try fresh.remove(fp)) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
        await expectFailure(.unsafeDirectory) { try await fresh.install(fp, from: fixtures) }
        XCTAssertEqual(try Data(contentsOf: active.appendingPathComponent("not-a-model")), Data([7]))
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
