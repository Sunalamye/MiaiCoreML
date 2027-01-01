import CoreML
import Foundation
import XCTest
@testable import MiaiCoreML

/// A throwaway signing key and synthetic next-version metadata keep this
/// transaction independent of the public signing key and GitHub.
final class UpdateTests: XCTestCase {
    func testFailedCancelledAndSuccessfulUpdateWithNoSDKChange() async throws {
        let release = try fixtureDirectory()
        guard let testURL = ProcessInfo.processInfo.environment["MIAI_UPDATE_FIXTURE"] else {
            throw XCTSkip("Set MIAI_UPDATE_FIXTURE to the temporary version-bumped archive.")
        }
        let nextFile = URL(fileURLWithPath: testURL)
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let catalog = try JSONDecoder().decode(MiaiCatalog.self,
                                               from: Data(contentsOf: release.appendingPathComponent("catalog.json")))
        let old = try XCTUnwrap(catalog.models.first { $0.modelID == "3p" && $0.precision == .fp32 })
        let oldCatalog = try c.signed([old], 1)
        _ = try store.accept(oldCatalog)
        _ = try await expectModelOperation("Install the initial release") { try await store.install(old, from: release) }
        XCTAssertEqual(store.status(old), .installed(version: old.version))
        let original = try store.open(.threePlayer, preferences: .init(hardware: .cpuOnly))
        let reload = try XCTUnwrap(original.reloadCPU)
        XCTAssertEqual(try reload().configuration.computeUnits, .cpuOnly)
        let future = try c.item(version: "2614", digest: MiaiDownload.digest(nextFile),
                                bytes: Int64(nextFile.resourceValues(forKeys: [.fileSizeKey]).fileSize!),
                                checkpoint: old.checkpointSHA256)
        let parent = c.directory.appendingPathComponent(old.id)
        let active = parent.appendingPathComponent("active")
        let receipt = active.appendingPathComponent("receipt.json")
        let before = try Data(contentsOf: receipt)
        let mirror = c.directory.appendingPathComponent(future.releaseTag)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: false)
        let file = mirror.appendingPathComponent(future.filename)
        _ = try store.accept(c.signed([future], 2))
        XCTAssertEqual(store.status(future), .updateAvailable(installed: "2613", available: "2614"))
        try FileManager.default.copyItem(at: nextFile, to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: 0, count: 40))
        try handle.close()
        do {
            try await store.install(future, from: mirror)
            XCTFail("Accepted corrupted archive")
        } catch { XCTAssertEqual(error as? MiaiError, .badDigest) }
        XCTAssertEqual(try Data(contentsOf: receipt), before)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: nextFile, to: file)

        for phase in [MiaiProgress.verifying, .compiling, .validating] {
            let task = Task {
                try await store.install(future, from: mirror) { value in
                    if value == phase { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await task.value
                XCTFail("Cancelled update was committed")
            } catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(try Data(contentsOf: receipt), before)
            XCTAssertEqual(try store.open(.threePlayer).descriptor, old)
            let contents = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            XCTAssertEqual(Set(contents), ["active", ".miai"])
        }

        // The archive digest is trusted here, but the network metadata disagrees.
        let incompatible = c.item(version: "2614", digest: future.sha256, bytes: future.byteCount)
        _ = try store.accept(c.signed([incompatible], 3))
        do {
            try await store.install(incompatible, from: mirror)
            XCTFail("Accepted incompatible network")
        } catch { XCTAssertEqual(error as? MiaiError, .wrongModel) }
        XCTAssertEqual(try Data(contentsOf: receipt), before)

        _ = try store.accept(c.signed([future], 4))
        _ = try await expectModelOperation("Activate the verified update") { try await store.install(future, from: mirror) }
        XCTAssertEqual(try store.open(.threePlayer).descriptor, future)
        XCTAssertNotEqual(try Data(contentsOf: receipt), before)
        XCTAssertEqual(store.status(future), .installed(version: "2614"))
        try original.smokeTest()
        XCTAssertThrowsError(try reload().configuration.computeUnits) {
            XCTAssertEqual($0 as? MiaiError, .wrongModel)
        }
        try FileManager.default.removeItem(at: store.cacheURL)
        let relaunched = try c.store
        XCTAssertEqual(relaunched.cachedCatalog?.revision, 4)
        XCTAssertThrowsError(try relaunched.accept(oldCatalog)) { XCTAssertEqual($0 as? MiaiError, .staleCatalog) }
        XCTAssertEqual(try relaunched.open(.threePlayer).descriptor, future)

        // Simulate a second, compatible model family from a new release.
        let another = c.item("candidate", version: "2614", digest: future.sha256,
                             bytes: future.byteCount, checkpoint: old.checkpointSHA256)
        try FileManager.default.copyItem(at: file, to: mirror.appendingPathComponent(another.filename))
        _ = try relaunched.accept(c.signed([future, another], 5))
        XCTAssertEqual(try relaunched.resolve(modelID: "candidate"), another)
        try await relaunched.install(another, from: mirror)
        try relaunched.open(modelID: "candidate", preferences: .init(hardware: .cpuOnly)).smokeTest()
        try relaunched.remove(another)
        let removed = c.directory.appendingPathComponent(another.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: removed.path), [".miai"])
        XCTAssertEqual(relaunched.status(future), .installed(version: "2614"))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: parent.path)), ["active", ".miai"])
    }
}
