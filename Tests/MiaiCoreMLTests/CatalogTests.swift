import CoreML
import CryptoKit
import Foundation
import XCTest
@testable import MiaiCoreML

struct TestCatalog {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let signer = Curve25519.Signing.PrivateKey()

    var store: MiaiModelStore {
        get throws { try MiaiModelStore(directory: directory, key: signer.publicKey.rawRepresentation) }
    }

    func item(_ id: String = "3p", precision: MiaiPrecision = .fp32, version: String = "2613",
              contract: Int = 1, digest: String = String(repeating: "a", count: 64),
              bytes: Int64 = 1024, variant: MiaiVariant = .threePlayer,
              checkpoint: String = String(repeating: "b", count: 64)) -> MiaiDownload {
        let file = "Miai-\(id)-\(version)-\(precision.rawValue)-\(digest.prefix(12)).aar"
        return MiaiDownload(modelID: id, contract: contract, precision: precision, variant: variant,
                            version: version, filename: file, byteCount: bytes,
                            sha256: digest, checkpointSHA256: checkpoint,
                            displayName: "Test " + id, source: .init(name: "Test", url: URL(string: "https://github.com/nanomena/mikiri")!),
                            players: variant.players)
    }

    func signed(_ items: [MiaiDownload], _ revision: UInt64 = 1, schema: Int = 1,
                sdk: String = "0.1.0") throws -> SignedCatalog {
        let catalog = MiaiCatalog(schema: schema, revision: revision, minSDK: sdk, models: items)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try encoder.encode(catalog)
        return SignedCatalog(payload: payload, signature: try signer.signature(for: payload))
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }
}

final class CatalogTests: XCTestCase {
    func testRecheckDirectoryWhenLiveStoreRootIsReplaced() throws {
        let c = TestCatalog()
        let fs = FileManager.default
        let original = c.directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { c.clean(); try? fs.removeItem(at: original) }
        let store = try c.store
        let item = c.item()
        XCTAssertEqual(try store.accept(c.signed([item])).models, [item])
        XCTAssertNil(try store.savePreferences(.init(hardware: .cpuOnly)))
        let active = c.directory.appendingPathComponent(item.id).appendingPathComponent("active")
        try fs.createDirectory(at: active, withIntermediateDirectories: true)
        for path in [active, active.deletingLastPathComponent()] {
            try Data(item.id.utf8).write(to: path.appendingPathComponent(".miai"))
        }
        let notes = active.appendingPathComponent("user.txt")
        try Data([1, 2, 3]).write(to: notes)
        XCTAssertEqual(store.cachedCatalog?.models, [item])
        XCTAssertEqual(try store.preferences().hardware, .cpuOnly)

        // Reuse the same store and URL within one run loop tick.
        try fs.moveItem(at: c.directory, to: original)
        try fs.createSymbolicLink(at: c.directory, withDestinationURL: original)
        XCTAssertThrowsError(try store.checkRoot()) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
        XCTAssertNil(store.cachedCatalog)
        XCTAssertThrowsError(try store.preferences()) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
        XCTAssertThrowsError(try store.removeLocal(modelID: item.modelID))
        XCTAssertThrowsError(try store.savePreferences(.init()))
        XCTAssertEqual(try Data(contentsOf: notes), Data([1, 2, 3]))
        try fs.removeItem(at: c.directory)
        try fs.moveItem(at: original, to: c.directory)
        XCTAssertEqual(try store.preferences().hardware, .cpuOnly)
        XCTAssertEqual(store.cachedCatalog?.models, [item])
    }

