import CoreML
import Foundation
import XCTest
@testable import MiaiCoreML

final class ProtocolTests: XCTestCase {
    func testLayoutsAndVersionConstraints() throws {
        for (v, players, keys, slots, actions, vocabulary, physical) in [
            (MiaiVariant.threePlayer, 3, 31, 60, 409, 1265, 29),
            (.fourPlayer, 4, 39, 72, 684, 1451, 37),
            (.fourPlayerH, 4, 39, 72, 684, 1451, 37)
        ] {
            XCTAssertEqual([v.players, v.keys, v.slots, v.actions, v.vocabulary, v.physicalTiles],
                           [players, keys, slots, actions, vocabulary, physical])
            XCTAssertEqual(v.inputShapes["history"], [12, keys * 2, 127, 64])
            XCTAssertEqual(v.inputShapes["cells"], [keys, slots])
            XCTAssertEqual(v.outputShapes["delta"], [12, keys * 2, 64])
            XCTAssertEqual(v.outputShapes["danger"], [physical, players - 1, 7])
            XCTAssertEqual(v.outputShapes["endings"], [actions, 32])
            XCTAssertEqual(v.outputShapes["policy"], [actions])
        }
        let c = TestCatalog()
        defer { c.clean() }
        let a = c.item()
        let b = c.item("new-model")
        let store = try c.store
        let first = try c.signed([a, b], sdk: "0.0.9")
        XCTAssertEqual(try store.accept(first).models, [a, b])
        XCTAssertEqual(try store.accept(first).models, [a, b])
        XCTAssertEqual(try store.resolve(.threePlayer), a)
        XCTAssertEqual(try store.resolve(modelID: "new-model"), b)
        XCTAssertEqual(try store.resolve(.threePlayer), a)
        XCTAssertThrowsError(try store.resolve(modelID: "not-here")) { XCTAssertEqual($0 as? MiaiError, .invalidCatalog) }
        for item in [
            c.item("3P"),
            c.item(variant: .fourPlayer),
            c.item(version: "2614"),
            c.item(checkpoint: String(repeating: "1", count: 64))
        ] {
            XCTAssertThrowsError(try store.accept(c.signed([a, item], 2)))
        }
        for item in [c.item("3P"), c.item("new-id", version: "0004"), c.item("new-id", version: "0"),
                     c.item("foreign", checkpoint: String(repeating: "Z", count: 64))] {
            XCTAssertThrowsError(try store.accept(c.signed([item], 2)))
        }
        for version in ["0.2.2", "1.0.0", "1.2", "0.01.0", "x.y.z", "0.-1.0", "0.0.0.0"] {
            XCTAssertThrowsError(try store.accept(c.signed([a], 2, sdk: version)))
        }
        XCTAssertEqual(store.cachedCatalog?.revision, 1)
        _ = try store.accept(c.signed([b], 2))
        XCTAssertEqual(store.downloads, [b])
        XCTAssertEqual(try store.resolve(modelID: "new-model"), b)
        XCTAssertThrowsError(try store.resolve(.threePlayer))
        XCTAssertEqual(MiaiCatalog.endpoint.absoluteString,
                       "https://raw.githubusercontent.com/Sunalamye/MiaiCoreML/main/catalog/")
    }

