import XCTest
@testable import Viewer

/// The agent channel's bookkeeping and its run, against a transport that answers as a server would.
///
/// References: docs/DESIGN.md, section 3
final class ChannelTests: XCTestCase {
    private func answer(_ epoch: String, _ seq: Int, _ commands: [(Int, String)]) -> [String: Any] {
        ["ok": true, "epoch": epoch, "seq": seq,
         "commands": commands.map { ["seq": $0.0, "id": "c\($0.0)", "cmd": $0.1, "args": [:] as [String: Any]] }]
    }

    func testTheFirstPollAsksForEverythingAndTheNextAfterWhatWasTaken() throws {
        var ledger = ChannelLedger()
        XCTAssertEqual(ledger.query, "")
        let first = try XCTUnwrap(ledger.take(answer("b7e1", 47, [(46, "note"), (45, "play"), (47, "close_view")])))
        XCTAssertEqual(first.commands.map(\.seq), [45, 46, 47])
        XCTAssertFalse(first.restarted)
        XCTAssertEqual(ledger.query, "?after=47&epoch=b7e1")
    }

    func testAnAnswerGivenAgainGivesOnlyWhatWasNotTaken() throws {
        var ledger = ChannelLedger()
        _ = ledger.take(answer("b7e1", 45, [(44, "play"), (45, "play")]))
        let again = try XCTUnwrap(ledger.take(answer("b7e1", 46, [(45, "play"), (46, "stop_audio")])))
        XCTAssertEqual(again.commands.map(\.id), ["c46"])
        XCTAssertEqual(ledger.after, 46)
    }

    func testAChangedEpochTakesEveryCommandAndSaysHelloAgain() throws {
        var ledger = ChannelLedger()
        _ = ledger.take(answer("b7e1", 45, [(45, "play")]))
        let restarted = try XCTUnwrap(ledger.take(answer("c002", 2, [(1, "play"), (2, "play")])))
        XCTAssertTrue(restarted.restarted)
        XCTAssertEqual(restarted.commands.map(\.seq), [1, 2])
        XCTAssertEqual(ledger.query, "?after=2&epoch=c002")
    }

    func testAnAnswerThatIsntTheContractsIsTakenAsNothing() {
        var ledger = ChannelLedger()
        XCTAssertNil(ledger.take(["ok": true, "seq": 3, "commands": []]))
        XCTAssertNil(ledger.take(["ok": true, "epoch": "e", "seq": 3, "commands": [["seq": 1]]]))
        XCTAssertEqual(ledger.query, "")
    }

    func testAFailureIsAskedAgainAfterOneTwoFourSecondsUpTo30() {
        XCTAssertEqual((1...7).map { ChannelLedger.retry(after: $0) }, [1, 2, 4, 8, 16, 30, 30])
    }

    @MainActor
    func testItSaysHelloDoesEachCommandOnceAndStopsAtA401() async throws {
        let server = FakeServer(polls: [
            .success(answer("e1", 2, [(1, "play"), (2, "show")])),
            .failure(ViewerError.words("no answer", fix: nil)),
            .success(answer("e1", 3, [(2, "show"), (3, "stop_audio")])),
            .failure(ViewerError.refused(status: 401, words: "This device isn't paired.", fix: "Pair it again.")),
        ])
        var played: [String] = []
        var unpaired: [ViewerError] = []
        var slept: [TimeInterval] = []
        let channel = Channel(
            transport: server,
            doers: ["play": { c in played.append(c.id); return .done(["result": "played"]) },
                    "stop_audio": { _ in .done(nil) }],
            hello: { does in ["event": "hello", "does": does] },
            unpaired: { unpaired.append($0) },
            sleep: { slept.append($0) })
        XCTAssertEqual(channel.does, ["play", "stop_audio"])
        await channel.run()
        await channel.settled()

        XCTAssertEqual(played, ["c1"])
        XCTAssertEqual(slept, [1])
        XCTAssertEqual(unpaired.map(\.words), ["This device isn't paired."])
        XCTAssertEqual(server.queries, ["", "?after=2&epoch=e1", "?after=2&epoch=e1", "?after=3&epoch=e1"])
        let events = server.posted.flatMap { $0 }
        XCTAssertEqual(events.map { $0["event"] as? String }, ["hello", "result", "result", "result"])
        XCTAssertEqual(events[0]["does"] as? [String], ["play", "stop_audio"])
        XCTAssertEqual(events[1]["id"] as? String, "c1")
        XCTAssertEqual(events[1]["ok"] as? Bool, true)
        XCTAssertEqual((events[1]["data"] as? [String: Any])?["result"] as? String, "played")
        XCTAssertEqual(events[2]["id"] as? String, "c2")
        XCTAssertEqual(events[2]["ok"] as? Bool, false)
        XCTAssertEqual(events[2]["error"] as? String, "This app doesn't do show.")
        XCTAssertEqual(events[3]["id"] as? String, "c3")
        XCTAssertEqual(events[3]["ok"] as? Bool, true)
        XCTAssertNil(events[3]["data"])
    }

