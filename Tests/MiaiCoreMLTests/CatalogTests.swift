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
                            sha256: digest, checkpointSHA256: checkpoint)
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
    func testOfflineFirstLaunchDoesNotCreateStorage() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try c.store
        XCTAssertEqual(store.downloads, [])
        XCTAssertNil(store.cachedCatalog)
        XCTAssertEqual(try store.preferences(), MiaiPreferences(precision: .automatic, hardware: .all))
        XCTAssertThrowsError(try store.open(.threePlayer)) { XCTAssertEqual($0 as? MiaiError, .missingCatalog) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.directory.path))
    }

    func testAllPreferencesSurviveReopenWithoutCatalogOrWeights() throws {
        let c = TestCatalog()
        defer { c.clean() }
        XCTAssertEqual(MiaiHardware.allCases.map(\.computeUnits), [.all, .cpuOnly, .cpuAndGPU, .cpuAndNeuralEngine])
        for hardware in MiaiHardware.allCases {
            for precision in MiaiPrecision.allCases {
                let settings = MiaiPreferences(precision: precision, hardware: hardware)
                try c.store.savePreferences(settings)
                XCTAssertEqual(try c.store.preferences(), settings)
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: c.directory.path)
        XCTAssertEqual(files, ["preferences.json"])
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
        let invalid = try [
            c.signed([], 2), c.signed([ok], 0), c.signed([ok], 2, schema: 2),
            c.signed([ok], 2, sdk: "0.1.1"), c.signed([ok], 2, sdk: "0.10.0"),
            c.signed([ok], 2, sdk: "0.1"), c.signed([ok, ok], 2),
            c.signed([ok, c.item("3P")], 2), c.signed([ok, c.item("new", contract: 2)], 2),
            c.signed([ok, c.item(precision: .mixed, version: "2614")], 2),
            c.signed([c.item(bytes: 0)], 2), c.signed([c.item(bytes: 1 << 31)], 2),
            c.signed([c.item(precision: .automatic)], 2), c.signed([c.item("../elsewhere")], 2),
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
        let extra = c.item("another-table", precision: .mixed, version: "2614")
        _ = try store.accept(c.signed([c.item(), extra], 2))
        XCTAssertEqual(try store.resolve(modelID: "another-table"), extra)
        XCTAssertEqual(extra.url.absoluteString,
                       "https://github.com/Sunalamye/MiaiCoreML/releases/download/models-2614/" + extra.filename)
        XCTAssertEqual(store.status(extra), .notInstalled)
        XCTAssertThrowsError(try store.resolve(modelID: "another-table", precision: .fp32))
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
