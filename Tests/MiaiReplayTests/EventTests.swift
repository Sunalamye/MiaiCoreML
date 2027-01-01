import Foundation
import XCTest
import MiaiCoreML
@testable import MiaiReplay

final class EventTests: XCTestCase {
    private let begin = #"{"type":"start_game","id":0,"names":["a","b","c"]}"#
    private let hand = #"{"type":"start_kyoku","bakaze":"E","kyoku":1,"honba":0,"kyotaku":0,"oya":0,"dora_marker":"1s","scores":[35000,35000,35000],"tehais":[["1m","9m","1p","2p","3p","4p","5p","6p","7p","8p","9p","N","W"],[],[]]}"#
    private let draw = #"{"type":"tsumo","actor":0,"pai":"2s"}"#
    private let win = #"{"type":"hora","actor":1,"target":0}"#
    private let discard = #"{"type":"dahai","actor":0,"pai":"2s","tsumogiri":true}"#
    private let end = #"{"type":"end_kyoku"}"#
    private let finish = #"{"type":"end_game"}"#
    private let abort = #"{"type":"ryukyoku"}"#

    private func replacing(_ line: String, _ field: String, _ value: Any?) throws -> String {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        json[field] = value
        return try String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    }

    private func bytes(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

    func testBoundaries() throws {
        let padded = try replacing(begin, "names", ["a", "b", "c", ""])
        let game = try replacing(padded, "is3P", true)
        let paddedHand = hand.replacingOccurrences(of: "[],[]", with: "[],[],[]")
            .replacingOccurrences(of: "35000]", with: "35000,0]")
        let full = [game, paddedHand, draw, discard, win, try replacing(win, "actor", 2), end, finish]
        XCTAssertEqual(try Recording(data: bytes(full), players: 3).events.count, full.count)
        let four = try replacing(padded, "is3P", false)
        let set = [four, paddedHand, draw, discard, #"{"type":"chi","actor":1,"target":0}"#, end, finish]
        XCTAssertEqual(try Recording(data: bytes(set), players: 4).events[4].type, "chi")
        XCTAssertThrowsError(try Recording(data: bytes([four, paddedHand, draw,
            #"{"type":"kita","actor":0}"#, end, finish]), players: 4))
        XCTAssertThrowsError(try Recording(data: bytes([try replacing(game, "names", ["a", "b"]),
            hand, draw, end, finish]), players: 3))
        let valid = [begin, hand, draw, discard, end, finish]
        XCTAssertEqual(try Recording(data: bytes(valid), players: 3).seat, 0)
        let badFields: [(Int, String, Any?)] = [
            (0, "id", true), (0, "id", 3), (0, "id", -1), (0, "names", ["x"]),
            (0, "is3P", 1), (0, "is3P", "true"), (0, "is3P", false), (0, "names", ["a", "b", "c", "d"]),
            (1, "oya", -1), (1, "oya", 3), (1, "kyoku", 0), (1, "kyoku", 4), (1, "bakaze", "X"),
            (1, "honba", -1), (1, "kyotaku", -1), (1, "honba", Int64(Int32.max) + 1),
            (1, "dora_marker", "?"), (1, "dora_marker", ""), (1, "dora_marker", nil),
            (1, "scores", [0, 0]), (1, "scores", [0, 0, 0, 0, 0]), (1, "scores", [0, true, 0]),
            (1, "tehais", [[], [], []]), (1, "tehais", [[], []]), (1, "tehais", [[], [], [], [], []]),
            (2, "pai", "?"), (2, "pai", ""), (2, "actor", -1), (2, "actor", 3),
            (3, "pai", "?"), (3, "pai", ""), (3, "actor", true),
            (2, "__nakiSnapshotConsumed", []), (2, "__nakiSnapshotState", [:]),
            (2, "__nakiFromSnapshot", true)
        ]
        for (index, field, value) in badFields {
            var lines = valid
            lines[index] = try replacing(lines[index], field, value)
            XCTAssertThrowsError(try Recording(data: bytes(lines), players: 3), "\(index) \(field)")
        }
        for invalid in [hand.replacingOccurrences(of: "\"1m\"", with: "\"\""),
                        hand.replacingOccurrences(of: "[],[]", with: "[],[],[],[]"),
                        hand.replacingOccurrences(of: "[],[]", with: "[]")] {
            XCTAssertThrowsError(try Recording(data: bytes([begin, invalid, draw, end, finish]), players: 3))
        }
        for size in [(1 << 20) - 1, 1 << 20] {
            let exact = draw + String(repeating: " ", count: size - draw.utf8.count)
            XCTAssertEqual(try MiaiReplay.validate(bytes([begin, hand, exact, end, finish]), players: 3), 0)
        }
        let large = try replacing(draw, "unused", String(repeating: "x", count: (1 << 20)))
        let invalid = [
            [begin, hand, draw, begin, end, finish], [begin, hand, draw, win, abort, end, finish],
            [begin, hand, draw, abort, win, end, finish], [begin, hand, draw, win, draw, end, finish],
            [begin, hand, draw, win, end, hand, finish], [begin, hand, draw, end, end, finish],
            [begin, hand, draw, end, hand, end, finish], [begin, hand, large, end, finish],
            [begin, hand, draw, try replacing(win, "target", 3), end, finish],
            [begin, hand, draw, #"{"type":"pon","actor":1}"#, end, finish],
            [begin, hand, draw, #"{"type":"daiminkan","actor":1}"#, end, finish],
            [begin, hand, #"{"type":"reach","actor":1}"#, end, finish],
            [begin, hand, #"{"type":"reach_accepted","actor":1}"#, end, finish],
            [begin, hand, #"{"type":"dora","dora_marker":"1s"}"#, end, finish],
            [begin, finish], [begin, hand, finish]
        ]
        for lines in invalid { XCTAssertThrowsError(try Recording(data: bytes(lines), players: 3)) }
        let dora = #"{"type":"dora","dora_marker":"1s"}"#
        let events = [begin, hand, draw, dora, discard, win, end, hand, draw, abort, end, finish]
        XCTAssertEqual(try Recording(data: bytes(events), players: 3).events.count, events.count)
    }

    private func open(_ variant: MiaiVariant) throws -> MiaiModel {
        guard let seed = ProcessInfo.processInfo.environment["MIAI_SEED"] else {
            throw XCTSkip("MIAI_SEED must contain the signed, installed models")
        }
        return try MiaiModelStore(directory: URL(fileURLWithPath: seed))
            .open(variant, preferences: .init(hardware: .cpuOnly))
    }

    func testBoundariesRepeatedRiichiResetsEveryHand() throws {
        let reach = #"{"type":"reach","actor":0}"#
        let ack = #"{"type":"reach_accepted","actor":0}"#
        let other = #"{"type":"reach_accepted","actor":1}"#
        let events = [hand, draw, reach, discard, ack, ack, other, abort, end]
        let data = bytes([begin] + events + events + [finish])
        let input = try Recording(data: data, players: 3)
        XCTAssertEqual(input.events.filter { $0.type == "reach_accepted" }.map(\.line), [6, 8, 15, 17])
        XCTAssertEqual(try MiaiReplay.validate(data, players: 3), 0)
        XCTAssertThrowsError(try MiaiReplay.validate(data, players: 3, viewer: 1))
        XCTAssertThrowsError(try MiaiReplay.validate(data, players: 2))
        let four = try replacing(begin, "names", ["a","b","c","d"])
        let fourHand = hand.replacingOccurrences(of: "[],[]", with: "[],[],[]")
            .replacingOccurrences(of: "35000]", with: "35000,25000]")
        XCTAssertEqual(try MiaiReplay.validate(bytes([four, fourHand, draw, abort, end, finish]), players: 4), 0)
        let late = bytes([begin, hand, draw, discard, win, ack, end, finish])
        XCTAssertThrowsError(try MiaiReplay.validate(late, players: 3))
    }

    func testBoundariesStoredMatchRules() throws {
        for invalid in [1, true, NSNull(), "west", "", "East"] as [Any] {
            let opening = try replacing(begin, "__nakiMatchLength", invalid)
            XCTAssertThrowsError(try Recording(data: bytes([opening, hand, draw, abort, end, finish]), players: 3)) {
                XCTAssertEqual($0 as? ReplayError, .invalidEvent(line: 1))
            }
        }
        let changed = try replacing(draw, "__nakiMatchLength", "east")
        XCTAssertThrowsError(try Recording(data: bytes([begin, hand, changed, abort, end, finish]), players: 3)) {
            XCTAssertEqual($0 as? ReplayError, .invalidEvent(line: 3))
        }
        XCTAssertNil(try Recording(data: bytes([begin, hand, draw, abort, end, finish]), players: 3).eastOnly)
        for length in ["east", "south"] {
            let opening = try replacing(begin, "__nakiMatchLength", length)
            XCTAssertEqual(try MiaiReplay.validate(bytes([opening, hand, draw, abort, end, finish]), players: 3), 0)
            let game = try Recording(data: bytes([opening, hand, draw, abort, end, finish]), players: 3)
            XCTAssertEqual(game.eastOnly, length == "east")
            XCTAssertFalse(try XCTUnwrap(game.events.first).json.contains("__naki"))
        }
    }

    func testReviewStoredRulesAndIdentity() throws {
        let model = try open(.threePlayer)
        let old = bytes([begin, hand, draw, abort, end, finish])
        XCTAssertFalse(try MiaiReplay.review(old, model: model).eastOnly)
        for east in [true, false] {
            let opening = try replacing(begin, "__nakiMatchLength", east ? "east" : "south")
            let game = bytes([opening, hand, draw, abort, end, finish])
            let report = try MiaiReplay.review(game, model: model)
            XCTAssertEqual(report.eastOnly, east)
            XCTAssertEqual(report.model, model.descriptor.info)
            XCTAssertEqual(report.requestedHardware, model.requestedHardware)
            XCTAssertEqual(report.configuredHardware, model.configuredHardware)
            let expected = try MiaiReplay.review(old, model: model, eastOnly: east)
            XCTAssertEqual(report.decisions.first?.options.first?.probability,
                           expected.decisions.first?.options.first?.probability)
            XCTAssertEqual(try MiaiReplay.review(game, model: model, eastOnly: east).eastOnly, east)
            var called = false
            XCTAssertThrowsError(try MiaiReplay.review(game, model: model, eastOnly: !east) { _, _ in called = true }) {
                XCTAssertEqual($0 as? ReplayError, .invalidRecording)
            }
            XCTAssertFalse(called)
            let conflicting = try MiaiAnalyzer(model: model, seat: 0, eastOnly: !east)
            XCTAssertThrowsError(try conflicting.consume(Data(opening.utf8))) {
                XCTAssertEqual($0 as? ReplayError, .invalidRecording)
            }
            XCTAssertThrowsError(try conflicting.consume(Data(hand.utf8))) {
                XCTAssertEqual($0 as? ReplayError, .invalidSession)
            }
            let live = try MiaiAnalyzer(model: model, seat: 0, eastOnly: east)
            XCTAssertNil(try live.consume(Data(opening.utf8)))
        }
    }

    func testReviewProfileAndObserver() throws {
        let model = try open(.threePlayer)
        let game = bytes([begin, hand, draw, abort, end, finish])
        func first(_ profile: MiaiProfile, _ east: Bool) throws -> [Float] {
            var output: [Float]?
            let review = try MiaiReplay.review(game, model: model, profile: profile, eastOnly: east) { line, frame in
                if line == 3 { output = frame.policy }
            }
            XCTAssertEqual(review.eastOnly, east)
            XCTAssertEqual(review.profile, profile)
            return try XCTUnwrap(output)
        }
        let a = try first(.a, false)
        XCTAssertNotEqual(a, try first(.b, false))
        XCTAssertNotEqual(a, try first(.c, false))
        XCTAssertNotEqual(a, try first(.a, true))
        let stream = try MiaiAnalyzer(model: model, seat: 0)
        for line in [begin, hand] { _ = try stream.consume(Data(line.utf8)) }
        XCTAssertThrowsError(try stream.consume(Data(draw.utf8)) { _, _ in throw CancellationError() })
        XCTAssertThrowsError(try stream.consume(Data(abort.utf8))) {
            XCTAssertEqual($0 as? ReplayError, .invalidSession)
        }
        let anonymous = try replacing(begin, "id", nil)
        let input = bytes([anonymous, hand, draw, abort, end, finish])
        XCTAssertEqual(try MiaiReplay.review(input, model: model, viewer: 0).decisions.first?.line, 3)
    }

    func testReview() throws {
        let model = try open(.threePlayer)
        let lines = [begin, hand, draw, abort, end, hand, draw, abort, end, finish]
        XCTAssertEqual(try MiaiReplay.validate(bytes(lines), players: 3), 0, "Both complete hands must be accepted")
        var predictions = [Int: MiaiPrediction]()
        let report = try MiaiReplay.review(bytes(lines), model: model, profile: .b, eastOnly: true, topK: 2) {
            predictions[$0] = $1
        }
        XCTAssertEqual(report.frames, 4)
        XCTAssertEqual(report.hands, 2)
        XCTAssertEqual(report.decisions.map(\.line), [3, 7])
        XCTAssertEqual(report.decisions.map(\.hand), [1, 2])
        XCTAssertEqual(report.profile, .b)
        XCTAssertTrue(report.eastOnly)
        XCTAssertEqual(report.variant, .threePlayer)
        let first = try XCTUnwrap(report.decisions.first)
        XCTAssertEqual(first.options.count, 2)
        XCTAssertEqual(first.legalCount, predictions[3]?.policy.filter { $0 > 0 }.count)
        XCTAssertEqual(predictions[3]?.policy, predictions[7]?.policy)
        let stream = try MiaiAnalyzer(model: model, seat: 0, profile: .b, eastOnly: true, topK: 2)
        // Batch and streaming share a projector. Inspect the actual KV session too.
        let session = try XCTUnwrap(Mirror(reflecting: stream).descendant("session") as? MiaiSession)
        var recorded = [Int]()
        for (index, line) in lines.enumerated() {
            if let frame = try stream.consume(Data(line.utf8)) {
                XCTAssertEqual(session.frameCount, recorded.count % 2 + 1)
                recorded.append(index + 1)
                let reference = try XCTUnwrap(predictions[index + 1])
                XCTAssertEqual(frame.prediction.logits, reference.logits)
                XCTAssertEqual(frame.prediction.policy, reference.policy)
                XCTAssertEqual(frame.prediction.danger, reference.danger)
                if let decision = frame.decision {
                    let expected = report.decisions.first { $0.line == index + 1 }
                    XCTAssertEqual(expected?.options.map(\.id), decision.options.map(\.id))
                    XCTAssertEqual(expected?.options.map(\.actionJSON), decision.options.map(\.actionJSON))
                    XCTAssertEqual(decision.options.first?.id, reference.bestAction)
                    XCTAssertEqual(decision.options.first?.probability, reference.policy[reference.bestAction])
                }
            }
        }
        XCTAssertEqual(recorded, [3, 4, 7, 8])
        XCTAssertEqual(stream.frames, 4)
        XCTAssertEqual(stream.hands, 2)
        XCTAssertEqual(stream.profile, .b)
        XCTAssertEqual(stream.seat, 0)
        XCTAssertTrue(stream.eastOnly)
        for invalid in [-1, 3] { XCTAssertThrowsError(try MiaiAnalyzer(model: model, seat: invalid)) }
        for invalid in [0, 410] { XCTAssertThrowsError(try MiaiAnalyzer(model: model, seat: 0, topK: invalid)) }
        XCTAssertEqual(try MiaiAnalyzer(model: model, seat: 0).profile, .a)
        XCTAssertThrowsError(try MiaiAnalyzer(model: model, seat: 0, profile: .h))
        let h = try open(.fourPlayerH)
        XCTAssertEqual(try MiaiAnalyzer(model: h, seat: 1).profile, .h)
        XCTAssertThrowsError(try MiaiAnalyzer(model: h, seat: 0, profile: .c))
        let wrongSeat = try MiaiAnalyzer(model: model, seat: 1)
        XCTAssertThrowsError(try wrongSeat.consume(Data(begin.utf8)))
        XCTAssertThrowsError(try wrongSeat.consume(Data(begin.utf8))) {
            XCTAssertEqual($0 as? ReplayError, .invalidSession)
        }
        let bad = try MiaiAnalyzer(model: model, seat: 0)
        XCTAssertNil(try bad.consume(Data(begin.utf8)))
        XCTAssertNil(try bad.consume(Data(hand.utf8)))
        XCTAssertThrowsError(try bad.consume(Data(try replacing(draw, "pai", "invalid").utf8)))
        XCTAssertThrowsError(try bad.consume(Data(draw.utf8))) {
            XCTAssertEqual($0 as? ReplayError, .invalidSession)
        }
        var started = false
        XCTAssertThrowsError(try MiaiReplay.review(bytes(lines + [draw]), model: model) { _, _ in started = true })
        XCTAssertFalse(started)

        func rank(_ pairs: String) throws -> [Int] {
            try MiaiAnalyzer.rank(Data("{\"actions\":[\(pairs)]}".utf8), [0.4, 0.4, 0.2], [1, 1, 1, 0], 3).map(\.id)
        }
        XCTAssertEqual(try rank("[2,{}],[1,{}],[0,{}]"), [0, 1, 2])
        for malformed in ["[1]", "[3,{}]", "[4,{}]", "[-1,{}]", "[1,1]"] {
            XCTAssertThrowsError(try rank(malformed))
        }
        XCTAssertThrowsError(try MiaiAnalyzer.rank(Data(#"{"actions":[[0,{}]]}"#.utf8), [0.2], [0], 1))
    }

    func testBoundariesAtMissingDealerDrawAndWin() throws {
        let nonDealer = try replacing(hand, "oya", 1)
        let opponent = try replacing(discard, "actor", 1)
        let explicit = #"{"type":"tsumo","actor":1,"pai":"?"}"#
        let noID = try replacing(begin, "id", nil)
        let abbreviated = [begin, nonDealer, opponent, draw, end, finish]
        let expanded = [begin, nonDealer, explicit, opponent, draw, end, finish]
        XCTAssertEqual(try MiaiReplay.validate(bytes(abbreviated), players: 3), 0)
        XCTAssertEqual(try MiaiReplay.validate(bytes(expanded), players: 3), 0)
        let first = try Recording(data: bytes(abbreviated), players: 3)
        let second = try Recording(data: bytes(expanded), players: 3)
        XCTAssertEqual(first.events.map(\.json), second.events.map(\.json))
        XCTAssertEqual(first.events.map(\.type), ["start_game", "start_kyoku", "tsumo", "dahai", "tsumo", "end_kyoku", "end_game"])
        XCTAssertEqual(first.events.map(\.line), [1, 2, 3, 3, 4, 5, 6])
        let spectator = bytes([noID, hand, draw, end, finish])
        XCTAssertThrowsError(try Recording(data: spectator, players: 3))
        XCTAssertEqual(try Recording(data: spectator, players: 3, viewer: 0).seat, 0)
        XCTAssertThrowsError(try Recording(data: bytes(abbreviated), players: 3, viewer: 2))
        XCTAssertThrowsError(try Recording(data: bytes([begin, hand, discard, end, finish]), players: 3))
        XCTAssertThrowsError(try Recording(data: bytes([begin, nonDealer, draw, end, finish]), players: 3))
        for kind in ["reach", "ankan", "nukidora", "kita", "hora"] {
            let event = try replacing(try replacing(win, "actor", 1), "type", kind)
            let opener = try replacing(event, "target", 1)
            let lines = [begin, nonDealer, opener] + (kind == "hora" ? [] : [opponent]) + [end, finish]
            let result = try Recording(data: bytes(lines), players: 3)
            XCTAssertEqual(result.events[2].json, second.events[2].json)
            XCTAssertEqual(result.events[2].type, "tsumo")
            XCTAssertEqual(result.events[3].type, kind == "nukidora" ? "kita" : kind)
        }
        let secondWin = try replacing(win, "actor", 2)
        let prefix = [begin, hand, draw, discard, win]
        let settlement = bytes(prefix + [win, secondWin, secondWin, end, finish])
        XCTAssertEqual(try MiaiReplay.validate(settlement, players: 3), 0, "Accept redelivery and multiple winners")
        let repeated = try Recording(data: settlement, players: 3)
        XCTAssertEqual(repeated.events.filter { $0.type == "hora" }.map(\.line), [5, 7])
        for bad in [#"{"type":"dora","dora_marker":"3s"}"#, try replacing(win, "pai", "2s"),
                    try replacing(secondWin, "target", 1), try replacing(secondWin, "target", 2),
                    try replacing(secondWin, "actor", 0)] {
            XCTAssertThrowsError(try Recording(data: bytes(prefix + [bad, end, finish]), players: 3))
        }
        let selfDraw = try replacing(win, "actor", 0)
        XCTAssertThrowsError(try Recording(data: bytes([begin, hand, draw, selfDraw, win, end, finish]), players: 3))
        let badOpening = #"{"type":"pon","actor":1,"target":0}"#
        XCTAssertThrowsError(try Recording(data: bytes([begin, nonDealer, badOpening, end, finish]), players: 3))
    }

    func testReviewHiddenDrawAndRepeatedSettlements() throws {
        let model = try open(.threePlayer)
        let nonDealer = try replacing(hand, "oya", 1)
        let opponent = try replacing(discard, "actor", 1)
        let implicit = [begin, nonDealer, opponent, draw, end, finish]
        let full = [begin, nonDealer, #"{"type":"tsumo","actor":1,"pai":"?"}"#, opponent, draw, end, finish]
        var policies = [[Float]]()
        let report = try MiaiReplay.review(bytes(full), model: model) { _, prediction in policies.append(prediction.policy) }
        var indices = [Int]()
        let stream = try MiaiAnalyzer(model: model, seat: 0)
        for line in implicit {
            _ = try stream.consume(Data(line.utf8)) { line, prediction in
                if indices.count < policies.count { XCTAssertEqual(prediction.policy, policies[indices.count]) }
                indices.append(line)
            }
        }
        XCTAssertEqual(indices, [3, 3, 4])
        XCTAssertEqual(stream.frames, report.frames)
        XCTAssertEqual(stream.frames, 3)
        XCTAssertEqual(try MiaiReplay.review(bytes(implicit), model: model).decisions.last?.line, 4)
        let other = try replacing(win, "actor", 2)
        let terminal = [begin, hand, draw, discard, win, win, other, end, finish]
        let result = try MiaiReplay.review(bytes(terminal), model: model)
        XCTAssertEqual(result.frames, 4)
        XCTAssertEqual(result.decisions.map(\.line), [3])
    }
}
extension EventTests {
    func testReviewTemporaryRuleIsNotAnAuthoritativeMatchLength() throws {
        let model = try open(.threePlayer)
        for east in [true, false] {
            let header = try replacing(begin, "__nakiMatchLength", east ? "east" : "south")
            let temporary = try replacing(header, "__nakiTemporaryLength", true)
            let recording = bytes([temporary, hand, draw, abort, end, finish])
            let parsed = try Recording(data: recording, players: 3)
            XCTAssertNil(parsed.eastOnly)
            let live = try MiaiAnalyzer(model: model, seat: 0, eastOnly: !east)
            XCTAssertNoThrow(try live.consume(Data(temporary.utf8)))
            XCTAssertEqual(try MiaiReplay.review(recording, model: model, eastOnly: !east).eastOnly, !east)
            let fixed = try replacing(header, "__nakiTemporaryLength", false)
            let known = bytes([fixed, hand, draw, abort, end, finish])
            XCTAssertEqual(try Recording(data: known, players: 3).eastOnly, east)
            XCTAssertThrowsError(try MiaiReplay.review(known, model: model, eastOnly: !east))
        }
    }

    func testRejectMisplacedOrMalformedTemporaryMetadata() throws {
        let key = "__nakiTemporaryLength"
        let valid = try replacing(begin, "__nakiMatchLength", "south")
        for flag in [1, 0, "true", NSNull()] as [Any] {
            let header = try replacing(valid, key, flag)
            XCTAssertThrowsError(try MiaiReplay.validate(bytes([header, hand, draw, abort, end, finish]), players: 3))
        }
        for misplaced in [try replacing(begin, key, true), try replacing(begin, key, false)] {
            XCTAssertThrowsError(try MiaiReplay.validate(bytes([misplaced, hand, draw, abort, end, finish]), players: 3))
        }
        let bad = try replacing(hand, key, true)
        XCTAssertThrowsError(try MiaiReplay.validate(bytes([valid, bad, draw, abort, end, finish]), players: 3))
        let invalid = try replacing(try replacing(begin, "__nakiMatchLength", "north"), key, true)
        XCTAssertThrowsError(try MiaiReplay.validate(bytes([invalid, hand, draw, abort, end, finish]), players: 3))
    }
}
extension EventTests {
    func testBoundariesHostSnapshotPreflightNeverEnablesMiaiInference() throws {
        let model = try open(.threePlayer)
        let marker = "__nakiFromSnapshot"
        let restored = try replacing(try replacing(hand, "oya", 1), marker, true)
        let snapshotDraw = try replacing(draw, marker, true)
        let rows = [begin, restored, snapshotDraw, abort, end, hand, draw, abort, end, finish]
        let file = bytes(rows)
        XCTAssertEqual(try MiaiReplay.validateForHost(file, players: 3, restoredLines: [2, 3]), 0)
        let four = try replacing(begin, "names", ["a","b","c","d"])
        let fourHand = restored.replacingOccurrences(of: "[],[]", with: "[],[],[]")
            .replacingOccurrences(of: "35000]", with: "35000,35000]")
        let fourData = bytes([four, fourHand, snapshotDraw, abort, end, finish])
        XCTAssertEqual(try MiaiReplay.validateForHost(fourData, players: 4, restoredLines: [2,3]), 0)
        XCTAssertThrowsError(try MiaiReplay.validate(fourData, players: 4))
        let interrupted = try replacing(hand, "__nakiSnapshotState", ["a": 1])
        XCTAssertThrowsError(try MiaiReplay.validate(bytes([begin, interrupted, draw, end, finish]), players: 3))
        XCTAssertThrowsError(try MiaiReplay.validateForHost(bytes([begin, interrupted, draw, end, finish]),
                                                           players: 3, restoredLines: [2]))
        XCTAssertThrowsError(try MiaiReplay.validate(file, players: 3)) {
            XCTAssertEqual($0 as? ReplayError, .unsupportedSnapshot(line: 2))
        }
        XCTAssertThrowsError(try MiaiReplay.review(file, model: model))
        let live = try MiaiAnalyzer(model: model, seat: 0)
        XCTAssertNil(try live.consume(Data(begin.utf8)))
        XCTAssertThrowsError(try live.consume(Data(restored.utf8)))
        for invalid in [Set<Int>(), [2], [3], [1,2,3], [2,3,100], [0,2,3]] {
            XCTAssertThrowsError(try MiaiReplay.validateForHost(file, players: 3, restoredLines: invalid))
        }
        XCTAssertThrowsError(try MiaiReplay.validateForHost(file, players: 3, viewer: 1, restoredLines: [2,3]))
        XCTAssertThrowsError(try MiaiReplay.validateForHost(file, players: 2, restoredLines: [2,3]))
        let incomplete = try replacing(restored, "tehais", [Array(repeating:"1s", count: 10), [], []])
        let data = bytes([begin, incomplete, draw, end, finish])
        XCTAssertEqual(try MiaiReplay.validateForHost(data, players: 3, restoredLines: [2]), 0)
        for count in [0,14] {
            let invalid = try replacing(restored, "tehais", [Array(repeating:"1s", count: count), [], []])
            let file = bytes([begin, invalid, draw, end, finish])
            XCTAssertThrowsError(try MiaiReplay.validateForHost(file, players: 3, restoredLines: [2]))
        }
        for flag in [false, 1, "true", NSNull()] as [Any] {
            let wrong = try replacing(restored, marker, flag)
            XCTAssertThrowsError(try MiaiReplay.validateForHost(bytes([begin, wrong, draw, end, finish]),
                                                               players: 3, restoredLines: [2]))
        }
        let late = try replacing(draw, marker, true)
        let metadata = try replacing(late, "__nakiSnapshotConsumed", ["E"])
        let impossible = try replacing(discard, marker, true)
        for (bad, marked) in [([begin, hand, late, end, finish], [3]),
                              ([begin, restored, metadata, end, finish], [2,3]),
                              ([begin, restored, impossible, end, finish], [2,3]),
                              ([begin, restored, draw, late, end, finish], [2,4]),
                              (Array(rows.dropLast()), [2,3]),
                              ([begin, restored, draw, end, hand, discard, end, finish], [2])] {
            XCTAssertThrowsError(try MiaiReplay.validateForHost(bytes(bad), players: 3, restoredLines: Set(marked)))
        }
    }
}
extension EventTests {
    func testBoundariesBeforeRestorationAndBeforeAnyPlay() throws {
        let marker = "__nakiFromSnapshot"
        for type in ["chi", "pon", "daiminkan", "ankan", "dora", "tsumo"] {
            let row = try replacing(try replacing(draw, "type", type), marker, true)
            var reader = EventReader(players: 4, assignedSeat: 0)
            XCTAssertThrowsError(try reader.read(Data(row.utf8), restoring: true)) {
                XCTAssertEqual($0 as? ReplayError, .invalidEvent(line: 1), type)
            }
            XCTAssertNil(reader.viewer)
            XCTAssertFalse(reader.finished)
        }
        for rows in [[end], [begin, end], [begin, hand, end], [begin, hand, draw, end, hand, end]] {
            XCTAssertThrowsError(try MiaiReplay.validate(bytes(rows), players: 3)) {
                XCTAssertEqual($0 as? ReplayError, .invalidEvent(line: rows.count))
            }
        }
        let restored = try replacing(hand, marker, true)
        XCTAssertThrowsError(try MiaiReplay.validateForHost(bytes([begin, restored, end, finish]),
                                                           players: 3, restoredLines: [2])) {
            XCTAssertEqual($0 as? ReplayError, .invalidEvent(line: 3))
        }
        XCTAssertEqual(try MiaiReplay.validate(bytes([begin, hand, draw, end, finish]), players: 3), 0)
    }
}
