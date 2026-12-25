import XCTest
@testable import Viewer

/// The mic button's modes: which of a profile's this app gives, where a pairing starts, and that
/// each pairing keeps the person's choice; and the channel's `state` event that says it.
///
/// References: docs/DESIGN.md, sections 2 and 3
final class MicModeTests: XCTestCase {
    typealias MicFeature = Profile.Features.Mic

    func testTheAppGivesMuteAndPushToTalkOfTheModesOffered() {
        XCTAssertEqual(MicMode.offered(nil), [])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: ["open", "ptt", "mute"], start: nil)), [.mute, .ptt])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: nil, start: nil)), [.mute, .ptt])
        XCTAssertEqual(MicMode.offered(MicFeature(modes: ["open"], start: "open")), [])
    }

    func testAPairingStartsAtTheProfilesStartWhenTheAppGivesIt() {
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "ptt", "open"], start: "mute")), .mute)
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "ptt", "open"], start: "open")), .ptt)
        XCTAssertEqual(MicMode.first(MicFeature(modes: ["mute", "open"], start: "open")), .mute)
        XCTAssertNil(MicMode.first(MicFeature(modes: ["open"], start: nil)))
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
