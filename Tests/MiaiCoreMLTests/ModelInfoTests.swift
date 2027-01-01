import CryptoKit
import Foundation
import XCTest
@testable import MiaiCoreML

final class ModelInfoTests: XCTestCase {
    func testSignedNamesSourceAndTable() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let original = c.item()
        let model = c.item("family-B", variant: .fourPlayerH)
        XCTAssertNotEqual(original.info.id, model.info.id)
        XCTAssertEqual(model.info.id, "family-B")
        XCTAssertEqual(model.info.title, "Test family-B · 2613")
        XCTAssertEqual(model.info.players, 4)
        XCTAssertEqual(model.info.source.name, "Test")
        XCTAssertEqual(model.info.source.url.absoluteString, "https://github.com/nanomena/mikiri")
        var old = original
        old.displayName = nil
        old.players = nil
        old.source = nil
        XCTAssertTrue(old.legacy)
        XCTAssertEqual(old.info.title, "Miai 3p · 2613")
        XCTAssertEqual(old.info.source.name, "Miai Mahjong by nanomena")
        XCTAssertEqual(old.info.source.url.absoluteString, "https://github.com/nanomena/mikiri/releases/tag/v2613")
        XCTAssertTrue(old.sameAsset(as: original))
        XCTAssertFalse(model.sameAsset(as: original))
        XCTAssertFalse(c.item(version: "2614").sameAsset(as: original))
        XCTAssertFalse(c.item(bytes: 1025).sameAsset(as: original))
        XCTAssertFalse(c.item(digest: String(repeating: "b", count: 64)).sameAsset(as: original))
        XCTAssertEqual(try store.accept(c.signed([old], 2)).revision, 2)
        func invalid(_ item: MiaiDownload, revision: UInt64 = 3, line: UInt = #line) throws {
            let envelope = try c.signed([item], revision)
            XCTAssertThrowsError(try store.accept(envelope), line: line) {
                XCTAssertEqual($0 as? MiaiError, .invalidCatalog, line: line)
            }
            XCTAssertEqual(store.cachedCatalog?.revision, 2, line: line)
        }
        try invalid(old)
        for value in ["", "\t", " padded", "trailing ", "a\nb", "a\u{202e}b", "a\u{2066}b",
                      String(repeating: "a", count: 97), String(repeating: "a\u{301}", count: 96)
                      + "\u{301}" + String(repeating: "\u{301}", count: 49)] {
            var test = original
            test.displayName = value
            try invalid(test)
        }
        for value in [nil, 4] as [Int?] {
            var test = original
            test.players = value
            try invalid(test)
        }
        var test = original
        test.source = nil
        try invalid(test)
        test = original
        test.displayName = nil
        try invalid(test)
        test = old
        test.source = model.source
        try invalid(test, revision: 2)
        test = old
        test.players = 3
        try invalid(test, revision: 2)
        test = old
        test.displayName = "Pretend"
        try invalid(test, revision: 2)
        for url in ["file:///tmp", "http://github.com/x", "https://github.com.fake.test", "https://example.com/",
                    "https://x@github.com/", "https://:secret@github.com/", "https://github.com:8443/a",
                    "https://github.com/?redirect=elsewhere", "https://github.com/#bad", "https://github.com/" +
                    String(repeating: "a", count: 512)] {
            test = original
            test.source = MiaiSource(name: "Miai", url: try XCTUnwrap(URL(string: url)))
            try invalid(test)
        }
        test.source = MiaiSource(name: "\n", url: model.info.source.url)
        try invalid(test)
        var good = original
        good.displayName = String(repeating: "🀄", count: 96)
        good.source = MiaiSource(name: "Miai", url: try XCTUnwrap(URL(string: "https://riichi.miai.moe/")))
        let signed = try c.signed([good, model], 3)
        let tampered = try c.signed([test, model], 3)
        XCTAssertThrowsError(try store.accept(.init(payload: tampered.payload, signature: signed.signature))) {
            XCTAssertEqual($0 as? MiaiError, .invalidSignature)
        }
        XCTAssertEqual(try store.accept(signed).revision, 3)
        XCTAssertEqual(try c.store.downloads.map(\.info), [good.info, model.info])
        XCTAssertThrowsError(try store.accept(c.signed([old], 2)))
    }

    func testRenameReusesBytesAndKeepsLoadedIdentity() async throws {
        let source = try fixtureDirectory()
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let file = source.appendingPathComponent("catalog.json")
        let catalog = try JSONDecoder().decode(MiaiCatalog.self, from: Data(contentsOf: file))
        let old = try XCTUnwrap(catalog.models.first { $0.modelID == "3p" })
        let prior = try c.signed([old], 2)
        XCTAssertEqual(try store.accept(prior).revision, 2)
        _ = try await expectModelOperation("Install the signed model before renaming it") {
            try await store.install(old, from: source)
        }
        XCTAssertEqual(store.status(old), .installed(version: old.version))
        let original = try store.open(.threePlayer)
        let path = c.directory.appendingPathComponent(old.id + "/active/receipt.json")
        let before = try Data(contentsOf: path)
        var renamed = old
        renamed.displayName = "Study East"
        renamed.source = MiaiSource(name: "Miai Studio", url: old.info.source.url)
        renamed.players = 3
        let latest = try c.signed([renamed], 3)
        XCTAssertEqual(try store.accept(latest).revision, 3)
        let current = store.inspect(renamed)
        XCTAssertEqual(current.installed, renamed)
        XCTAssertEqual(current.status, .installed(version: old.version))
        XCTAssertEqual(try store.open(.threePlayer).descriptor.info.title, "Study East · 2613")
        XCTAssertEqual(original.descriptor.info.title, "Miai 3p · 2613")
        try original.smokeTest()
        let missing = c.directory.appendingPathComponent("absent")
        _ = try await expectModelOperation("Reuse the installed bytes after a rename") {
            try await store.install(renamed, from: missing)
        }
        XCTAssertEqual(try Data(contentsOf: path), before)
        var forged = renamed
        forged.displayName = "Faked"
        XCTAssertEqual(store.inspect(forged).installed, old)
        do {
            try await store.install(renamed, from: missing, redownload: true)
            XCTFail("Forced acquisition was skipped")
        } catch { XCTAssertEqual(try Data(contentsOf: path), before) }
        try await store.install(renamed, from: source, redownload: true)
        let after = try Data(contentsOf: path)
        XCTAssertNotEqual(after, before)
        let receipt = try JSONDecoder().decode(Receipt.self, from: after)
        XCTAssertEqual(receipt.download, renamed)
        try FileManager.default.removeItem(at: store.cacheURL)
        let offline = try c.store
        XCTAssertEqual(offline.downloads, [renamed])
        XCTAssertEqual(try offline.open(.threePlayer).descriptor.info.source.name, "Miai Studio")
        func replaceReceipt(_ data: MiaiDownload) throws {
            let modified = Receipt(download: data, source: latest, files: receipt.files)
            try JSONEncoder().encode(modified).write(to: path, options: .atomic)
        }
        try replaceReceipt(forged)
        XCTAssertEqual(store.status(renamed), .damaged)
        XCTAssertTrue(store.downloads.isEmpty)
        var wrong = c.item()
        wrong.displayName = nil
        wrong.source = nil
        wrong.players = nil
        try replaceReceipt(wrong)
        XCTAssertEqual(store.status(renamed), .damaged)
        try replaceReceipt(old) // 0.1.1 strips new fields, the signed bytes still authenticate them.
        XCTAssertEqual(offline.downloads, [renamed])
        XCTAssertEqual(try offline.open(.threePlayer).descriptor, renamed)
        var future = c.item(version: "2614")
        future.displayName = "Study South"
        _ = try offline.accept(c.signed([future], 4))
        let pending = offline.inspect(future)
        XCTAssertEqual(pending.status, .updateAvailable(installed: "2613", available: "2614"))
        XCTAssertEqual(pending.installed, renamed)
        XCTAssertEqual(try offline.open(.threePlayer).descriptor, renamed)
        XCTAssertEqual(try offline.resolve(.threePlayer), future)
        XCTAssertEqual(try c.store.inspect(future).installed?.info.title, "Study East · 2613")
    }
}
