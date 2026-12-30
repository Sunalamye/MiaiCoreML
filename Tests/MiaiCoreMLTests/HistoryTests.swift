import CoreML
import Foundation
import XCTest
@testable import MiaiCoreML

final class HistoryTests: XCTestCase {
    func testEverySlotAcrossWrapFailureAndReset() throws {
        guard let seed = ProcessInfo.processInfo.environment["MIAI_SEED"] else {
            throw XCTSkip("Requires the preinstalled reference store.")
        }
        let store = try MiaiModelStore(directory: URL(fileURLWithPath: seed))
        let item = try store.resolve(.threePlayer)
        let model = store.directory.appendingPathComponent(item.id + "/active/Network.mlmodelc")
        let v = item.variant
        let cells: [Int32] = (0..<(v.keys * v.slots)).map { Int32($0 % 109) - 1 }
        let mask: [UInt8] = (0..<v.actions).map { [1, 17].contains($0) ? 1 : 0 }
        let rows = 12 * v.keys * 2
        var expected = 0
        var prefilled: MLFeatureProvider?
        var fail = false
        var inspections = 0
        let engine = try MiaiModel(compiled: model, descriptor: item, hardware: .cpuOnly, predict: { net, input in
            let pos = try XCTUnwrap(input.featureValue(for: "position")?.multiArrayValue)
            let history = try XCTUnwrap(input.featureValue(for: "history")?.multiArrayValue)
            let copied = try XCTUnwrap(input.featureValue(for: "cells")?.multiArrayValue)
            let legal = try XCTUnwrap(input.featureValue(for: "legal")?.multiArrayValue)
            XCTAssertEqual(pos[0].intValue, expected)
            XCTAssertTrue(copied.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) == cells })
            XCTAssertTrue(legal.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) == mask.map(Float.init) })
            if [0, 1, 126, 127, 128, 129, 130].contains(expected) {
                inspections += 1
                let wrong = history.withUnsafeBytes { buffer -> String? in
                    let actual = buffer.bindMemory(to: Float.self)
                    for row in 0..<rows {
                        for slot in 0..<127 {
                            let last = slot >= expected ? -1 : slot + ((expected - 1 - slot) / 127) * 127
                            let start = (row * 127 + slot) * 64
                            for x in 0..<64 {
                                let value = last < 0 ? Float(0) : Float(last * 65536 + row * 64 + x + 1)
                                if actual[start+x] != value {
                                    return "Mismatch at step \(expected), row \(row), slot \(slot), element \(x)"
                                }
                            }
                        }
                    }
                    return nil
                }
                XCTAssertNil(wrong)
            }
            if fail { throw MiaiError.invalidOutput }
            if prefilled == nil { prefilled = try net.prediction(from: input) }
            let result = try XCTUnwrap(prefilled)
            let delta = try XCTUnwrap(result.featureValue(for: "delta")?.multiArrayValue)
            delta.withUnsafeMutableBytes { raw, _ in
                let target = raw.bindMemory(to: Float.self)
                for i in 0..<(rows * 64) { target[i] = Float(expected * 65536 + i + 1) }
            }
            return result
        })
        let session = try engine.makeSession()
        for n in 0..<130 {
            expected = n
            if n == 127 {
                fail = true
                XCTAssertThrowsError(try session.advance(cells: cells, legal: mask))
                fail = false
                _ = try session.probe(cells: cells, legal: mask)
                XCTAssertEqual(session.frameCount, 127)
            }
            _ = try session.advance(cells: cells, legal: mask)
            XCTAssertEqual(session.frameCount, n + 1)
        }
        expected = 130
        _ = try session.probe(cells: cells, legal: mask)
        expected = 0
        session.reset()
        _ = try session.probe(cells: cells, legal: mask)
        XCTAssertEqual(session.frameCount, 0)
        XCTAssertEqual(inspections, 10)
    }
}