    @MainActor
    func testALinePlayingDoesntKeepTheChannelFromAskingForTheNextCommand() async {
        let server = FakeServer(polls: [.success(answer("e1", 1, [(1, "play")])),
                                        .success(answer("e1", 2, [(2, "stop_audio")]))])
        var stopped = false
        let channel = Channel(transport: server, doers: [
            "play": { _ in
                for _ in 0..<100 where !stopped { try? await Task.sleep(nanoseconds: 20_000_000) }
                return .done(["result": stopped ? "failed" : "played"])
            },
            "stop_audio": { _ in
                stopped = true
                return .done(nil)
            },
        ], hello: { _ in ["event": "hello"] }, unpaired: { _ in }, sleep: { _ in })
        await channel.run()
        await channel.settled()
        let results = server.posted.flatMap { $0 }.filter { $0["event"] as? String == "result" }
        XCTAssertEqual(results.map { $0["id"] as? String }, ["c2", "c1"], "stop_audio was done while the line played")
        XCTAssertEqual((results.last?["data"] as? [String: Any])?["result"] as? String, "failed")
    }

    @MainActor
    func testAResultAPostLostIsPostedAgainBeforeTheNextPoll() async {
        let server = FakeServer(polls: [.success(answer("e1", 1, [(1, "stop_audio")])), .success(answer("e1", 1, []))])
        server.failing = [2]
        let channel = Channel(transport: server, doers: ["stop_audio": { _ in .done(nil) }],
                              hello: { _ in ["event": "hello"] }, unpaired: { _ in }, sleep: { _ in })
        await channel.run()
        await channel.settled()
        XCTAssertEqual(server.posted.flatMap { $0 }.compactMap { $0["id"] as? String }, ["c1"],
                       "the result the second post lost went with the next, once")
    }

    @MainActor
    func testWhatsShownGoesAfterEachHelloAndNothingIsToldBeforeHello() async {
        let server = FakeServer(polls: [.success(answer("e1", 1, [])), .success(answer("e2", 1, []))])
        var shown = 0
        let channel = Channel(transport: server, doers: [:], hello: { _ in ["event": "hello"] },
                              state: { shown += 1; return ["event": "state", "n": shown] },
                              unpaired: { _ in }, sleep: { _ in })
        await channel.tell(["event": "state"])
        XCTAssertTrue(server.posted.isEmpty, "nothing is told before hello")
        await channel.run()
        XCTAssertEqual(server.posted.map { $0.map { $0["event"] as? String } }, [["hello", "state"], ["hello", "state"]],
                       "a server that started its numbering again is greeted again, with what's shown")
        XCTAssertEqual(server.posted[1][1]["n"] as? Int, 2)
    }

    @MainActor
    func testFarewellStopsAndSaysBye() async {
        let server = FakeServer(polls: [])
        let channel = Channel(transport: server, doers: [:], unpaired: { _ in })
        await channel.farewell()
        XCTAssertFalse(channel.running)
        XCTAssertEqual(server.posted.last?.map { $0["event"] as? String }, ["bye"])
    }

    @MainActor
    func testAServerThatNoLongerKnowsTheDeviceIsNotToldBye() async {
        let server = FakeServer(polls: [])
        let channel = Channel(transport: server, doers: [:], hello: { _ in ["event": "hello"] },
                              unpaired: { _ in }, sleep: { _ in })
        await channel.run()
        await channel.farewell()
        XCTAssertTrue(channel.refused)
        XCTAssertEqual(server.posted.flatMap { $0 }.map { $0["event"] as? String }, ["hello"])
    }

