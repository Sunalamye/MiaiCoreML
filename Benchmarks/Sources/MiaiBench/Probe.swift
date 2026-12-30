import CoreML
import Footprint
import Foundation
import MiaiCoreML
import MiaiReplay

private struct Frames {
    let bytes: Data
    let variant: MiaiVariant
    private(set) var offset = 0

    init(_ url: URL, variant: MiaiVariant) throws {
        self.variant = variant
        bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    mutating func next() throws -> (Int, [Int32], [UInt8])? {
        guard offset < bytes.count else { return nil }
        let count = variant.keys * variant.slots
        let end = offset + (count + 1) * 4
        let next = end + variant.actions
        guard next <= bytes.count else { throw MiaiError.invalidFrame }
        let pos = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        var cells = Array(repeating: Int32(0), count: count)
        _ = cells.withUnsafeMutableBytes { bytes.copyBytes(to: $0, from: offset + 4 ..< end) }
        let mask = Array(bytes[end..<next])
        offset = next
        return (Int(pos), cells, mask)
    }
}

private func serialize(_ p: MiaiPrediction, _ file: FileHandle) throws {
    for vector in [p.logits, p.policy, p.endings, p.danger, p.values, [p.temperature]] {
        try vector.withUnsafeBytes { try file.write(contentsOf: $0) }
    }
}

private func distribution(_ url: URL, _ hardware: MiaiHardware) async throws -> [String: Int] {
    let config = MLModelConfiguration()
    config.computeUnits = hardware.computeUnits
    let plan = try await MLComputePlan.load(contentsOf: url, configuration: config)
    guard case .program(let program) = plan.modelStructure,
          let main = program.functions["main"] else { throw MiaiError.wrongModel }
    var counts: [String: Int] = [:]
    for op in main.block.operations {
        guard let device = plan.deviceUsage(for: op)?.preferred else { continue }
        switch device {
        case .cpu: counts["CPU", default: 0] += 1
        case .gpu: counts["GPU", default: 0] += 1
        case .neuralEngine: counts["ANE", default: 0] += 1
        @unknown default: counts["unknown", default: 0] += 1
        }
    }
    return counts
}

private struct Report: Encodable {
    let frames: Int
    let elapsedNS: [UInt64]
    let peakBytes: UInt64
    let peakNeuralBytes: UInt64
    let preferredOps: [String: Int]
    let configuration: MiaiHardware
}

@main
struct Probe {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 8, let variant = MiaiVariant(rawValue: args[2]),
              let precision = MiaiPrecision(rawValue: args[3]), precision != .automatic,
              let hardware = MiaiHardware(rawValue: args[4]),
              ["trace", "measure", "review"].contains(args[7]) else { throw MiaiError.invalidFrame }
        let root = URL(fileURLWithPath: args[1])
        let store = try MiaiModelStore(directory: root)
        let preference = MiaiPreferences(precision: precision, hardware: hardware)
        let model = try store.open(variant, preferences: preference, allowFallback: false)
        let input = URL(fileURLWithPath: args[5])
        let target = URL(fileURLWithPath: args[6])
        try Data().write(to: target, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        if args[7] == "review" {
            let review = try MiaiReplay.review(Data(contentsOf: input), model: model) { _, prediction in
                try serialize(prediction, output)
            }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(review))
            return
        }
        let trace = args[7] == "trace"
        var frames = try Frames(input, variant: variant)
        let session = try model.makeSession()
        var warmups = frames
        for _ in 0 ..< 8 {
            guard let (pos, cells, legal) = try warmups.next() else { throw MiaiError.invalidFrame }
            if pos == 0 { session.reset() }
            _ = try session.advance(cells: cells, legal: legal)
        }
        var times = [UInt64]()
        while let (position, cells, mask) = try frames.next() {
            if position == 0 { session.reset() }
            guard session.frameCount == position else { throw MiaiError.invalidFrame }
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try session.advance(cells: cells, legal: mask)
            times.append(DispatchTime.now().uptimeNanoseconds - start)
            if !trace { try serialize(result, output) }
            if trace && times.count == 48 { break }
        }
        guard model.configuredHardware == hardware, !model.fellBackToCPU else { throw MiaiError.invalidOutput }
        var used = MiaiUsage()
        guard miai_usage(&used) == 0 else { throw MiaiError.invalidOutput }
        let url = root.appendingPathComponent(model.descriptor.id + "/active/Network.mlmodelc")
        // Read the plan only after measuring peak memory and inference. Never
        // profile plan construction as part of actual prediction dispatch.
        let plan = trace ? [:] : try await distribution(url, hardware)
        let stats = Report(frames: times.count, elapsedNS: times, peakBytes: used.peakBytes,
                           peakNeuralBytes: used.peakNeuralBytes, preferredOps: plan,
                           configuration: model.configuredHardware)
        let result = try JSONEncoder().encode(stats)
        try (trace ? output : FileHandle.standardOutput).write(contentsOf: result)
    }
}
