import Foundation
import XCTest
@testable import MiaiCoreML

/// Assert the documented success of a specific operation on a known good local fixture.
/// Fixture construction and external test setup stay outside this assertion.
func expectModelOperation<T>(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                             _ operation: () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch {
        let ns = error as NSError
        // These are the specific swap failures produced by validating a missing
        // current folder or attempting an exclusive rename over an existing one.
        let swapError = ns.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(EEXIST)].contains(ns.code)
        if error is MiaiError || error is DecodingError || swapError || (error as? CocoaError)?.code == .fileReadNoSuchFile {
            XCTFail("\(message). \(error)", file: file, line: line)
        }
        throw error
    }
}