    @MainActor
    private func refusal(_ outcome: ChannelOutcome) -> String? {
        if case let .refused(words, _) = outcome { return words }
        return nil
    }

    @MainActor
    func testThePageCommandsSayInWordsWhatTheyCantDo() async {
        var asked = 0
        var told = 0
        var answer: ViewerError? = .words("The server didn't answer.", fix: "Try again.")
        let doers = AppModel.pageDoers(host: { nil }, asked: { asked += 1; return answer },
                                       shownChanged: { told += 1 })
        XCTAssertEqual(doers.keys.sorted(), ["profile", "reload", "show"])
        let cases: [(String, [String: Any], String)] = [
            ("show", [:], "The show names no page button."),
            ("show", ["button": "home", "path": 7], "The show's path isn't a path on this server."),
            ("show", ["button": "home"], "This pairing's pages are closed."),
            ("reload", ["button": 7], "The reload's button isn't a page button's name."),
            ("reload", [:], "This pairing's pages are closed."),
            ("profile", [:], "The server didn't answer."),
        ]
        for (cmd, args, said) in cases {
            let outcome = await doers[cmd]!(ChannelCommand(seq: 1, id: "c1", cmd: cmd, args: args))
            XCTAssertEqual(refusal(outcome), said, cmd)
        }
        XCTAssertEqual(told, 0, "nothing shown changed")
        answer = nil
        let done = await doers["profile"]!(ChannelCommand(seq: 2, id: "c2", cmd: "profile", args: [:]))
        guard case .done(nil) = done else { return XCTFail("a profile the server gave is done") }
        XCTAssertEqual(asked, 2, "each profile asks the server once")
    }
}

/// The channel's `screenshot`, and the picture it makes.
///
/// References: docs/DESIGN.md, section 3
final class ScreenshotTests: XCTestCase {
    @MainActor
    func testAScreenshotThatCantBeTakenIsRefusedInWords() async {
        let closed = "This pairing's pages are closed."
        let side = "The screenshot's max_px isn't a whole number from 256 to 2048."
        let background = "The app is in the background, so it shows nothing now."
        let cases: [([String: Any], Bool, String)] = [
            ([:], true, closed), (["max_px": 256], true, closed), (["max_px": 2048], true, closed),
            (["max_px": 255], true, side), (["max_px": 2049], true, side), (["max_px": "big"], true, side),
            ([:], false, background),
        ]
        for (args, inFront, said) in cases {
            let doer = AppModel.screenshotDoer(host: { nil }, inFront: { inFront }, covered: { false })
            let outcome = await doer(ChannelCommand(seq: 1, id: "c1", cmd: "screenshot", args: args))
            guard case let .refused(words, _) = outcome else { return XCTFail("\(args) is done") }
            XCTAssertEqual(words, said, "\(args)")
        }
    }

    /// A picture of coloured noise, which a JPEG can't make small.
    private func noise(_ width: Int, _ height: Int) throws -> UIImage {
        var random = SystemRandomNumberGenerator()
        let bytes = Data((0..<width * height * 4).map { _ in UInt8.random(in: 0...255, using: &random) })
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        return UIImage(cgImage: try XCTUnwrap(image))
    }

    func testAPictureIsNoLargerThanAskedAndFitsItsBytes() throws {
        let picture = try noise(1000, 500)
        let asked = try XCTUnwrap(Screenshot.encode(picture, side: 600))
        XCTAssertEqual([asked.width, asked.height], [600, 300])
        XCTAssertEqual(asked.jpeg.prefix(3), Data([0xFF, 0xD8, 0xFF]), "a JPEG")
        let small = try XCTUnwrap(Screenshot.encode(picture, side: 2048))
        XCTAssertEqual([small.width, small.height], [1000, 500], "never made larger than it is")

        let tight = small.jpeg.count / 4
        let fitted = try XCTUnwrap(Screenshot.encode(picture, side: 2048, maxBytes: tight))
        XCTAssertLessThanOrEqual(fitted.jpeg.count, tight)
        XCTAssertLessThan(fitted.width, 1000, "made smaller to fit")
        XCTAssertNil(Screenshot.encode(picture, side: 2048, maxBytes: 100), "one that can't fit isn't given")
    }
}

