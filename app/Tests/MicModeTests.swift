import XCTest
@testable import Viewer

/// The mic button's modes: which a profile offers, where a pairing starts, and that each pairing keeps
/// the person's choice; the state the pages hear; and the channel's `state` event that says the mode.
///
/// References: docs/DESIGN.md, sections 2, 3 and 5
final class MicModeTests: XCTestCase {
    typealias MicFeature = Profile.Features.Mic

    func testTheAppGivesTheModesOfferedInItsOwnOrder() {
        XCTAssertEqual(MicMode.offered(nil), [])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: ["open", "ptt", "mute"], start: nil)), [.mute, .ptt, .open])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: nil, start: nil)), [.mute, .ptt, .open])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: ["open"], start: "open")), [.open])
    }

    func testTheStateThePagesHear() {
        XCTAssertEqual(MicButton(mode: .mute, held: true, openMuted: false).state, "mute")
        XCTAssertEqual(MicButton(mode: .ptt).state, "ptt-up")
        XCTAssertEqual(MicButton(mode: .ptt, held: true).state, "ptt-down")
        XCTAssertEqual(MicButton(mode: .ptt, held: true, inFront: false).state, "ptt-up")
        XCTAssertEqual(MicButton(mode: .open).state, "open")
        XCTAssertEqual(MicButton(mode: .open, openMuted: true).state, "open-muted")
        XCTAssertEqual(MicButton(mode: .open, inFront: false).state, "open-muted")
    }

    func testAPairingStartsAtTheProfilesStartWhenTheAppGivesIt() throws {
        XCTAssertEqual(MicMode.first(try profile(MicFeature(modes: ["mute", "ptt", "open"], start: "mute"))), .mute)
        XCTAssertEqual(MicMode.first(try profile(MicFeature(modes: ["mute", "ptt", "open"], start: "open"))), .open)
        XCTAssertEqual(MicMode.first(try profile(MicFeature(modes: ["mute", "ptt"], start: "open"))), .ptt)
        XCTAssertEqual(MicMode.first(try profile(MicFeature(modes: ["open"], start: nil))), .open)
        XCTAssertNil(MicMode.first(try profile(nil)))
    }

    func testWithATalkPathThereIsNoOpenMic() throws {
        let all = try profile(MicFeature(modes: ["mute", "ptt", "open"], start: "open"), talks: true)
        XCTAssertEqual(all.micTarget, "assistant")
        XCTAssertEqual(MicMode.offered(all), [.mute, .ptt])
        XCTAssertEqual(MicMode.first(all), .ptt)
        let open = try profile(MicFeature(modes: ["open"], start: "open"), talks: true)
        XCTAssertEqual(MicMode.offered(open), [.mute, .ptt])
        XCTAssertEqual(MicMode.first(open), .ptt)
        XCTAssertEqual(MicMode.offered(try profile(MicFeature(modes: ["mute"], start: nil), talks: true)), [.mute])
        XCTAssertEqual(MicMode.offered(try profile(nil, talks: true)), [])
        XCTAssertNil(try profile(MicFeature(modes: nil, start: nil)).micTarget)
    }

    /// A profile with this `mic`, and with `talks`, a talk path and a talk button.
    private func profile(_ mic: MicFeature?, talks: Bool = false) throws -> Profile {
        var features: [String: Any] = [:], given: [String: Any] = [:]
        given["modes"] = mic?.modes
        given["start"] = mic?.start
        if mic != nil { features["mic"] = given }
        var buttons = [["id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/"]]
        if talks {
            features["talk"] = ["path": "/talk"]
            buttons.append(["id": "assistant", "kind": "talk", "label": "Assistant", "icon": "chat", "target": "assistant"])
        }
        let object: [String: Any] = ["viewer": 1, "name": "Example", "buttons": buttons, "features": features]
        return try Profile.decode(JSONSerialization.data(withJSONObject: object))
    }

    /// The model with a pairing of `profile` open. Its server isn't there.
    @MainActor
    private func opened(_ profile: String, _ defaults: UserDefaults) throws -> AppModel {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        model.open(try store.add(Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9), pin: "x",
                                         deviceId: "d", deviceName: "Example iPad", profileJSON: Data(profile.utf8),
                                         storeId: UUID(), pairedAt: Date()), token: "EXAMPLE-x").pairing.id)
        return model
    }

    @MainActor
    func testAHoldOfTheMicButtonIsATurnOnTheTalkPath() async throws {
        let suite = "viewer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try opened(#"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/"}, {"id": "assistant", "kind": "talk", "label": "Assistant", "icon": "chat", "target": "assistant"}], "features": {"mic": {}, "talk": {"path": "/talk"}}}"#, defaults)
        let host = try XCTUnwrap(model.openHost)
        let assistant = try XCTUnwrap(host.profile.talks.first)
        // The person hasn't answered yet, so no sound is taken.
        model.micAllowed = {
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            return false
        }
        model.holdMic(true)
        XCTAssertTrue(model.micHeld)
        XCTAssertNil(model.talkingTo, "no talk button shows as held")
        model.talkPressed(assistant)
        XCTAssertNil(model.talkingTo, "one turn at a time")
        model.settingsSheet = true
        XCTAssertTrue(model.micHeld, "a turn goes on under the app's own screen, as a talk button's does")
        model.settingsSheet = false
        model.holdMic(false)
        XCTAssertFalse(model.micHeld)

        model.talkPressed(assistant)
        XCTAssertEqual(model.talkingTo, "assistant")
        model.holdMic(true)
        XCTAssertFalse(model.micHeld, "another turn is going")
        model.holdMic(false)
        XCTAssertEqual(model.talkingTo, "assistant", "the mic button doesn't end a talk button's turn")
        model.talkReleased()

        model.holdMic(true)
        model.wentAway()
        XCTAssertFalse(model.micHeld, "behind another app, the turn ends")
        model.cameForward()

        host.words = nil
        model.micAllowed = { false }
        model.holdMic(true)
        let end = Date().addingTimeInterval(10)
        while model.micHeld, Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(model.micHeld, "a refused mic ends the turn")
        model.showList()
        await model.settled()
    }

    @MainActor
    func testEachPairingKeepsTheModeThePersonChose() throws {
        let suite = "viewer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let example = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.example-server.json")))
        let minimal = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.minimal.json")))
        let model = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        let one = UUID(), two = UUID()
        XCTAssertEqual(model.micMode(one, profile: example), .mute, "the example's profile starts at mute")
        model.setMicMode(.ptt, for: one)
        XCTAssertEqual(model.micMode(one, profile: example), .ptt)
        XCTAssertEqual(model.micMode(two, profile: example), .mute)
        XCTAssertNil(model.micMode(one, profile: minimal), "a profile with no mic shows no mic button")
        let again = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        XCTAssertEqual(again.micMode(one, profile: example), .ptt)
    }

    @MainActor
    func testThePagesOfTheOpenPairingHearThePersonsPressesAlone() async throws {
        let suite = "viewer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let json = Data(#"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/"}], "features": {"mic": {"start": "open"}}}"#.utf8)
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let id = try store.add(Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9), pin: "x",
                                       deviceId: "d", deviceName: "Example iPad", profileJSON: json, storeId: UUID(),
                                       pairedAt: Date()), token: "EXAMPLE-x").pairing.id
        model.open(id)
        let host = try XCTUnwrap(model.openHost)
        XCTAssertEqual(host.mic?.state, "open-muted", "nobody has opened the mic yet")
        model.tapMic()
        XCTAssertEqual(host.mic?.state, "open")
        model.wentAway()
        XCTAssertEqual(host.mic?.state, "open-muted")
        model.cameForward()
        XCTAssertEqual(host.mic?.state, "open", "as the person left it")
        model.holdMic(true)
        XCTAssertEqual(host.mic?.state, "open", "only push to talk is held")
        model.setMicMode(.ptt, for: id)
        XCTAssertEqual(host.mic?.state, "ptt-up")
        model.tapMic()
        XCTAssertEqual(host.mic?.state, "ptt-up", "only an open mic is tapped")
        model.holdMic(true)
        XCTAssertEqual(host.mic?.state, "ptt-down")
        model.wentAway()
        XCTAssertEqual(host.mic?.state, "ptt-up", "a press ends when the app goes behind another")
        model.cameForward()
        XCTAssertEqual(host.mic?.state, "ptt-up")
        model.holdMic(true)
        model.settingsSheet = true
        XCTAssertEqual(host.mic?.state, "ptt-up", "a press ends under the app's own screen")
        model.settingsSheet = false
        XCTAssertEqual(host.mic?.state, "ptt-up")
        model.setMicMode(.open, for: id)
        XCTAssertEqual(host.mic?.state, "open", "the person chose it")
        model.settingsSheet = true
        XCTAssertEqual(host.mic?.state, "open-muted", "the page isn't seen under Settings")
        model.settingsSheet = false
        XCTAssertEqual(host.mic?.state, "open")
        model.setMicMode(.mute, for: id)
        XCTAssertEqual(host.mic?.state, "mute")
        model.showList()
        await model.settled()
    }

    func testTheStateEventSaysWhatsShownAndLeavesOutWhatTheProfileHasnt() {
        let full = Channel.state(button: "home", url: "/home", foreground: true, mic: .ptt, speakerOn: false)
        XCTAssertEqual(Set(full.keys), ["event", "button", "url", "overlay", "view", "foreground", "mic", "speaker"])
        XCTAssertEqual(full["event"] as? String, "state")
        XCTAssertEqual(full["button"] as? String, "home")
        XCTAssertEqual(full["url"] as? String, "/home")
        XCTAssertTrue(full["overlay"] is NSNull)
        XCTAssertTrue(full["view"] is NSNull)
        XCTAssertEqual(full["foreground"] as? Bool, true)
        XCTAssertEqual(full["mic"] as? String, "ptt")
        XCTAssertEqual(full["speaker"] as? String, "off")
        let bare = Channel.state(button: "home", url: "/", foreground: false, mic: nil, speakerOn: nil)
        XCTAssertEqual(Set(bare.keys), ["event", "button", "url", "overlay", "view", "foreground"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(full))
    }

    private static let schema = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("schema")
}
