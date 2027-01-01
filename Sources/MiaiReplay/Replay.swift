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
    public let model: MiaiModelInfo
    public let requestedHardware: MiaiHardware
    public let configuredHardware: MiaiHardware
    public let variant: MiaiVariant
    public let profile: MiaiProfile
    public let eastOnly: Bool
    public let hands: Int
    public let frames: Int
    public let decisions: [MiaiDecision]
}

/// One projected frame. Forced updates also affect the model's history.
public struct MiaiFrame: Sendable {
    public let prediction: MiaiPrediction
    public let decision: MiaiDecision?
}

/// Feed exactly one ordered MJAI game, including start_game. Own this object on a single
/// actor or serial queue. Create a fresh analyzer after cancellation, invalid data or
/// a failed prediction. A partial projector/KV transition must never be resumed.
public final class MiaiAnalyzer {
    public let profile: MiaiProfile
    public let eastOnly: Bool
    public let seat: Int
    public private(set) var hands = 0
    public private(set) var frames = 0
    private let session: MiaiSession
    private let projector: OpaquePointer
    private let topK: Int
    private var reader: EventReader
    private var failed = false
    private var cells: [Int16]
    private var mask: [UInt8]

    public init(model: MiaiModel, seat: Int, profile: MiaiProfile? = nil,
                eastOnly: Bool = false, topK: Int = 3) throws {
        let variant = model.variant
        let bot = profile ?? (variant == .fourPlayerH ? .h : .a)
        guard (variant == .fourPlayerH) == (bot == .h) else { throw ReplayError.incompatibleProfile }
        guard topK >= 1, topK <= variant.actions else { throw MiaiError.invalidFrame }
        guard (0..<variant.players).contains(seat) else { throw ReplayError.invalidRecording }
        session = try model.makeSession()
        guard let handle = miai_create(Int32(variant.players), Int32(seat), eastOnly ? 1 : 0, bot.rawValue)
        else { throw ReplayError.invalidRecording }
        projector = handle
        self.seat = seat
        self.topK = topK
        self.eastOnly = eastOnly
        self.profile = bot
        reader = EventReader(players: variant.players, assignedSeat: seat)
        cells = Array(repeating: 0, count: variant.keys * variant.slots)
        mask = Array(repeating: 0, count: variant.actions)
    }

    deinit { miai_destroy(projector) }

    /// An optional observer also sees an inferred concealed dealer draw in old recordings.
    /// The returned value only describes the submitted event.
    public func consume(_ json: Data,
                        onFrame: ((Int, MiaiPrediction) throws -> Void)? = nil) throws -> MiaiFrame? {
        guard !failed else { throw ReplayError.invalidSession }
        do {
            try Task.checkCancellation()
            var result: MiaiFrame?
            for event in try reader.read(json) {
                if let saved = reader.eastOnly, saved != eastOnly { throw ReplayError.invalidRecording }
                result = try project(event)
                if let frame = result { try onFrame?(event.line, frame.prediction) }
            }
            return result
        } catch {
            failed = true
            throw error
        }
    }

    fileprivate func project(_ event: Recording.Event) throws -> MiaiFrame? {
        try Task.checkCancellation()
        if event.type == "start_kyoku" {
            hands += 1
            session.reset()
        }
        var choices: UnsafePointer<CChar>?
        let emitted = miai_project(projector, event.json, &cells, cells.count, &mask, mask.count, &choices)
        if emitted == 0 { return nil }
        guard emitted == 1, let choices else { throw ReplayError.invalidEvent(line: event.line) }
        let result = try session.advance(cells: cells.map(Int32.init), legal: mask)
        try Task.checkCancellation()
        let options = try Self.rank(Data(String(cString: choices).utf8), result.policy, mask, topK)
        frames += 1
        let decision = options.isEmpty ? nil : MiaiDecision(line: event.line, hand: hands,
            legalCount: mask.filter { $0 == 1 }.count, options: options)
        return MiaiFrame(prediction: result, decision: decision)
    }

    static func rank(_ data: Data, _ policy: [Float], _ mask: [UInt8],
                             _ count: Int) throws -> [MiaiOption] {
        guard let decision = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actions = decision["actions"] as? [[Any]] else { throw MiaiError.invalidOutput }
        var options = [MiaiOption]()
        for pair in actions {
            guard pair.count == 2, let id = pair[0] as? Int, mask.indices.contains(id), policy.indices.contains(id), mask[id] == 1,
                  let event = pair[1] as? [String: Any] else { throw MiaiError.invalidOutput }
            let object = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
            options.append(MiaiOption(id: id, probability: policy[id],
                                      actionJSON: String(decoding: object, as: UTF8.self)))
        }
        options.sort { $0.probability == $1.probability ? $0.id < $1.id : $0.probability > $1.probability }
        return Array(options.prefix(count))
    }
}

public enum MiaiReplay {
    /// Preflight without loading weights or contacting the network. Validates the
    /// event stream and identifies the seat used by both analysis entry points.
    @discardableResult
    public static func validate(_ recording: Data, players: Int, viewer: Int? = nil) throws -> Int {
        guard players == 3 || players == 4 else { throw ReplayError.invalidRecording }
        return try Recording(data: recording, players: players, viewer: viewer).seat
    }

    /// Validate a host replay that routes restored hands to its own snapshot-aware
    /// engine. The host must first verify its private state, tiles and melds and
    /// supply exactly the one-based lines in those restoration prefixes. This
    /// method returns only a seat. It never authorizes partial Miai inference.
    @discardableResult
    public static func validateForHost(_ recording: Data, players: Int, viewer: Int? = nil,
                                       restoredLines: Set<Int>) throws -> Int {
        guard players == 3 || players == 4 else { throw ReplayError.invalidRecording }
        return try Recording(data: recording, players: players, viewer: viewer, restoredLines: restoredLines).seat
    }

    /// Validate a complete recording before any inference, then use the same projector
    /// and history transitions as incremental analysis. Call off the main thread.
    /// Saved rules take precedence. Without metadata, pass a known length or
    /// omit it to retain the original SDK's half-game default.
    public static func review(
        _ recording: Data, model: MiaiModel, profile: MiaiProfile? = nil,
        eastOnly: Bool? = nil, topK: Int = 3, viewer: Int? = nil,
        onFrame: ((Int, MiaiPrediction) throws -> Void)? = nil
    ) throws -> MiaiReview {
        let recording = try Recording(data: recording, players: model.variant.players, viewer: viewer)
        if let saved = recording.eastOnly, let eastOnly, eastOnly != saved { throw ReplayError.invalidRecording }
        let eastOnly = recording.eastOnly ?? eastOnly ?? false
        let stream = try MiaiAnalyzer(model: model, seat: recording.seat, profile: profile,
                                      eastOnly: eastOnly, topK: topK)
        var decisions = [MiaiDecision]()
        for event in recording.events {
            guard let frame = try stream.project(event) else { continue }
            try onFrame?(event.line, frame.prediction)
            if let decision = frame.decision { decisions.append(decision) }
        }
        return MiaiReview(model: model.descriptor.info, requestedHardware: model.requestedHardware,
                          configuredHardware: model.configuredHardware,
                          variant: model.variant, profile: stream.profile, eastOnly: eastOnly,
                          hands: stream.hands, frames: stream.frames, decisions: decisions)
    }
}