/// The channel's `note`, on pages that load nothing.
///
/// References: docs/DESIGN.md, section 3
@MainActor
final class NoteTests: XCTestCase {
    private func pages() throws -> PageHost {
        let profile = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}]}"#
        let pairing = Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9),
                              pin: String(repeating: "0", count: 64), deviceId: "d", deviceName: "Example iPad",
                              profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date())
        return PageHost(pairing: pairing, profile: try XCTUnwrap(pairing.profile), token: nil, stopped: StoppedLog())
    }

    private func said(_ doer: Channel.Doer, _ args: [String: Any]) async -> String? {
        if case let .refused(words, _) = await doer(ChannelCommand(seq: 1, id: "c1", cmd: "note", args: args)) { return words }
        return nil
    }

    func testANoteStaysUntilItsTappedAndANewOneTakesItsPlace() async throws {
        let host = try pages()
        let doer = AppModel.noteDoer(host: { host }, inFront: { true }, covered: { false })
        let first = await said(doer, ["text": "The first, for a moment.", "seconds": 3])
        XCTAssertNil(first)
        XCTAssertEqual(host.note?.text, "The first, for a moment.")
        let second = await said(doer, ["text": "The second."])
        XCTAssertNil(second)
        try await Task.sleep(nanoseconds: 3_500_000_000)
        XCTAssertEqual(host.note?.text, "The second.", "the first one's seconds don't end the second")
        host.dismissNote()
        XCTAssertNil(host.note)
        host.close()
    }

    func testANoteWithSecondsGoesByItself() async throws {
        let host = try pages()
        host.post("For three seconds.", seconds: 3)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNotNil(host.note)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertNil(host.note)
        host.close()
    }

    func testANoteThatCantBeSeenOrIsntOneIsRefusedAndNotShown() async throws {
        let host = try pages()
        let text = "The note's text isn't 1 to 500 characters."
        let seconds = "The note's seconds isn't a whole number from 3 to 120."
        let seen = AppModel.noteDoer(host: { host }, inFront: { true }, covered: { false })
        let wrong: [([String: Any], String)] = [
            ([:], text), (["text": " \n"], text), (["text": String(repeating: "a", count: 501)], text),
            (["text": "Hello", "seconds": 2], seconds), (["text": "Hello", "seconds": 121], seconds),
            (["text": "Hello", "seconds": "5"], seconds),
        ]
        for (args, words) in wrong {
            let answered = await said(seen, args)
            XCTAssertEqual(answered, words, "\(args)")
        }
        let away = AppModel.noteDoer(host: { host }, inFront: { false }, covered: { false })
        let awaySaid = await said(away, ["text": "Hello"])
        XCTAssertEqual(awaySaid, "The app is in the background, so it shows nothing now.")
        let under = AppModel.noteDoer(host: { host }, inFront: { true }, covered: { true })
        let underSaid = await said(under, ["text": "Hello"])
        XCTAssertEqual(underSaid, "The app's own screen is open over the page.")
        let closed = AppModel.noteDoer(host: { nil }, inFront: { true }, covered: { false })
        let closedSaid = await said(closed, ["text": "Hello"])
        XCTAssertEqual(closedSaid, "This pairing's pages are closed.")
        XCTAssertNil(host.note, "none of them is shown")
        host.close()
    }
}

/// A server's channel, answering each poll in turn; once they're used, every poll is a 401.
private final class FakeServer: ChannelTransport {
    private var polls: [Result<[String: Any], Error>]
    private(set) var queries: [String] = []
    private(set) var posted: [[[String: Any]]] = []

    init(polls: [Result<[String: Any], Error>]) {
        self.polls = polls
    }

    func poll(_ query: String) async throws -> [String: Any] {
        queries.append(query)
        guard !polls.isEmpty else { throw ViewerError.refused(status: 401, words: "gone", fix: nil) }
        return try polls.removeFirst().get()
    }

    /// The posts that fail, by their number from 1; the rest are kept in `posted`.
    var failing: Set<Int> = []
    private var posts = 0

    func post(_ events: [[String: Any]]) async throws {
        posts += 1
        if failing.contains(posts) { throw ViewerError.words("no answer", fix: nil) }
        posted.append(events)
    }
}
