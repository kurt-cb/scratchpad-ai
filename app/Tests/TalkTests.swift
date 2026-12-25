import XCTest
@testable import Viewer

/// The talk path's turn: its parts, their numbers and query, and a turn the server ends.
///
/// References: docs/DESIGN.md, section 4
final class TalkTests: XCTestCase {
    func testATurnIsSentInWholePartsOf64KBThenWhatIsLeftWithEnd() {
        var turn = TalkTurn(target: "assistant", id: "t1")
        XCTAssertTrue(turn.take(Data(count: 1000)).isEmpty)
        let whole = turn.take(Data(count: 2 * TalkTurn.partBytes))
        XCTAssertEqual(whole.map(\.part), [0, 1])
        XCTAssertEqual(whole.map(\.body.count), [TalkTurn.partBytes, TalkTurn.partBytes])
        let last = turn.end()
        XCTAssertEqual(last.part, 2)
        XCTAssertEqual(last.body.count, 1000)
    }

    func testATurnWithNoSoundStillEnds() {
        var turn = TalkTurn(target: "assistant", id: "t1")
        let last = turn.end()
        XCTAssertEqual(last.part, 0)
        XCTAssertTrue(last.body.isEmpty)
    }

    func testAPartsQueryNamesTheTurnItsTargetAndItsNumber() {
        let turn = TalkTurn(target: "the team&co", id: "t1")
        XCTAssertEqual(turn.query(part: 0, end: false), "?turn=t1&target=the%20team%26co&part=0")
        XCTAssertEqual(turn.query(part: 3, end: true), "?turn=t1&target=the%20team%26co&part=3&end=1")
        XCTAssertNotNil(TalkTurn(target: "a").id.range(of: "^[a-z0-9-]{36}$", options: .regularExpression))
    }

    @MainActor
    func testThePartsGoInOrderAndTheLastIsAnsweredWithWhatWasHeard() async {
        var sent: [(String, Int)] = []
        let sender = TalkSender(path: "/viewer/talk", target: "assistant") { query, body in
            sent.append((query, body.count))
            let end = query.hasSuffix("&end=1")
            let answer: [String: Any] = end ? ["ok": true, "heard": "hello there"] : ["ok": true]
            return (200, try JSONSerialization.data(withJSONObject: answer))
        }
        sender.take(Data(count: TalkTurn.partBytes + 10))
        let outcome = await sender.finish()
        XCTAssertEqual(outcome, .heard("hello there"))
        XCTAssertEqual(sent.map(\.1), [TalkTurn.partBytes, 10])
        XCTAssertTrue(sent[0].0.hasPrefix("/viewer/talk?turn="))
        XCTAssertTrue(sent[0].0.hasSuffix("&part=0"))
        XCTAssertTrue(sent[1].0.hasSuffix("&part=1&end=1"))
    }

    @MainActor
    func testARefusalEndsTheTurnAndNothingAfterItIsSent() async {
        var sent: [String] = []
        let sender = TalkSender(path: "/viewer/talk", target: "assistant") { query, _ in
            sent.append(query)
            if query.hasSuffix("&part=1") {
                let refusal: [String: Any] = ["ok": false, "error": "Part 1 came where part 2 was due, so the turn was ended."]
                return (409, try JSONSerialization.data(withJSONObject: refusal))
            }
            return (200, try JSONSerialization.data(withJSONObject: ["ok": true]))
        }
        sender.take(Data(count: 3 * TalkTurn.partBytes))
        let outcome = await sender.finish()
        XCTAssertEqual(outcome, .ended("Part 1 came where part 2 was due, so the turn was ended."))
        XCTAssertEqual(sent.count, 2)
    }

    func testOnlyAProfileWithATalkPathShowsItsTalkButtons() throws {
        let desk = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.example-desk.json")))
        XCTAssertEqual(desk.talks.map(\.id), ["assistant"])
        XCTAssertTrue(desk.talks[0].holds)
        let minimal = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.minimal.json")))
        XCTAssertTrue(minimal.talks.isEmpty)
    }

    private static let schema = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("schema")
}
