import CMiaiProjection
import Foundation
import MiaiCoreML

public enum MiaiProfile: String, Sendable, Codable {
    case a = "A", b = "B", c = "C", h = "H"
}

public struct MiaiOption: Codable, Sendable {
    public let id: Int
    public let probability: Float
    /// A JSON object encoded as a string. A declaration and discard use reach_dahai.
    public let actionJSON: String
}

public struct MiaiDecision: Codable, Sendable {
    public let line: Int
    public let hand: Int
    public let legalCount: Int
    public let options: [MiaiOption]
}

public struct MiaiReview: Codable, Sendable {
    public let variant: MiaiVariant
    public let profile: MiaiProfile
    public let eastOnly: Bool
    public let hands: Int
    public let frames: Int
    public let decisions: [MiaiDecision]
}

public enum MiaiReplay {
    /// Evaluate a complete, single-viewer MJAI recording offline. Call off the main thread.
    /// No event is sent to a game client or server. The callback also sees forced frames.
    public static func review(
        _ recording: Data, model: MiaiModel, profile: MiaiProfile? = nil,
        eastOnly: Bool = false, topK: Int = 3,
        onFrame: ((Int, MiaiPrediction) throws -> Void)? = nil
    ) throws -> MiaiReview {
        let variant = model.variant
        let bot = profile ?? (variant == .fourPlayerH ? .h : .a)
        guard (variant == .fourPlayerH) == (bot == .h) else { throw ReplayError.incompatibleProfile }
        guard topK >= 1, topK <= variant.actions else { throw MiaiError.invalidFrame }
        let recording = try Recording(data: recording, players: variant.players)
        guard let projector = miai_create(Int32(variant.players), Int32(recording.seat),
                                          eastOnly ? 1 : 0, bot.rawValue) else {
            throw ReplayError.invalidRecording
        }
        defer { miai_destroy(projector) }
        let session = try model.makeSession()
        var decisions = [MiaiDecision]()
        var frames = 0
        var hands = 0
        let count = variant.keys * variant.slots
        var cells = [Int16](repeating: 0, count: count)
        var mask = [UInt8](repeating: 0, count: variant.actions)
        for event in recording.events {
            try Task.checkCancellation()
            if event.type == "start_kyoku" {
                hands += 1
                session.reset()
            }
            var choices: UnsafePointer<CChar>?
            let emitted = miai_project(projector, event.json, &cells, count, &mask, variant.actions, &choices)
            if emitted == 0 { continue }
            guard emitted == 1, let choices else { throw ReplayError.invalidEvent(line: event.line) }
            let result = try session.advance(cells: cells.map(Int32.init), legal: mask)
            frames += 1
            try onFrame?(event.line, result)
            let options = try rank(Data(String(cString: choices).utf8), result, mask, topK)
            if !options.isEmpty {
                decisions.append(MiaiDecision(line: event.line, hand: hands,
                                              legalCount: mask.filter { $0 == 1 }.count, options: options))
            }
        }
        return MiaiReview(variant: variant, profile: bot, eastOnly: eastOnly, hands: hands,
                          frames: frames, decisions: decisions)
    }

    private static func rank(_ data: Data, _ result: MiaiPrediction, _ mask: [UInt8],
                             _ count: Int) throws -> [MiaiOption] {
        guard let decision = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actions = decision["actions"] as? [[Any]] else { throw MiaiError.invalidOutput }
        var options = [MiaiOption]()
        for pair in actions {
            guard pair.count == 2, let id = pair[0] as? Int, mask.indices.contains(id), mask[id] == 1,
                  let event = pair[1] as? [String: Any] else { throw MiaiError.invalidOutput }
            let object = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
            options.append(MiaiOption(id: id, probability: result.policy[id],
                                      actionJSON: String(decoding: object, as: UTF8.self)))
        }
        options.sort { $0.probability == $1.probability ? $0.id < $1.id : $0.probability > $1.probability }
        return Array(options.prefix(count))
    }
}
