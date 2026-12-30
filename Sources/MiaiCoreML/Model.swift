import CoreML
import Foundation

/// Arrays are in Mikiri action order. Probabilities are normalized over legal actions.
public struct MiaiPrediction: Sendable {
    public let logits: [Float]
    public let policy: [Float]
    /// [action, ending class], 32 classes. Illegal rows are zero.
    public let endings: [Float]
    /// [physical tile, opponent, danger class], 7 classes. Red fives follow ordinary tiles.
    public let danger: [Float]
    public let values: [Float]
    public let temperature: Float

    public var bestAction: Int {
        policy.indices.max { policy[$0] < policy[$1] }!
    }
}

extension MiaiVariant {
    var inputShapes: [String: [Int]] {
        ["cells": [keys, slots], "legal": [actions], "history": [12, keys * 2, 127, 64], "position": [1]]
    }
    var outputShapes: [String: [Int]] {
        ["logits": [actions], "policy": [actions], "endings": [actions, 32],
         "values": [1, 64], "temperature": [1, 1], "danger": [physicalTiles, players - 1, 7],
         "delta": [12, keys * 2, 64]]
    }
}

/// Inference is serialized per loaded model. History is owned by individual sessions.
public final class MiaiModel: @unchecked Sendable {
    public let descriptor: MiaiDownload
    public var variant: MiaiVariant { descriptor.variant }
    public let requestedHardware: MiaiHardware

    /// The configuration passed to MLModel, not the device used by each operation.
    public var configuredHardware: MiaiHardware { lock.withLock { configuration } }
    public var fellBackToCPU: Bool { configuredHardware != requestedHardware }

    private let lock = NSLock()
    private var configuration: MiaiHardware
    private var model: MLModel
    let reloadCPU: (() throws -> MLModel)?
    private let predict: (MLModel, MLFeatureProvider) throws -> MLFeatureProvider

    static func load(_ compiled: URL, hardware: MiaiHardware) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = hardware.computeUnits
        return try MLModel(contentsOf: compiled, configuration: config)
    }

    init(compiled: URL, descriptor: MiaiDownload, hardware: MiaiHardware,
         allowFallback: Bool = true,
         loader: (URL, MiaiHardware) throws -> MLModel = MiaiModel.load,
         predict: @escaping (MLModel, MLFeatureProvider) throws -> MLFeatureProvider = {
             try $0.prediction(from: $1)
         }, reloadCPU: (() throws -> MLModel)? = nil) throws {
        try Task.checkCancellation()
        self.descriptor = descriptor
        self.requestedHardware = hardware
        self.configuration = hardware
        self.predict = predict
        self.reloadCPU = allowFallback ? reloadCPU : nil
        do {
            model = try loader(compiled, hardware)
        } catch {
            guard allowFallback, hardware != .cpuOnly else { throw error }
            try Self.checkRetry(error)
            model = try loader(compiled, .cpuOnly)
            configuration = .cpuOnly
        }
        try Task.checkCancellation()
        try validate(model)
    }

    private static func checkRetry(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled ||
            (error as? CocoaError)?.code == .userCancelled {
            throw error
        }
    }

    private func validate(_ model: MLModel) throws {
        let description = model.modelDescription
        let tags = description.metadata[.creatorDefinedKey] as? [String: String]
        guard tags?["miai.variant"] == variant.rawValue, tags?["miai.contract"] == "1",
              tags?["miai.encoding"] == "riichi-\(variant.players)p-2612",
              tags?["miai.precision"] == descriptor.precision.rawValue,
              tags?["miai.sha256"] == descriptor.checkpointSHA256,
              description.metadata[.versionString] as? String == descriptor.version else {
            throw MiaiError.wrongModel
        }
        for (actual, expected) in [(description.inputDescriptionsByName, variant.inputShapes),
                                   (description.outputDescriptionsByName, variant.outputShapes)] {
            guard Set(actual.keys) == Set(expected.keys) else { throw MiaiError.wrongModel }
            for (name, shape) in expected {
                guard let array = actual[name]?.multiArrayConstraint,
                      array.shape.map(\.intValue) == shape,
                      array.dataType == (name == "cells" ? .int32 : .float32) else {
                    throw MiaiError.wrongModel
                }
            }
        }
    }

    /// Allocate separate history per viewer. Do not share a session across games.
    public func makeSession() throws -> MiaiSession { try MiaiSession(self) }

    public func smokeTest() throws {
        let cells = Array(repeating: Int32(-1), count: variant.keys * variant.slots)
        var mask = Array(repeating: UInt8(0), count: variant.actions)
        mask[variant.actions - 1] = 1
        let result = try makeSession().probe(cells: cells, legal: mask)
        guard result.bestAction == variant.actions - 1 else { throw MiaiError.invalidOutput }
    }

    fileprivate func run<T>(_ input: MLFeatureProvider, read: (MLFeatureProvider) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        do {
            return try read(predict(model, input))
        } catch {
            guard configuration != .cpuOnly, let reloadCPU else { throw error }
            try Self.checkRetry(error)
            let replacement = try reloadCPU()
            try Task.checkCancellation()
            try validate(replacement)
            // Rerun the uncommitted frame. Keep the old configuration if both fail.
            let result = try read(predict(replacement, input))
            try Task.checkCancellation()
            configuration = .cpuOnly
            model = replacement
            return result
        }
    }
}

