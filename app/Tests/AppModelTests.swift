import XCTest
@testable import Viewer

/// The model's askings of a server, and its channel, against a server's answers made here: two
/// askings at once take a newer profile once, and a profile with the channel and no voice starts
/// it with the page commands alone.
///
/// References: docs/DESIGN.md, sections 1 and 3
@MainActor
final class AppModelTests: XCTestCase {
    private static let token = "EXAMPLE-a-token"
    private let older = #"{"viewer": 1, "revision": "r1", "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}], "features": {"channel": {"path": "/viewer/channel", "wait_s": 20}}}"#
    private let newer = #"{"viewer": 1, "revision": "r2", "name": "Example Server", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}], "features": {"channel": {"path": "/viewer/channel", "wait_s": 20}}}"#

    /// Defaults of this test's own, removed when it ends.
    private func freshDefaults() -> UserDefaults {
        let suite = "viewer-model-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    /// A pairing with nothing listening at its address: the answers here are the only server.
    private func pairing(_ profile: String) -> Pairing {
        Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9), pin: String(repeating: "0", count: 64),
                deviceId: "d", deviceName: "Example iPad", profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date())
    }

    /// Wait, at most `seconds`, until `done` holds.
    private func until(_ what: String, seconds: Double = 10, _ done: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await done() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("\(what), not within \(seconds) s")
    }

    func testTwoAskingsAtOnceTakeANewerProfileOnce() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let server = Answers(profile: newer, revision: "r2")
        // Made before the pairing is kept, so the model doesn't open it: only the askings run.
        let model = AppModel(store: store, defaults: defaults, asks: false, asker: server)
        let kept = try store.add(pairing(older), token: Self.token).pairing

        let first = Task { await model.refresh(kept, token: Self.token) }
        let second = Task { await model.refresh(kept, token: Self.token) }
        let said = [await first.value, await second.value]

        XCTAssertEqual(said.map { $0?.words }, [nil, nil])
        let asked = await server.asked
        XCTAssertEqual(asked, ["me", "profile holding r1", "me", "profile holding r2"],
                       "the second asking waited for the first, so it held the newer profile and was given nothing")
        XCTAssertEqual(store.pairing(kept.id)?.profile?.revision, "r2")
        XCTAssertEqual(store.pairing(kept.id)?.profile?.name, "Example Server")
        store.forget(kept.id)
        await model.settled()
    }

    func testAProfileWithTheChannelAndNoVoiceStartsItWithThePageCommands() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let server = Answers(profile: newer, revision: "r2")
        let channel = Listening(first: ["seq": 1, "id": "c1", "cmd": "profile", "args": [:] as [String: Any]])
        var reached: [String] = []
        let model = AppModel(store: store, defaults: defaults, asks: false, asker: server,
                             channelTransport: { _, token, feature in
            reached.append("\(feature.path) as \(token), waiting \(feature.waitS ?? 0) s")
            return channel
        })
        let kept = try store.add(pairing(older), token: Self.token).pairing
        model.open(kept.id)

        try await until("the profile command answered") { await channel.result != nil }
        XCTAssertEqual(reached, ["/viewer/channel as \(Self.token), waiting 20 s"], "one channel, at the profile's path")
        let said = await channel.events
        XCTAssertEqual(said.first?["event"] as? String, "hello", "the channel said hello first")
        let hello = try XCTUnwrap(said.first)
        XCTAssertEqual(hello["does"] as? [String], ["close_view", "note", "profile", "reload", "show", "view"],
                       "the page commands, and none of the voice's: the profile has no voice")
        let answered = await channel.result
        let result = try XCTUnwrap(answered)
        XCTAssertEqual(result["id"] as? String, "c1")
        XCTAssertEqual(result["ok"] as? Bool, true, (result["error"] as? String) ?? "")
        let asked = await server.asked
        XCTAssertEqual(asked, ["me", "profile holding r1"], "the command asked as a start does")
        XCTAssertEqual(store.pairing(kept.id)?.profile?.revision, "r2")
        XCTAssertEqual(model.openHost?.profile.revision, "r2", "the open pages took the newer profile")
        XCTAssertEqual(model.openHost?.pairing.id, kept.id)

        model.forget(kept.id)
        try await until("the channel said bye") { await channel.events.last?["event"] as? String == "bye" }
        await model.settled()
    }

    func testAProfileWithTheCaptureListsItAndRefusesItWithSettingsOpen() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let channel = Listening(first: ["seq": 1, "id": "c1", "cmd": "capture", "args": ["prompt": "Show me the label."]])
        let model = AppModel(store: store, defaults: defaults, asks: false,
                             asker: Answers(profile: newer, revision: "r2"),
                             channelTransport: { _, _, _ in channel })
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(older.utf8)) as? [String: Any])
        var features = try XCTUnwrap(object["features"] as? [String: Any])
        features["capture"] = ["upload": "/pictures"]
        object["features"] = features
        let profile = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let kept = try store.add(pairing(profile), token: Self.token).pairing
        model.open(kept.id)
        model.settingsSheet = true

        try await until("the capture answered") { await channel.result != nil }
        let hello = await channel.events.first
        XCTAssertEqual(hello?["does"] as? [String], ["capture", "close_view", "note", "profile", "reload", "show", "view"])
        let result = await channel.result
        XCTAssertEqual(result?["ok"] as? Bool, false)
        XCTAssertEqual(result?["error"] as? String, "The app's own screen is open over the page.")
        XCTAssertNil(model.capturing, "nobody was asked")
        model.forget(kept.id)
        await model.settled()
    }

    func testAProfileWithTheScreenshotListsItAndRefusesItWithSettingsOpen() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let channel = Listening(first: ["seq": 1, "id": "c1", "cmd": "screenshot", "args": [:] as [String: Any]])
        let model = AppModel(store: store, defaults: defaults, asks: false,
                             asker: Answers(profile: newer, revision: "r2"),
                             channelTransport: { _, _, _ in channel })
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(older.utf8)) as? [String: Any])
        var features = try XCTUnwrap(object["features"] as? [String: Any])
        features["screenshot"] = [String: Any]()
        object["features"] = features
        let profile = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let kept = try store.add(pairing(profile), token: Self.token).pairing
        model.open(kept.id)
        model.settingsSheet = true

        try await until("the screenshot answered") { await channel.result != nil }
        let hello = await channel.events.first
        XCTAssertEqual(hello?["does"] as? [String], ["close_view", "note", "profile", "reload", "screenshot", "show", "view"])
        let result = await channel.result
        XCTAssertEqual(result?["ok"] as? Bool, false)
        XCTAssertEqual(result?["error"] as? String, "The app's own screen is open over the page.")
        XCTAssertNil(result?["data"])
        model.forget(kept.id)
        await model.settled()
    }
}

