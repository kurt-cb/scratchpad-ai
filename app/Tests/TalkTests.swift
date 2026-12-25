import XCTest
@testable import Viewer

/// The talk path's turn: its parts, their numbers and query, a turn the server ends, and a turn the
/// example server answers aloud on the channel.
///
/// References: docs/DESIGN.md, sections 3 and 4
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

    /// The example server has no ears in the check, so it hears no words in three seconds of silence,
    /// and says so as `play` on the channel, with a line the app can fetch.
    @MainActor
    func testATurnOfSilenceAtTheExampleServerIsAnsweredAsPlayOnTheChannel() async throws {
        let s = try ExampleServer.numbered(4)
        let client = PairingClient()
        let (pairing, token) = try await client.pair(s.address, code: s.code, deviceName: "Example iPad")
        let profile = try XCTUnwrap(pairing.profile)
        let channel = try XCTUnwrap(profile.features.channel, "the example's profile has a channel")
        let talk = try XCTUnwrap(profile.features.talk?.path, "the example's profile has a talk path")
        guard case let .talk(target, _)? = profile.talks.first?.kind else {
            return XCTFail("the example's profile has no talk button")
        }
        var played: [[String: Any]] = []
        let listening = Channel(
            transport: PinnedChannelTransport(pairing: pairing, token: token, path: channel.path,
                                              waitS: channel.waitS ?? 25),
            doers: ["play": { command in
                played.append(command.args)
                return .done(nil)
            }],
            unpaired: { e in XCTFail("the example server no longer knows the device: \(e.words)") })
        listening.start()
        defer { listening.stop() }

        let sender = TalkSender(path: talk, target: target) { query, body in
            try await client.request(pairing.address, pin: pairing.pin, method: "POST", path: query,
                                     token: token, body: body)
        }
        sender.take(Data(count: 3 * Int(TalkTurn.rate) * 2))
        let outcome = await sender.finish()
        XCTAssertEqual(outcome, .heard(nil), "the example's ears are none, so no words were heard")

        let end = Date().addingTimeInterval(20)
        while played.isEmpty && Date() < end { try await Task.sleep(nanoseconds: 200_000_000) }
        let line = try XCTUnwrap(played.first, "the reply wasn't played within 20 s")
        let text = try XCTUnwrap(line["text"] as? String)
        XCTAssertNotNil(text.range(of: "3.0 seconds of sound"), text)
        let audio = try XCTUnwrap(line["audio"] as? String)
        let (status, sound) = try await client.request(pairing.address, pin: pairing.pin, path: audio, token: token)
        XCTAssertEqual(status, 200)
        XCTAssertFalse(sound.isEmpty)
        XCTAssertEqual(played.count, 1)
    }

    private static let schema = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("schema")
}
