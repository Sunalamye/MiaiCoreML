import CoreML
import Foundation
import XCTest
@testable import MiaiCoreML

/// A preinstalled disposable store keeps mutation probes small. No test writes
/// to that store. All destructive scenarios create their own temporary root.
final class EngineTests: XCTestCase {
    private func seed() throws -> MiaiModelStore {
        guard let value = ProcessInfo.processInfo.environment["MIAI_SEED"] else {
            throw XCTSkip("Set MIAI_SEED to a disposable preinstalled store.")
        }
        return try MiaiModelStore(directory: URL(fileURLWithPath: value))
    }

    private func network() throws -> (URL, MiaiDownload) {
        let store = try seed()
        let descriptor = try store.resolve(.threePlayer)
        return (store.directory.appendingPathComponent(descriptor.id + "/active/Network.mlmodelc"), descriptor)
    }

    private let v = MiaiVariant.threePlayer
    private var cells: [Int32] { (0..<(v.keys * v.slots)).map { Int32($0 % 1266) - 1 } }
    private var mask: [UInt8] { (0..<v.actions).map { [3, 11].contains($0) ? 1 : 0 } }

    func testContract() throws {
        let (url, item) = try network()
        let cpu = try MiaiModel.load(url, hardware: .cpuOnly)
        XCTAssertNoThrow(try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly),
                         "The signed FP32 model must pass on CPU")
        let config = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly)
        XCTAssertNoThrow(try config.smokeTest())
        XCTAssertFalse(config.fellBackToCPU)
        let session = try config.makeSession()
        let output: MiaiPrediction
        do { output = try session.advance(cells: cells, legal: mask) }
        catch let error as MiaiError { return XCTFail("Valid input and legal mask were rejected. \(error)") }
        XCTAssertTrue([3, 11].contains(output.bestAction))
        XCTAssertEqual(output.policy[3] + output.policy[11], 1, accuracy: 0.0001)
        var invalid = cells
        for id in [Int32(-2), Int32(v.vocabulary)] {
            invalid[0] = id
            XCTAssertThrowsError(try session.probe(cells: invalid, legal: mask))
        }
        var illegal = mask
        illegal[4] = 2
        XCTAssertThrowsError(try session.advance(cells: cells, legal: illegal))
        XCTAssertThrowsError(try session.advance(cells: cells, legal: Array(repeating: 0, count: v.actions)))
        XCTAssertEqual(session.frameCount, 1)
        var loads = [MiaiHardware]()
        let loaded: MiaiModel
        do {
            loaded = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuAndGPU, loader: { _, hardware in
                loads.append(hardware)
                guard hardware == .cpuOnly else { throw MiaiError.invalidOutput }
                return cpu
            })
        } catch let error as MiaiError {
            return XCTFail("The permitted CPU retry did not load the valid model. \(error)")
        }
        XCTAssertTrue(loaded.fellBackToCPU)
        XCTAssertEqual(loads, [.cpuAndGPU, .cpuOnly])
        var attempts = 0
        let fallback = try MiaiModel(compiled: url, descriptor: item, hardware: .all, loader: { _, _ in cpu },
                                     predict: { network, input in
            attempts += 1
            if attempts == 1 { throw MiaiError.invalidOutput }
            return try network.prediction(from: input)
        }, reloadCPU: { cpu })
        let retry = try fallback.makeSession()
        let result = try retry.advance(cells: cells, legal: mask)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(retry.frameCount, 1)
        XCTAssertEqual(result.policy, output.policy)
        XCTAssertEqual(fallback.configuredHardware, .cpuOnly)
        var reloads = 0
        let cancelled = try MiaiModel(compiled: url, descriptor: item, hardware: .all, loader: { _, _ in cpu },
                                      predict: { _, _ in throw CancellationError() },
                                      reloadCPU: { reloads += 1; return cpu })
        XCTAssertThrowsError(try cancelled.smokeTest()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(reloads, 0)
    }

    func testContractCancellationAndStrictRetry() async throws {
        let (url, item) = try network()
        let cpu = try MiaiModel.load(url, hardware: .cpuOnly)
        let ids = cells
        let legal = mask
        for reason: Error in [CancellationError(), URLError(.cancelled), CocoaError(.userCancelled)] {
            var loads = [MiaiHardware]()
            XCTAssertThrowsError(try MiaiModel(compiled: url, descriptor: item, hardware: .all, loader: { _, h in
                loads.append(h)
                if h == .cpuOnly { return cpu }
                throw reason
            }))
            XCTAssertEqual(loads, [.all])
            let engine = try MiaiModel(compiled: url, descriptor: item, hardware: .all, loader: { _, _ in cpu },
                                       predict: { _, _ in throw reason },
                                       reloadCPU: { XCTFail("Reload after cancellation"); return cpu })
            let session = try engine.makeSession()
            XCTAssertThrowsError(try session.advance(cells: ids, legal: legal))
            XCTAssertEqual(engine.configuredHardware, .all)
            XCTAssertEqual(session.frameCount, 0)
        }
        for hardware in [MiaiHardware.cpuOnly, .all, .cpuAndGPU] {
            let engine = try MiaiModel(compiled: url, descriptor: item, hardware: hardware,
                                       allowFallback: hardware == .cpuOnly, loader: { _, _ in cpu },
                                       predict: { _, _ in throw MiaiError.invalidOutput },
                                       reloadCPU: { XCTFail("Unexpected retry"); return cpu })
            let session = try engine.makeSession()
            XCTAssertThrowsError(try session.advance(cells: ids, legal: legal))
            XCTAssertEqual(session.frameCount, 0)
            XCTAssertEqual(engine.configuredHardware, hardware)
        }
        let failedTwice = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuAndGPU,
                                        loader: { _, _ in cpu }, predict: { _, _ in throw MiaiError.invalidOutput },
                                        reloadCPU: { cpu })
        let broken = try failedTwice.makeSession()
        XCTAssertThrowsError(try broken.advance(cells: ids, legal: legal))
        XCTAssertEqual(broken.frameCount, 0)
        XCTAssertEqual(failedTwice.configuredHardware, .cpuAndGPU)
        for phase in ["beforeLoad", "duringLoad", "afterLoad", "beforeStep", "beforeRetry", "reload", "retry", "commit"] {
            let job = Task {
                let target = try MiaiModel.load(url, hardware: .cpuOnly)
                var calls = 0
                var reloads = 0
                func cancel(_ when: String) {
                    if when == phase { withUnsafeCurrentTask { $0?.cancel() } }
                }
                cancel("beforeLoad")
                let engine: MiaiModel
                do {
                    engine = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuAndGPU, loader: { _, h in
                        XCTAssertNotEqual(phase, "beforeLoad")
                        XCTAssertEqual(h, .cpuAndGPU)
                        cancel("duringLoad")
                        if phase == "duringLoad" { throw MiaiError.invalidOutput }
                        cancel("afterLoad")
                        return target
                    }, predict: { net, input in
                        calls += 1
                        if calls == 1 {
                            cancel("beforeRetry")
                            if phase != "commit" { throw MiaiError.invalidOutput }
                            cancel("commit")
                        } else {
                            cancel("retry")
                        }
                        return try net.prediction(from: input)
                    }, reloadCPU: {
                        reloads += 1
                        cancel("reload")
                        return target
                    })
                } catch is CancellationError {
                    XCTAssertTrue(["beforeLoad", "duringLoad", "afterLoad"].contains(phase), phase)
                    return
                }
                XCTAssertFalse(["beforeLoad", "duringLoad", "afterLoad"].contains(phase), phase)
                let session = try engine.makeSession()
                cancel("beforeStep")
                XCTAssertThrowsError(try session.advance(cells: ids, legal: legal), phase) {
                    XCTAssertTrue($0 is CancellationError, phase)
                }
                XCTAssertEqual(calls, phase == "retry" ? 2 : phase == "beforeStep" ? 0 : 1, phase)
                XCTAssertEqual(reloads, ["reload", "retry"].contains(phase) ? 1 : 0, phase)
                XCTAssertEqual(engine.configuredHardware, .cpuAndGPU, phase)
                XCTAssertEqual(session.frameCount, 0, phase)
            }
            try await job.value
        }
    }

    func testContractFallbackCommitsOnlyOnceAndKeepsCPULoaded() throws {
        let (url, item) = try network()
        let original = try MiaiModel.load(url, hardware: .cpuOnly)
        let replacement = try MiaiModel.load(url, hardware: .cpuOnly)
        var first = true
        var retries = 0
        var executions = [Int]()
        let engine = try MiaiModel(compiled: url, descriptor: item, hardware: .all, loader: { _, _ in original },
                                   predict: { net, input in
            let cursor = try XCTUnwrap(input.featureValue(for: "position")?.multiArrayValue)
            executions.append(cursor[0].intValue)
            let result = try net.prediction(from: input)
            if first {
                first = false
                XCTAssertTrue(net === original)
                try XCTUnwrap(result.featureValue(for: "delta")?.multiArrayValue)[0] = NSNumber(value: Float.nan)
            } else { XCTAssertTrue(net === replacement) }
            return result
        }, reloadCPU: {
            retries += 1
            return replacement
        })
        let session = try engine.makeSession()
        let control = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly).makeSession()
        for _ in 0..<2 {
            let result: MiaiPrediction
            do { result = try session.advance(cells: cells, legal: mask) }
            catch let error as MiaiError { return XCTFail("The CPU retry must commit exactly one result. \(error)") }
            let expected = try control.advance(cells: cells, legal: mask)
            XCTAssertEqual(result.policy, expected.policy)
            XCTAssertEqual(result.danger, expected.danger)
        }
        XCTAssertEqual(executions, [0, 0, 1])
        XCTAssertEqual(retries, 1)
        XCTAssertEqual(engine.configuredHardware, .cpuOnly)
        XCTAssertEqual(engine.requestedHardware, .all)
        XCTAssertTrue(engine.fellBackToCPU)
    }

    func testContractMalformedOutputsAndStrides() throws {
        let (url, item) = try network()
        let cpu = try MiaiModel.load(url, hardware: .cpuOnly)
        let network = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly, loader: { _, _ in cpu },
                                   predict: { model, input in
            let original = try model.prediction(from: input)
            let count = item.variant.actions
            let memory = UnsafeMutableRawPointer.allocate(byteCount: count * 8, alignment: 16)
            let numbers = memory.bindMemory(to: Float.self, capacity: count * 2)
            for i in 0..<count { numbers[2*i] = Float(i); numbers[2*i + 1] = -7 }
            let padded = try MLMultiArray(dataPointer: memory, shape: [NSNumber(value: count)], dataType: .float32,
                                          strides: [2], deallocator: { $0.deallocate() })
            var fields = [String: MLFeatureValue]()
            for key in original.featureNames { fields[key] = original.featureValue(for: key) }
            fields["logits"] = MLFeatureValue(multiArray: padded)
            return try MLDictionaryFeatureProvider(dictionary: fields)
        })
        let out = try network.makeSession().probe(cells: cells, legal: mask)
        XCTAssertTrue(out.logits == (0..<v.actions).map(Float.init), "Non-contiguous output misread")
        for name in ["policy", "legal", "negative", "values", "danger", "endings", "temperature", "delta"] {
            let bad = try MiaiModel(compiled: url, descriptor: item, hardware: .cpuOnly, loader: { _, _ in cpu },
                                    predict: { model, input in
                let p = try model.prediction(from: input)
                if name == "legal" || name == "negative" {
                    let policy = try XCTUnwrap(p.featureValue(for: "policy")?.multiArrayValue)
                    policy[3] = name == "legal" ? 0 : -1
                    policy[11] = name == "legal" ? 0 : 2
                    policy[0] = name == "legal" ? 1 : 0
                } else {
                    let array = try XCTUnwrap(p.featureValue(for: name)?.multiArrayValue)
                    array[0] = name == "delta" ? NSNumber(value: Float.nan) : (name == "temperature" ? 0 : 2)
                }
                return p
            })
            let session = try bad.makeSession()
            XCTAssertThrowsError(try session.advance(cells: cells, legal: mask), name) {
                XCTAssertEqual($0 as? MiaiError, .invalidOutput)
            }
            XCTAssertEqual(session.frameCount, 0)
        }
    }

    func testModelLookup() throws {
        let c = TestCatalog()
        defer { c.clean() }
        let store = try MiaiModelStore(directory: c.directory)
        let original = try seed()
        let fp = try original.resolve(.threePlayer)
        let fs = FileManager.default
        try fs.createDirectory(at: c.directory, withIntermediateDirectories: true)
        for item in [fp] {
            try fs.copyItem(at: original.directory.appendingPathComponent(item.id),
                            to: c.directory.appendingPathComponent(item.id))
        }
        XCTAssertEqual(store.status(fp), .installed(version: fp.version))
        let preferred = try store.open(.threePlayer)
        XCTAssertEqual(preferred.descriptor, fp)
        let reload = try XCTUnwrap(preferred.reloadCPU)
        XCTAssertEqual(try reload().configuration.computeUnits, .cpuOnly)
        let path = c.directory.appendingPathComponent(fp.id + "/active/NOTICE.txt")
        try Data([0]).write(to: path)
        XCTAssertEqual(store.status(fp), .damaged)
        XCTAssertThrowsError(try reload().configuration.computeUnits)
        XCTAssertThrowsError(try store.open(.threePlayer)) { XCTAssertEqual($0 as? MiaiError, .damaged) }
    }
}
