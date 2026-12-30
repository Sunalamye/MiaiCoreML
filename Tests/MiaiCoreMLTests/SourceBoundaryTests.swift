import Foundation
import XCTest
@testable import MiaiCoreML

final class SourceBoundaryTests: XCTestCase {
    func testSourceBoundaries() throws {
        let catalog = TestCatalog()
        defer { catalog.clean() }
        let store = try catalog.store
        let prefix = "https://github.com/"
        for bytes in [511, 512, 513] {
            let address = prefix + String(repeating: "a", count: bytes - prefix.utf8.count)
            let source = MiaiSource(name: "Test", url: try XCTUnwrap(URL(string: address)))
            XCTAssertEqual(source.url.absoluteString.utf8.count, bytes)
            var item = catalog.item()
            item.source = source
            let signed = try catalog.signed([item], UInt64(bytes))
            if bytes == 513 {
                XCTAssertFalse(source.valid)
                XCTAssertThrowsError(try store.accept(signed)) {
                    XCTAssertEqual($0 as? MiaiError, .invalidCatalog)
                }
                XCTAssertEqual(store.cachedCatalog?.revision, 512)
                XCTAssertEqual(try catalog.store.cachedCatalog?.revision, 512)
                XCTAssertEqual(try catalog.store.downloads.first?.source?.url.absoluteString.utf8.count, 512)
            } else {
                XCTAssertTrue(source.valid)
                _ = try store.accept(signed)
                XCTAssertEqual(store.cachedCatalog?.revision, UInt64(bytes))
                XCTAssertEqual(try catalog.store.downloads.first?.source, source)
            }
        }

        // A source must specify its own scheme and host, even with a trusted base.
        let base = try XCTUnwrap(URL(string: prefix))
        let relative = try XCTUnwrap(URL(string: "nanomena/mikiri", relativeTo: base))
        XCTAssertEqual(relative.absoluteString, "https://github.com/nanomena/mikiri")
        XCTAssertFalse(MiaiSource(name: "Test", url: relative).valid)
        XCTAssertTrue(MiaiSource(name: "Test", url: relative.absoluteURL).valid)
    }
}
