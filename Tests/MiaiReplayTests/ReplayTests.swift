import Foundation
import XCTest
import MiaiCoreML
@testable import MiaiReplay

final class ReplayTests: XCTestCase {
    let game = #"{"type":"start_game","id":0,"names":["you","a","b"],"is3P":true}"#
    let hand = #"{"type":"start_kyoku","bakaze":"E","kyoku":1,"honba":0,"kyotaku":0,"oya":0,"dora_marker":"1s","scores":[35000,35000,35000],"tehais":[["1m","9m","1p","2p","3p","4p","5p","6p","7p","8p","9p","N","W"],["F"],["C"]]}"#
    let draw = #"{"type":"tsumo","actor":0,"pai":"2s"}"#
    let finish = [#"{"type":"end_kyoku"}"#, #"{"type":"end_game"}"#]

    private func bytes(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

    func testNormalizeNorthAndStripOtherPlayersPrivateData() throws {
        let lines = [game, hand, draw, #"{"type":"nukidora","actor":0,"__nakiOplistSequence":71}"#,
                     #"{"type":"tsumo","actor":2,"pai":"7s"}"#, #"{"type":"ryukyoku"}"#] + finish
        XCTAssertEqual(try MiaiReplay.validate(bytes(lines), players: 3), 0, "Accept the legacy north action")
        let result = try Recording(data: bytes(lines), players: 3)
        XCTAssertEqual(result.events.count, lines.count)
        XCTAssertFalse(result.events[0].json.contains("names"))
        XCTAssertFalse(result.events[1].json.contains(#""F""#))
        XCTAssertEqual(result.events[3].type, "kita")
        XCTAssertFalse(result.events[3].json.contains("__naki"))
        XCTAssertTrue(result.events[3].json.contains(#""pai":"N""#))
        XCTAssertTrue(result.events[4].json.contains(#""pai":"?""#))
        XCTAssertEqual(result.events[5].type, "ryukyoku")
        XCTAssertEqual(result.events[5].line, 6)
    }

    func testRejectBrokenPartialAndWrongTableBeforeReview() throws {
        let hidden = draw.replacingOccurrences(of: "2s", with: "?")
        let invalid = [
            [], [game, hand, draw], [game, draw] + finish, [game, hand, "", draw] + finish,
            [game, hand, hand, draw] + finish, [game, hand, draw] + finish + [draw],
            [game, hand] + finish, [game, hand, hidden] + finish,
            [game, hand, #"{"type":"unexpected"}"#] + finish,
            [game, hand, #"{"type":"chi","actor":0}"#] + finish,
            [game, hand, #"{"type":"tsumo","actor":3}"#] + finish,
            [game, hand, #"{"type":"tsumo","actor":true}"#] + finish,
            [game, hand, #"{"type":"ryukyoku"}"#, draw] + finish,
            [game, hand.replacingOccurrences(of: "1m", with: "?"), draw] + finish,
            [game, hand, "not-json", draw] + finish
        ]
        for lines in invalid {
            XCTAssertThrowsError(try Recording(data: bytes(lines), players: 3))
        }
        XCTAssertThrowsError(try Recording(data: bytes([game, hand, draw] + finish), players: 4)) {
            XCTAssertEqual($0 as? ReplayError, .invalidRecording)
        }
        XCTAssertThrowsError(try Recording(data: bytes([game, hand, #"{"type":"dahai","__nakiFromSnapshot":true}"#]
                                                       + finish), players: 3)) {
            XCTAssertEqual($0 as? ReplayError, .unsupportedSnapshot(line: 3))
        }
    }

    func testRecordedFullHandsAndProfiles() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let releases = env["MIAI_DOWNLOADS"], let fixtures = env["MIAI_FIXTURES"] else {
            throw XCTSkip("Set MIAI_DOWNLOADS and MIAI_FIXTURES for complete replay checks.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try MiaiModelStore(directory: root)
        let mirror = URL(fileURLWithPath: releases)
        try await store.refreshCatalog(from: mirror)
        for variant in MiaiVariant.allCases {
            try await store.install(variant, from: mirror)
            let model = try store.open(variant, preferences: .init(hardware: .cpuOnly))
            let sanma = variant == .threePlayer
            let name = sanma ? "replay-sanma-20261009-164439.mjai.jsonl" : "replay-20260803-020304.mjai.jsonl"
            let data = try Data(contentsOf: URL(fileURLWithPath: fixtures).appendingPathComponent(name))
            var seen = 0
            let result = try MiaiReplay.review(data, model: model) { _, frame in
                seen += 1
                XCTAssertEqual(frame.policy.reduce(0, +), 1, accuracy: 1e-5)
            }
            XCTAssertEqual(seen, result.frames)
            XCTAssertEqual(result.hands, sanma ? 9 : 2)
            XCTAssertEqual(result.frames, sanma ? 852 : 224)
            XCTAssertEqual(result.decisions.count, sanma ? 156 : 32)
            XCTAssertEqual(result.decisions.filter { $0.legalCount > 1 }.count, sanma ? 154 : 24)
            XCTAssertTrue(result.decisions.allSatisfy { !$0.options.isEmpty && $0.options.count <= 3 })
            let incompatible: MiaiProfile = variant == .fourPlayerH ? .a : .h
            XCTAssertThrowsError(try MiaiReplay.review(data, model: model, profile: incompatible)) {
                XCTAssertEqual($0 as? ReplayError, .incompatibleProfile)
            }
            XCTAssertThrowsError(try MiaiReplay.review(data, model: model, topK: 0))
            if sanma {
                let summary = try MiaiReplay.review(bytes([game, hand, draw, #"{"type":"ryukyoku"}"#] + finish),
                                                    model: model, profile: .b, eastOnly: true, topK: 1)
                XCTAssertTrue(summary.eastOnly)
                XCTAssertEqual(summary.frames, 2)
                XCTAssertEqual(summary.decisions.first?.options.count, 1)
            }
        }
    }
}