    func testReadBothLocalCatalogNamesAndRefuseInvalidInput() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let fs = FileManager.default
        let mirror = c.directory.appendingPathComponent("mirror")
        try fs.createDirectory(at: mirror, withIntermediateDirectories: true)
        let source = try c.signed([c.item()])
        let named = mirror.appendingPathComponent("v1.json")
        let snapshot = mirror.appendingPathComponent("catalog.json")
        let signature = mirror.appendingPathComponent("v1.sig")
        try source.payload.write(to: snapshot)
        try source.signature.base64EncodedData().write(to: signature)
        _ = try await expectModelOperation("Read the signed local catalog") { try await store.refreshCatalog(from: mirror) }
        XCTAssertEqual(store.cachedCatalog?.revision, 1)
        try fs.moveItem(at: snapshot, to: named)
        _ = try await expectModelOperation("Read the signed local catalog") { try await store.refreshCatalog(from: mirror) }
        XCTAssertEqual(store.downloads, [c.item()])
        let before = try Data(contentsOf: store.cacheURL)
        for data in [Data("not-base64".utf8), Data(repeating: 65, count: 129),
                     Data(repeating: 0, count: 64).base64EncodedData()] {
            try data.write(to: signature)
            do {
                try await store.refreshCatalog(from: mirror)
                XCTFail("Invalid signature passed")
            } catch { XCTAssertTrue(error as? MiaiError == .invalidSignature || error as? MiaiError == .invalidCatalog) }
            XCTAssertEqual(try Data(contentsOf: store.cacheURL), before)
        }
        try source.signature.base64EncodedData().write(to: signature)
        try fs.moveItem(at: named, to: snapshot)
        try fs.createSymbolicLink(at: named, withDestinationURL: snapshot)
        do {
            try await store.refreshCatalog(from: mirror)
            XCTFail("Symlink accepted")
        } catch { XCTAssertEqual(error as? MiaiError, .invalidCatalog) }
    }

    func testRedirectBoundaries() throws {
        let policy = CatalogTransport()
        let item = TestCatalog().item()
        let good = URL(string: "https://objects.githubusercontent.com:443/asset")!
        XCTAssertTrue(policy.allowsRedirect(good, original: item.url))
        XCTAssertFalse(policy.acceptsResponse(nil, original: item.url))
        XCTAssertTrue(policy.acceptsResponse(item.url, original: item.url))
        XCTAssertTrue(policy.acceptsResponse(good, original: item.url))
        XCTAssertFalse(policy.acceptsResponse(URL(string: "https://github.com/other"), original: item.url))
        XCTAssertFalse(policy.acceptsResponse(URL(string: "https://example.invalid/a"), original: item.url))
        for value in ["https://example.com/a", "http://github.com/a", "file:///tmp/foo"] {
            XCTAssertFalse(policy.allowsRedirect(good, original: URL(string: value)!))
        }
        for value in ["https://x:y@objects.githubusercontent.com/t", "https://example.invalid/file",
                      "https://objects.githubusercontent.com:4431/asset"] {
            XCTAssertFalse(policy.allowsRedirect(URL(string: value)!, original: item.url))
        }
    }

    func testRedirectTransferLimitsCancelEarlyAndKeepErrorCause() throws {
        final class Events: @unchecked Sendable {
            let lock = NSLock()
            var phases = [MiaiProgress]()
            func record(_ step: MiaiProgress) { lock.withLock { phases.append(step) } }
        }
        let session = CatalogTransport.session()
        defer { session.invalidateAndCancel() }
        let item = TestCatalog().item()
        for (written, expected, exceeds) in [(0, -1, false), (1, 123, false), (123, 123, false),
                                             (124, -1, true), (1, 124, true), (124, 124, true)] {
            let events = Events()
            let delegate = DownloadProgress(limit: 123, notify: { events.record($0) }, transport: .init())
            let suspended = session.downloadTask(with: item.url)
            defer { suspended.cancel() }
            XCTAssertFalse(delegate.exceeded)
            delegate.urlSession(session, downloadTask: suspended, didWriteData: 1, totalBytesWritten: Int64(written),
                                totalBytesExpectedToWrite: Int64(expected))
            XCTAssertEqual(delegate.exceeded, exceeds)
            if exceeds {
                XCTAssertTrue([.canceling, .completed].contains(suspended.state))
                XCTAssertTrue(events.phases.isEmpty)
                do {
                    try delegate.rethrowTransfer(URLError(.cancelled))
                } catch {
                    XCTAssertEqual(error as? MiaiError, .sizeMismatch)
                }
            } else {
                XCTAssertEqual(suspended.state, .suspended)
                XCTAssertEqual(events.phases, [.downloading(received: Int64(written), total: 123)])
                do {
                    try delegate.rethrowTransfer(URLError(.networkConnectionLost))
                } catch {
                    XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
                }
            }
        }
    }

    func testSignedReceiptsMatchingHashAndShapeButInvalidPrediction() throws {
        guard let seed = ProcessInfo.processInfo.environment["MIAI_SEED"] else {
            throw XCTSkip("Set MIAI_SEED to a disposable preinstalled store.")
        }
        let source = URL(fileURLWithPath: seed)
        let item = try MiaiModelStore(directory: source).resolve(.threePlayer)
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let catalog = try c.signed([item])
        XCTAssertEqual(try store.accept(catalog).models, [item])
        let folder = c.directory.appendingPathComponent(item.id)
        try FileManager.default.copyItem(at: source.appendingPathComponent(item.id), to: folder)
        let active = folder.appendingPathComponent("active")
        let network = active.appendingPathComponent("Network.mlmodelc")
        // In a private copy, poison the first FP32 embedding tensor. Regenerate
        // the inventory to isolate the prediction check from file integrity.
        let url = network.appendingPathComponent("weights/weight.bin")
        var data = try Data(contentsOf: url)
        let (size, offset) = data.withUnsafeBytes { raw in
            (Int(raw.loadUnaligned(fromByteOffset: 72, as: UInt64.self)),
             Int(raw.loadUnaligned(fromByteOffset: 80, as: UInt64.self)))
        }
        XCTAssertEqual(Array(data[64..<72]), [239, 190, 173, 222, 2, 0, 0, 0])
        guard offset == 128, size > 0, size <= data.count - offset, size % 4 == 0 else {
            return XCTFail("Expected a 2613 embedding tensor in the private fixture")
        }
        let samples = Array(repeating: Float.nan, count: size / 4)
        samples.withUnsafeBytes { data.replaceSubrange(offset..<(offset + size), with: $0) }
        try data.write(to: url, options: .atomic)
        XCTAssertNoThrow(try Receipt.inventory(active), "Read intact files before checking predictions")
        let receipt = try Receipt(download: item, source: catalog, files: Receipt.inventory(active))
        try JSONEncoder().encode(receipt).write(to: active.appendingPathComponent("receipt.json"), options: .atomic)
        XCTAssertNoThrow(try receipt.check(in: active))
        let candidate = try MiaiModel(compiled: network, descriptor: item, hardware: .cpuOnly)
        XCTAssertThrowsError(try candidate.smokeTest()) { XCTAssertEqual($0 as? MiaiError, .invalidOutput) }
        XCTAssertThrowsError(try store.open(.threePlayer, preferences: .init(hardware: .cpuOnly))) {
            XCTAssertEqual($0 as? MiaiError, .invalidOutput)
        }
        XCTAssertEqual(store.status(item), .damaged)
    }

    func testSignedReceiptsUnionOrderingAndRevisionRecovery() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let fs = FileManager.default
        let store = try c.store
        let first = c.item("alpha")
        let other = c.item("beta")
        let recent = c.item("current")
        let old = try c.signed([first, other], 1)
        XCTAssertEqual(try store.accept(old).revision, 1)
        // A tiny mock installation exercises only store metadata. Real compiled
        // networks have their own integration tests and are never loaded here.
        for file in [other, first] {
            let parent = c.directory.appendingPathComponent(file.id)
            let active = parent.appendingPathComponent("active")
            let network = active.appendingPathComponent("Network.mlmodelc")
            try fs.createDirectory(at: network, withIntermediateDirectories: true)
            try Data(file.id.utf8).write(to: parent.appendingPathComponent(".miai"))
            try Data(file.id.utf8).write(to: active.appendingPathComponent(".miai"))
            for name in ["NOTICE.txt", "MODEL-LICENSE.txt"] {
                try Data([2]).write(to: active.appendingPathComponent(name))
            }
            let blob = network.appendingPathComponent("weights")
            try Data([1, 4, 9]).write(to: blob)
            XCTAssertNoThrow(try Receipt.inventory(active), "Valid installation manifest")
            let record = try Receipt(download: file, source: old, files: Receipt.inventory(active))
            XCTAssertEqual(Set(record.files.keys), [".miai", "Network.mlmodelc/weights", "NOTICE.txt", "MODEL-LICENSE.txt"])
            let path = active.appendingPathComponent("receipt.json")
            try JSONEncoder().encode(record).write(to: path)
            XCTAssertNoThrow(try record.check(in: active))
            let unexpected = network.appendingPathComponent("empty-user-folder")
            try fs.createDirectory(at: unexpected, withIntermediateDirectories: false)
            XCTAssertThrowsError(try record.check(in: active))
            let changed = try Receipt.inventory(active)
            XCTAssertEqual(changed["Network.mlmodelc/empty-user-folder/"], "directory")
            try fs.removeItem(at: unexpected)
            XCTAssertNoThrow(try record.check(in: active))
            try Data([0, 1]).write(to: blob)
            XCTAssertThrowsError(try record.check(in: active))
            try Data([1, 4, 9]).write(to: blob)
            XCTAssertEqual(store.status(file), .damaged) // a hash-matching mock is not a runnable network
        }
        XCTAssertEqual(store.localReceipts().map(\.download), [first, other])
        XCTAssertEqual(store.downloads, [first, other])
        let next = try c.signed([recent], 3)
        XCTAssertEqual(try store.accept(next).revision, 3)
        XCTAssertEqual(store.downloads, [recent, first, other])
        XCTAssertEqual(store.cachedCatalog?.revision, 3)
        XCTAssertThrowsError(try store.accept(c.signed([first], 2)))
        try fs.removeItem(at: store.cacheURL)
        XCTAssertEqual(store.cachedCatalog?.revision, 1)
        XCTAssertEqual(store.downloads, [first, other])
        XCTAssertNoThrow(try store.remove(first))
        XCTAssertEqual(store.status(first), .notInstalled)
        XCTAssertEqual(store.status(other), .damaged)
        let folder = c.directory.appendingPathComponent(other.id + "/active")
        try fs.removeItem(at: folder.appendingPathComponent("receipt.json"))
        XCTAssertTrue(store.localReceipts().isEmpty)
        XCTAssertEqual(store.status(other), .damaged)
    }

    func testInterruptedDirectoryCleanupDoesNotEraseForeignWork() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let fs = FileManager.default
        let item = c.item()
        XCTAssertEqual(try store.accept(c.signed([item])).models, [item])
        let parent = c.directory.appendingPathComponent(item.id)
        let work = parent.appendingPathComponent(".miai-job-" + UUID().uuidString)
        let personal = parent.appendingPathComponent(".miai-job-my-files")
        let download = work.appendingPathComponent("download.aar")
        try fs.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(item.id.utf8).write(to: parent.appendingPathComponent(".miai"))
        try Data(work.lastPathComponent.utf8).write(to: work.appendingPathComponent(".miai"))
        try Data([7]).write(to: download)
        try fs.createDirectory(at: personal, withIntermediateDirectories: false)
        XCTAssertNoThrow(try store.remove(item))
        XCTAssertFalse(fs.fileExists(atPath: work.path))
        XCTAssertTrue(fs.fileExists(atPath: personal.path))
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        let foreign = work.appendingPathComponent("notes")
        try Data([2]).write(to: foreign)
        try Data([3]).write(to: download)
        XCTAssertNoThrow(try store.remove(item))
        XCTAssertEqual(try Data(contentsOf: foreign), Data([2]))
        try fs.removeItem(at: foreign)
        XCTAssertNoThrow(try store.remove(item))
        XCTAssertEqual(try Data(contentsOf: download), Data([3]))
        for name in ["candidate/notes", "retired/notes", "unrelated", "candidate/Model.mlpackage/notes",
                     "candidate/Network.mlmodelc/notes"] {
            let job = parent.appendingPathComponent(".miai-job-" + UUID().uuidString)
            let privateFile = job.appendingPathComponent(name)
            try fs.createDirectory(at: privateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([7]).write(to: privateFile)
            try Data(job.lastPathComponent.utf8).write(to: job.appendingPathComponent(".miai"))
            XCTAssertNoThrow(try store.remove(item))
            XCTAssertFalse(fs.fileExists(atPath: job.path))
            let saved = try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("Preserved-") }
            let backup = try XCTUnwrap(saved.first {
                (try? Data(contentsOf: $0.appendingPathComponent(".miai"))) == Data(job.lastPathComponent.utf8)
            })
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(name)), Data([7]))
        }
        let partial = parent.appendingPathComponent(".miai-job-" + UUID().uuidString)
        let candidate = partial.appendingPathComponent("candidate/Model.mlpackage")
        try fs.createDirectory(at: candidate, withIntermediateDirectories: true)
        try Data([8]).write(to: candidate.appendingPathComponent("Manifest.json"))
        try Data(partial.lastPathComponent.utf8).write(to: partial.appendingPathComponent(".miai"))
        XCTAssertNoThrow(try store.remove(item))
        XCTAssertFalse(fs.fileExists(atPath: partial.path))
        XCTAssertTrue(fs.fileExists(atPath: personal.path))
        let kept = try fs.contentsOfDirectory(atPath: parent.path).filter { $0.hasPrefix("Preserved-") }
        XCTAssertEqual(kept.count, 5)
    }
}
