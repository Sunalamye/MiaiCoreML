import Foundation
import MiaiCoreML

public enum ReplayError: Error, Equatable, LocalizedError {
    case invalidSession, invalidRecording, invalidEvent(line: Int), unsupportedSnapshot(line: Int), incompatibleProfile

    public var errorDescription: String? {
        switch self {
        case .invalidSession: return "Restart analysis from the beginning of a complete round."
        case .invalidRecording: return "A complete MJAI recording and matching player count are required."
        case .invalidEvent(let line): return "Invalid or unsupported MJAI event at line \(line)."
        case .unsupportedSnapshot(let line): return "Partial round snapshot at line \(line) cannot be replayed."
        case .incompatibleProfile: return "Scoring profile does not match this model."
        }
    }
}

struct Recording {
    struct Event {
        let line: Int
        let type: String
        let json: String
    }
    let seat: Int
    let events: [Event]
    let eastOnly: Bool?

    /// Parse the entire recording before starting inference. Never skip a malformed line.
    init(data: Data, players: Int, viewer: Int? = nil, restoredLines: Set<Int> = []) throws {
        var pending = restoredLines
        var reader = EventReader(players: players, assignedSeat: viewer)
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        var entries = [Event]()
        for (i, bytes) in lines.enumerated() {
            if bytes.isEmpty && i == lines.count - 1 { continue }
            try Task.checkCancellation()
            let restored = pending.remove(i + 1) != nil
            entries.append(contentsOf: try reader.read(Data(bytes), restoring: restored))
        }
        guard let viewer = reader.viewer, reader.finished, pending.isEmpty else { throw ReplayError.invalidRecording }
        eastOnly = reader.eastOnly
        seat = viewer
        events = entries
    }
}

/// One viewer, one chronological event sequence. A failed reader is discarded.
struct EventReader {
    private let players: Int
    private let assignedSeat: Int?
    private var firstDraw: Int?
    private var acceptedRiichi = Set<Int>()
    private var winners: [Int: String] = [:]
    private var losingSeat: Int?
    private(set) var viewer: Int?
    private(set) var eastOnly: Bool?
    private(set) var finished = false
    private var round = false
    private var restoringPrefix = false
    private var line = 0
    private var hands = 0
    private var activity = false
    private var terminal: String?
    private let actorEvents: Set<String> = ["tsumo", "dahai", "reach", "reach_accepted", "chi",
                                            "pon", "daiminkan", "ankan", "kakan", "kita", "hora"]

    init(players: Int, assignedSeat: Int? = nil) {
        self.players = players
        self.assignedSeat = assignedSeat
    }

    private static func integer(_ field: Any?) -> Int? {
        guard let number = field as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = field as? Int, Int32(exactly: value) != nil else { return nil }
        return value
    }