private extension MLMultiArray {
    static func contiguous(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
        let result = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: type)
        guard result.isContiguous else { throw MiaiError.invalidFrame }
        return result
    }

    var isContiguous: Bool {
        var step = 1
        for (axis, stride) in zip(shape, strides).reversed() {
            if axis.intValue > 1 && stride.intValue != step { return false }
            step *= axis.intValue
        }
        return true
    }

    func floats() -> [Float] {
        if !isContiguous { return (0..<count).map { self[$0].floatValue } }
        return withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(count)) }
    }
}

/// A hand's circular history. Probe and failed predictions never advance it.
public final class MiaiSession {
    private let model: MiaiModel
    private let cells: MLMultiArray
    private let mask: MLMultiArray
    private let position: MLMultiArray
    private let history: MLMultiArray
    private let input: MLDictionaryFeatureProvider
    private var cursor = 0
    private let lock = NSLock()

    fileprivate init(_ model: MiaiModel) throws {
        self.model = model
        let v = model.variant
        cells = try .contiguous([v.keys, v.slots], .int32)
        mask = try .contiguous([v.actions], .float32)
        position = try .contiguous([1], .float32)
        history = try .contiguous([12, v.keys * 2, 127, 64], .float32)
        input = try MLDictionaryFeatureProvider(dictionary: [
            "cells": cells, "legal": mask, "history": history, "position": position
        ])
        reset()
    }

    public var frameCount: Int { lock.withLock { cursor } }

    public func reset() {
        lock.withLock {
            cursor = 0
            history.withUnsafeMutableBytes { bytes, _ in
                _ = bytes.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
    }

    public func advance(cells: [Int32], legal: [UInt8]) throws -> MiaiPrediction {
        try evaluate(cells, legal, commit: true)
    }

    public func probe(cells: [Int32], legal: [UInt8]) throws -> MiaiPrediction {
        try evaluate(cells, legal, commit: false)
    }

    private func evaluate(_ ids: [Int32], _ legal: [UInt8], commit: Bool) throws -> MiaiPrediction {
        lock.lock()
        defer { lock.unlock() }
        let variant = model.variant
        guard ids.count == cells.count, legal.count == mask.count, legal.contains(1),
              legal.allSatisfy({ $0 <= 1 }), ids.allSatisfy({ $0 >= -1 && $0 < variant.vocabulary }),
              cursor < (1 << 24) else { throw MiaiError.invalidFrame }
        cells.withUnsafeMutableBytes { raw, _ in
            ids.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        mask.withUnsafeMutableBytes { raw, _ in
            let floats = raw.bindMemory(to: Float.self)
            for i in legal.indices { floats[i] = Float(legal[i]) }
        }
        position[0] = NSNumber(value: cursor)
        let (prediction, delta) = try autoreleasepool {
            try model.run(input) { try decode($0, legal: legal) }
        }
        try Task.checkCancellation()
        if commit {
            // All six layers update the same physical slot. Attention sees the old
            // window and the current token before any bytes of the old slot change.
            let slot = cursor % 127
            history.withUnsafeMutableBytes { target, _ in
                delta.withUnsafeBytes { bytes in
                    let width = 64 * MemoryLayout<Float>.stride
                    for row in 0..<(12 * variant.keys * 2) {
                        let dst = (row * 127 + slot) * width
                        let src = row * width
                        target[dst..<(dst + width)].copyBytes(from: bytes[src..<(src + width)])
                    }
                }
            }
            cursor += 1
        }
        return prediction
    }

    private func decode(_ results: MLFeatureProvider, legal: [UInt8]) throws -> (MiaiPrediction, [Float]) {
        let shapes = model.variant.outputShapes
        func array(_ name: String) throws -> [Float] {
            guard let value = results.featureValue(for: name)?.multiArrayValue,
                  value.shape.map(\.intValue) == shapes[name], value.dataType == .float32 else {
                throw MiaiError.invalidOutput
            }
            let floats = value.floats()
            guard floats.count == value.count, floats.allSatisfy(\.isFinite) else {
                throw MiaiError.invalidOutput
            }
            return floats
        }
        let prediction = try MiaiPrediction(
            logits: array("logits"), policy: array("policy"), endings: array("endings"),
            danger: array("danger"), values: array("values"), temperature: array("temperature")[0])
        func distributions(_ values: [Float], width: Int, masked: Bool = false) -> Bool {
            for start in stride(from: 0, to: values.count, by: width) {
                var total: Float = 0
                for index in start..<(start + width) {
                    if values[index] < 0 { return false }
                    total += values[index]
                }
                let expected: Float = masked ? Float(legal[start / width]) : 1
                if abs(total - expected) > 0.0001 { return false }
            }
            return true
        }
        guard abs(prediction.policy.reduce(0, +) - 1) < 0.0001,
              distributions(prediction.values, width: 64),
              distributions(prediction.danger, width: 7),
              distributions(prediction.endings, width: 32, masked: true),
              prediction.temperature > 0,
              legal.indices.allSatisfy({ prediction.policy[$0] >= 0 && (legal[$0] != 0 || prediction.policy[$0] == 0) })
        else { throw MiaiError.invalidOutput }
        return (prediction, try array("delta"))
    }
}