    func testOfflineFirstLaunchDoesNotCreateStorage() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        XCTAssertEqual(store.downloads, [])
        XCTAssertNil(store.cachedCatalog)
        XCTAssertEqual(try store.preferences(), MiaiPreferences(hardware: .all))
        XCTAssertThrowsError(try store.open(.threePlayer)) { XCTAssertEqual($0 as? MiaiError, .missingCatalog) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.directory.path))
    }

    func testAllPreferencesSurviveReopenWithoutCatalogOrWeights() throws {
        let c = TestCatalog()
        defer { c.clean() }
        XCTAssertEqual(MiaiHardware.allCases.map(\.computeUnits), [.all, .cpuOnly, .cpuAndGPU])
        for hardware in MiaiHardware.allCases {
            let settings = MiaiPreferences(hardware: hardware)
            XCTAssertNil(try c.store.savePreferences(settings), "A valid preference needs no backup")
            XCTAssertEqual(try c.store.preferences(), settings)
            let file = c.directory.appendingPathComponent("preferences.json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Saving the default must create a preferences file")
            let encoded = try Data(contentsOf: file)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
            XCTAssertEqual(json, ["hardware": hardware.rawValue])
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: c.directory.path)
        XCTAssertEqual(files, ["preferences.json"])
    }

    func testAllPreferencesProtectInvalidFilesAndBusyWriter() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let fs = FileManager.default
        let store = try c.store
        let path = store.directory.appendingPathComponent("preferences.json")
        try fs.createDirectory(at: store.directory, withIntermediateDirectories: false)
        let data = Data("broken".utf8)
        try data.write(to: path)
        XCTAssertThrowsError(try store.preferences())
        XCTAssertEqual(try Data(contentsOf: path), data)
        let backup = try XCTUnwrap(store.savePreferences(.init(hardware: .cpuAndGPU)))
        XCTAssertEqual(try Data(contentsOf: backup), data)
        XCTAssertEqual(try store.preferences().hardware, .cpuAndGPU)
        let lease = try Lease(store.directory, exclusive: false)
        XCTAssertThrowsError(try store.savePreferences(.init(hardware: .cpuOnly))) {
            XCTAssertEqual($0 as? MiaiError, .busy)
        }
        lease.release()
        XCTAssertEqual(try store.preferences().hardware, .cpuAndGPU)
        let valid = try JSONEncoder().encode(MiaiPreferences(hardware: .cpuOnly))
        for size in [65_535, 65_536, 65_537] {
            let bytes = valid + Data(repeating: 32, count: size - valid.count)
            try bytes.write(to: path)
            if size > 65_536 {
                XCTAssertThrowsError(try store.preferences()) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
            } else {
                XCTAssertEqual(try store.preferences().hardware, .cpuOnly)
            }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
        XCTAssertThrowsError(try store.savePreferences(.init())) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
        try fs.removeItem(at: path)
        for target in [backup, store.directory.appendingPathComponent("missing")] {
            try fs.createSymbolicLink(at: path, withDestinationURL: target)
            XCTAssertThrowsError(try store.preferences()) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
            XCTAssertThrowsError(try store.savePreferences(.init())) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
            XCTAssertTrue(try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
            try fs.removeItem(at: path)
        }
        XCTAssertEqual(try Data(contentsOf: backup), data)
    }

    func testTamperBadSignatureAndKeyDoNotTouchLastGoodCache() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let valid = try c.signed([c.item()])
        XCTAssertEqual(try store.accept(valid).revision, 1)
        let prior = try Data(contentsOf: store.cacheURL)
        let different = try TestCatalog().signed([c.item()], 2)
        for changed in [SignedCatalog(payload: valid.payload + Data([10]), signature: valid.signature),
                        SignedCatalog(payload: valid.payload, signature: Data(repeating: 0, count: 64)),
                        SignedCatalog(payload: valid.payload, signature: Data()), different] {
            XCTAssertThrowsError(try store.accept(changed)) { XCTAssertEqual($0 as? MiaiError, .invalidSignature) }
            XCTAssertEqual(try Data(contentsOf: store.cacheURL), prior)
            XCTAssertEqual(try c.store.downloads, [c.item()])
        }
        XCTAssertNil(try MiaiModelStore(directory: c.directory).cachedCatalog)
    }

    func testCacheDoesNotReplaceBrokenLinksOrNonFiles() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let fs = FileManager.default
        let signed = try c.signed([c.item()])
        try fs.createDirectory(at: c.directory, withIntermediateDirectories: true)
        let target = c.directory.appendingPathComponent("other")
        for contents in [Data?.none, Data([2, 3, 5])] {
            if let contents { try contents.write(to: target) }
            try fs.createSymbolicLink(at: store.cacheURL, withDestinationURL: target)
            XCTAssertNil(store.cachedCatalog)
            XCTAssertThrowsError(try store.accept(signed)) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
            XCTAssertTrue(try store.cacheURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
            XCTAssertEqual(try? Data(contentsOf: target), contents)
            try fs.removeItem(at: store.cacheURL)
        }
        try fs.createDirectory(at: store.cacheURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.accept(signed)) { XCTAssertEqual($0 as? MiaiError, .unsafeDirectory) }
        XCTAssertTrue(try store.cacheURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        try fs.removeItem(at: store.cacheURL)
        XCTAssertEqual(try store.accept(signed).revision, 1)
        XCTAssertEqual(try store.accept(signed).revision, 1)
    }

    func testRejectsRollbackAndSameRevisionEquivocationAfterRestart() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let v2 = try c.signed([c.item()], 2)
        _ = try c.store.accept(v2)
        _ = try c.store.accept(v2)
        for change in [try c.signed([c.item()], 1), try c.signed([c.item("new")], 2)] {
            XCTAssertThrowsError(try c.store.accept(change)) { XCTAssertEqual($0 as? MiaiError, .staleCatalog) }
            XCTAssertEqual(try c.store.cachedCatalog?.revision, 2)
        }
    }

    func testSignedButMalformedOrIncompatibleCatalogIsRejectedAsAWhole() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        let ok = c.item()
        _ = try store.accept(c.signed([ok]))
        let before = try Data(contentsOf: store.cacheURL)
        let encoded = String(decoding: try c.signed([ok], 2).payload, as: UTF8.self)
        for (text, failure) in [(#"{"schema":2,"newLayout":true}"#, MiaiError.incompatibleCatalog),
                                (encoded.replacingOccurrences(of: "fp32", with: "fp64"), .invalidCatalog)] {
            let bytes = Data(text.utf8)
            let unknown = SignedCatalog(payload: bytes, signature: try c.signer.signature(for: bytes))
            XCTAssertThrowsError(try store.accept(unknown)) { XCTAssertEqual($0 as? MiaiError, failure) }
            XCTAssertEqual(try Data(contentsOf: store.cacheURL), before)
        }
        let invalid = try [
            c.signed([], 2), c.signed([ok], 0), c.signed([ok], 2, schema: 2),
            c.signed([ok], 2, sdk: "0.2.2"), c.signed([ok], 2, sdk: "0.10.0"),
            c.signed([ok], 2, sdk: "0.1"), c.signed([ok, ok], 2),
            c.signed([ok, c.item("3P")], 2), c.signed([ok, c.item("new", contract: 2)], 2),
            c.signed([ok, c.item(version: "2612")], 2),
            c.signed([c.item(bytes: 0)], 2), c.signed([c.item(bytes: 1 << 31)], 2),
            c.signed([c.item(variant: .fourPlayer)], 2), c.signed([c.item("../elsewhere")], 2),
            c.signed([c.item("bad\n")], 2), c.signed([c.item(digest: "AA")], 2),
            c.signed([c.item(version: "latest")], 2)
        ]
        for data in invalid {
            XCTAssertThrowsError(try store.accept(data))
            XCTAssertEqual(try Data(contentsOf: store.cacheURL), before)
        }
        XCTAssertEqual(store.downloads, [ok])
    }

    func testNewCompatibleFamilyNeedsOnlyANewSignedCatalog() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        _ = try store.accept(c.signed([c.item()]))
        let extra = c.item("another-table", version: "2614")
        _ = try store.accept(c.signed([c.item(), extra], 2))
        XCTAssertEqual(try store.resolve(modelID: "another-table"), extra)
        XCTAssertEqual(extra.url.absoluteString,
                       "https://github.com/Sunalamye/MiaiCoreML/releases/download/models-2614/" + extra.filename)
        XCTAssertEqual(store.status(extra), .notInstalled)
        XCTAssertEqual(extra.precision, .fp32)
        XCTAssertEqual(try c.store.downloads, [c.item(), extra])
    }

    func testUntrustedAssetAndRedirectHostsAreRefused() throws {
        let network = CatalogTransport()
        let asset = TestCatalog().item()
        XCTAssertEqual(try network.asset(asset, from: nil), asset.url)
        XCTAssertThrowsError(try network.asset(asset, from: URL(string: "https://example.org/")))
        for target in ["http://release-assets.githubusercontent.com/file",
                       "https://release-assets.githubusercontent.com.bad.example/file",
                       "https://user@objects.githubusercontent.com/file",
                       "https://objects.githubusercontent.com:444/file", "http://127.0.0.1/file",
                       "file:///tmp/other", "https://github.com/another-project/file"] {
            XCTAssertFalse(network.allowsRedirect(try XCTUnwrap(URL(string: target)), original: asset.url))
        }
        for host in ["release-assets.githubusercontent.com", "objects.githubusercontent.com"] {
            let target = try XCTUnwrap(URL(string: "https://\(host)/asset?sig=test"))
            XCTAssertTrue(network.allowsRedirect(target, original: asset.url))
        }
    }
}