/// A server's answers to the model's askings: it knows the device, and gives `profile` to an
/// asking that doesn't hold its revision, and nothing to one that does. It keeps what it was asked,
/// in order, and takes a while to answer `me`, as a server across a network does.
private actor Answers: ServerAsking {
    private let newer: Data
    private let newRevision: String
    private(set) var asked: [String] = []

    init(profile: String, revision: String) {
        newer = Data(profile.utf8)
        newRevision = revision
    }

    func me(_ pairing: Pairing, token: String) async throws -> [String: Any] {
        asked.append("me")
        try await Task.sleep(nanoseconds: 200_000_000)
        return ["device": ["id": pairing.deviceId]]
    }

    func profile(_ pairing: Pairing, token: String, holding revision: String?) async throws -> Data? {
        asked.append("profile holding \(revision ?? "nothing")")
        return revision == newRevision ? nil : newer
    }
}

/// A server's channel: its first poll gives one command, and every poll after it none. It keeps
/// every event the app posts, in order.
private actor Listening: ChannelTransport {
    private let first: [String: Any]
    private var polled = false
    private(set) var events: [[String: Any]] = []

    init(first: [String: Any]) {
        self.first = first
    }

    var result: [String: Any]? { events.first { $0["event"] as? String == "result" } }

    func poll(_ query: String) async throws -> [String: Any] {
        try await Task.sleep(nanoseconds: 50_000_000)
        let commands: [[String: Any]] = polled ? [] : [first]
        polled = true
        return ["ok": true, "epoch": "e1", "seq": 1, "commands": commands]
    }

    func post(_ events: [[String: Any]]) async throws {
        self.events.append(contentsOf: events)
    }
}
