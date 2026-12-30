import CoreML
import XCTest
@testable import MiaiCoreML

final class SessionTests: XCTestCase {
    private let v = MiaiVariant.threePlayer
    private var cells: [Int32] { (0..<(v.keys * v.slots)).map { Int32($0 % 50) } }
    private var legal: [UInt8] { (0..<v.actions).map { $0 % 10 == 0 ? 1 : 0 } }

    private func model(in root: URL) async throws -> (MiaiModelStore, MiaiDownload, URL) {
        let release = try fixtureDirectory()
        let store = try MiaiModelStore(directory: root)
        try await store.refreshCatalog(from: release)
        let item = try await store.install(v, precision: .fp32, from: release)
        return (store, item, root.appendingPathComponent(item.id + "/active/Network.mlmodelc"))
    }

    func testProbeResetInvalidFrameAndIndependentHistories() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let (store, _, _) = try await model(in: c.directory)
        let network = try store.open(v, preferences: .init(hardware: .cpuOnly))
        let a = try network.makeSession()
        let b = try network.makeSession()
        let probe = try a.probe(cells: cells, legal: legal)
        XCTAssertEqual(a.frameCount, 0)
        XCTAssertEqual(probe.policy, try a.advance(cells: cells, legal: legal).policy)
        XCTAssertEqual(probe.policy, try b.probe(cells: cells, legal: legal).policy)
        XCTAssertEqual(a.frameCount, 1)
        XCTAssertEqual(b.frameCount, 0)
        XCTAssertEqual(probe.policy.reduce(0, +), 1, accuracy: 1e-5)
        XCTAssertEqual(legal[probe.bestAction], 1)
        XCTAssertEqual(probe.danger.count, 29 * 2 * 7)
        XCTAssertEqual(probe.endings.count, v.actions * 32)
        XCTAssertEqual(probe.values.count, 64)
        for id in legal.indices where legal[id] == 0 {
            XCTAssertEqual(probe.policy[id], 0)
            XCTAssertEqual(probe.endings[id * 32 ..< id * 32 + 32].reduce(0, +), 0)
        }
        let after = try a.probe(cells: cells, legal: legal)
        var badCells = cells
        for value in [Int32(-2), Int32(v.vocabulary)] {
            badCells[0] = value
            XCTAssertThrowsError(try a.advance(cells: badCells, legal: legal))
        }
        XCTAssertThrowsError(try a.advance(cells: [], legal: legal))
        XCTAssertThrowsError(try a.advance(cells: cells, legal: []))
        XCTAssertThrowsError(try a.advance(cells: cells, legal: Array(repeating: 0, count: v.actions)))
        var bad = legal
        bad[1] = 2
        XCTAssertThrowsError(try a.advance(cells: cells, legal: bad))
        XCTAssertEqual(a.frameCount, 1)
        XCTAssertEqual(after.policy, try a.advance(cells: cells, legal: legal).policy)
        XCTAssertEqual(a.frameCount, 2)
        a.reset()
        XCTAssertEqual(a.frameCount, 0)
        XCTAssertEqual(probe.policy, try a.advance(cells: cells, legal: legal).policy)
    }

    func testLoadAndInferenceFallbackAndStrictMode() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let (store, descriptor, url) = try await model(in: c.directory)
        let requested = MiaiPreferences(precision: .fp32, hardware: .cpuAndGPU)
        try store.savePreferences(requested)
        func failGPU(_ file: URL, _ hardware: MiaiHardware) throws -> MLModel {
            guard hardware == .cpuOnly else { throw MiaiError.invalidOutput }
            return try MiaiModel.load(file, hardware: hardware)
        }
        let recovered = try MiaiModel(compiled: url, descriptor: descriptor, hardware: .cpuAndGPU, loader: failGPU)
        XCTAssertTrue(recovered.fellBackToCPU)
        XCTAssertEqual(recovered.requestedHardware, .cpuAndGPU)
        XCTAssertEqual(recovered.configuredHardware, .cpuOnly)
        XCTAssertThrowsError(try MiaiModel(compiled: url, descriptor: descriptor, hardware: .cpuAndGPU,
                                           allowFallback: false, loader: failGPU))
        var calls = 0
        let late = try MiaiModel(compiled: url, descriptor: descriptor, hardware: .all,
                                predict: { network, input in
            calls += 1
            if calls == 1 { throw MiaiError.invalidOutput }
            return try network.prediction(from: input)
        }, reloadCPU: { try MiaiModel.load(url, hardware: .cpuOnly) })
        let session = try late.makeSession()
        let result = try session.advance(cells: cells, legal: legal)
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(late.fellBackToCPU)
        XCTAssertEqual(session.frameCount, 1)
        XCTAssertEqual(result.policy, try recovered.makeSession().advance(cells: cells, legal: legal).policy)
        XCTAssertEqual(try store.preferences(), requested)
        let fail = try MiaiModel(compiled: url, descriptor: descriptor, hardware: .all,
                                 predict: { _, _ in throw MiaiError.invalidOutput },
                                 reloadCPU: { try MiaiModel.load(url, hardware: .cpuOnly) })
        let faulty = try fail.makeSession()
        XCTAssertThrowsError(try faulty.advance(cells: cells, legal: legal))
        XCTAssertEqual(faulty.frameCount, 0)
        XCTAssertFalse(fail.fellBackToCPU)
    }

    func testRejectsWrongIdentityAndInvalidOutputWithoutCommitting() async throws {
        let c = TestCatalog()
        defer { c.clean() }
        let (store, item, url) = try await model(in: c.directory)
        let other = try store.resolve(v, precision: .mixed)
        XCTAssertThrowsError(try MiaiModel(compiled: url, descriptor: other, hardware: .cpuOnly)) {
            XCTAssertEqual($0 as? MiaiError, .wrongModel)
        }
        let invalid = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly, predict: { network, input in
            let output = try network.prediction(from: input)
            guard let array = output.featureValue(for: "danger")?.multiArrayValue else {
                throw MiaiError.invalidFrame
            }
            array[0] = NSNumber(value: Float.nan)
            return output
        })
        let session = try invalid.makeSession()
        XCTAssertThrowsError(try session.advance(cells: cells, legal: legal)) {
            XCTAssertEqual($0 as? MiaiError, .invalidOutput)
        }
        XCTAssertEqual(session.frameCount, 0)
    }
}