    private static func boolean(_ field: Any?) -> Bool? {
        guard let number = field as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func temporaryRule(_ event: [String: Any], invalid: ReplayError) throws -> Bool {
        guard let flag = event["__nakiTemporaryLength"] else { return false }
        guard let temporary = boolean(flag) else { throw invalid }
        return temporary
    }

    mutating func read(_ bytes: Data, restoring: Bool = false) throws -> [Recording.Event] {
        var entries = [Recording.Event]()
        line += 1
        let invalid = ReplayError.invalidEvent(line: line)
        guard !finished, !bytes.isEmpty, bytes.count <= 1 << 20,
              var event = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              var kind = event["type"] as? String else { throw invalid }
        let marked = Self.boolean(event["__nakiFromSnapshot"]) == true
        let metadata = event["__nakiSnapshotState"] != nil || event["__nakiSnapshotConsumed"] != nil
        if restoring {
            // This branch is only used by the host preflight. Analysis always
            // uses the default strict reader, even after a successful preflight.
            guard marked else { throw invalid }
            if kind != "start_kyoku" {
                guard restoringPrefix, !metadata,
                      ["chi", "pon", "daiminkan", "ankan", "dora", "tsumo"].contains(kind) else { throw invalid }
            }
        } else if event["__nakiFromSnapshot"] != nil || metadata {
            throw ReplayError.unsupportedSnapshot(line: line)
        }
        restoringPrefix = restoring
        // A one-game answer is provenance, not an authenticated rule for later reviews.
        if let saved = event["__nakiMatchLength"] {
            guard kind == "start_game", let value = saved as? String,
                  value == "east" || value == "south" else { throw invalid }
            let temporary = try Self.temporaryRule(event, invalid: invalid)
            if !temporary { eastOnly = value == "east" }
        } else if event["__nakiTemporaryLength"] != nil {
            throw invalid
        }
        event = event.filter { !$0.key.hasPrefix("__naki") }
        if kind == "nukidora" {
            kind = "kita"
            event["type"] = kind
            event["pai"] = "N"
        }
        switch kind {
        case "start_game":
            let explicit = event["id"] == nil ? assignedSeat : Self.integer(event["id"])
            guard line == 1, let id = explicit, (0..<players).contains(id),
                  assignedSeat == nil || assignedSeat == id,
                  let names = event["names"] as? [String] else { throw invalid }
            guard event["is3P"] == nil || Self.boolean(event["is3P"]) != nil else { throw invalid }
            let tableSize = Self.boolean(event["is3P"]).map { $0 ? 3 : 4 } ?? names.count
            guard players == tableSize, names.count == players || (players == 3 && names.count == 4) else {
                throw ReplayError.invalidRecording
            }
            viewer = id
            event = ["type": kind] // names, identifiers and unrelated metadata never reach the projector
        case "start_kyoku":
            guard let id = viewer, !round, let hands = event["tehais"] as? [[String]],
                  hands.count >= players, hands.count <= 4,
                  restoring ? (1...13).contains(hands[id].count) : hands[id].count == 13,
                  !hands[id].contains("?"), !hands[id].contains(""),
                  let scores = event["scores"] as? [Any], scores.count >= players, scores.count <= 4,
                  scores.allSatisfy({ Self.integer($0) != nil }),
                  let dealer = Self.integer(event["oya"]), (0..<players).contains(dealer),
                  let wind = event["bakaze"] as? String, ["E", "S", "W", "N"].contains(wind),
                  let dora = event["dora_marker"] as? String, dora != "?", !dora.isEmpty,
                  let honba = Self.integer(event["honba"]), honba >= 0,
                  let deposits = Self.integer(event["kyotaku"]), deposits >= 0 else { throw invalid }
            var privateHands = Array(repeating: Array(repeating: "?", count: 13), count: players)
            privateHands[id] = hands[id]
            event["tehais"] = privateHands
            guard let kyoku = Self.integer(event["kyoku"]), (1...players).contains(kyoku) else { throw invalid }
            firstDraw = restoring ? nil : dealer
            winners.removeAll()
            acceptedRiichi.removeAll()
            losingSeat = nil
            activity = false
            terminal = nil
            round = true
        case "end_kyoku":
            guard round, activity else { throw invalid }
            hands += 1
            round = false
        case "end_game":
            guard !round, hands > 0 else { throw invalid }
            finished = true
        default:
            guard round, actorEvents.contains(kind) || kind == "dora" || kind == "ryukyoku",
                  terminal == nil || (terminal == "hora" && kind == "hora"),
                  kind != "kita" || players == 3, kind != "chi" || players == 4 else { throw invalid }
            if kind == "hora" || kind == "ryukyoku" { terminal = kind }
            if actorEvents.contains(kind) {
                guard let actor = Self.integer(event["actor"]), (0..<players).contains(actor) else { throw invalid }
                if let dealer = firstDraw {
                    guard actor == dealer else { throw invalid }
                    if kind != "tsumo" {
                        // Older Naki exports start with an opponent dealer's discard,
                        // riichi, closed kan, north extraction or win. Advance the wall
                        // and the temporal state, without fabricating a private tile.
                        guard dealer != viewer, ["dahai", "reach", "ankan", "kita", "hora"].contains(kind)
                        else { throw invalid }
                        entries.append(Recording.Event(line: line, type: "tsumo",
                            json: #"{"actor":\#(dealer),"pai":"?","type":"tsumo"}"#))
                    }
                    firstDraw = nil
                }
                // A duplicate acknowledgment must not debit the stick twice.
                if kind == "reach_accepted", !acceptedRiichi.insert(actor).inserted { return [] }
                if kind == "hora" || kind == "chi" || kind == "pon" || kind == "daiminkan" {
                    guard let target = Self.integer(event["target"]), (0..<players).contains(target) else {
                        throw invalid
                    }
                    if kind == "hora" {
                        // Mikiri emits one settlement per DISTINCT winner (including
                        // each ron). A redelivery must not score that winner twice.
                        let encoded = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
                        let value = String(decoding: encoded, as: UTF8.self)
                        if let previous = winners[actor] {
                            guard previous == value else { throw invalid }
                            return []
                        }
                        if let seat = losingSeat {
                            guard target == seat, actor != target, winners[target] == nil else { throw invalid }
                        }
                        losingSeat = target
                        winners[actor] = value
                    }
                }
                if kind == "tsumo" && actor != viewer {
                    event["pai"] = "?"
                } else if kind == "tsumo" || kind == "dahai" {
                    guard let tile = event["pai"] as? String, tile != "?", !tile.isEmpty else { throw invalid }
                }
            }
            if kind != "reach" && kind != "dora" && kind != "reach_accepted" { activity = true }
        }
        let normalized = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        entries.append(Recording.Event(line: line, type: kind, json: String(decoding: normalized, as: UTF8.self)))
        return entries
    }
}
