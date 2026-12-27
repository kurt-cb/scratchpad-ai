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

    func testAPairingStartsAtTheProfilesStartWhenTheAppGivesIt() {
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "ptt", "open"], start: "mute")), .mute)
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "ptt", "open"], start: "open")), .open)
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "ptt"], start: "open")), .ptt)
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["open"], start: nil)), .open)
        XCTAssertNil(MicMode.first(nil))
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
        XCTAssertEqual(host.micStates.latest, "open-muted", "nobody has opened the mic yet")
        model.tapMic()
        XCTAssertEqual(host.micStates.latest, "open")
        model.wentAway()
        XCTAssertEqual(host.micStates.latest, "open-muted")
        model.cameForward()
        XCTAssertEqual(host.micStates.latest, "open", "as the person left it")
        model.holdMic(true)
        XCTAssertEqual(host.micStates.latest, "open", "only push to talk is held")
        model.setMicMode(.ptt, for: id)
        XCTAssertEqual(host.micStates.latest, "ptt-up")
        model.tapMic()
        XCTAssertEqual(host.micStates.latest, "ptt-up", "only an open mic is tapped")
        model.holdMic(true)
        XCTAssertEqual(host.micStates.latest, "ptt-down")
        model.wentAway()
        XCTAssertEqual(host.micStates.latest, "ptt-up", "a press ends when the app goes behind another")
        model.cameForward()
        XCTAssertEqual(host.micStates.latest, "ptt-up")
        model.setMicMode(.open, for: id)
        XCTAssertEqual(host.micStates.latest, "open", "the person chose it")
        model.setMicMode(.mute, for: id)
        XCTAssertEqual(host.micStates.latest, "mute")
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
