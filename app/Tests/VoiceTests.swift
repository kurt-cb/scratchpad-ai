import XCTest
@testable import Viewer

/// The voice's `play`: what the speaker switch and the volume keep from sounding, and what a line's
/// args must be.
///
/// References: docs/DESIGN.md, section 3
final class VoiceTests: XCTestCase {
    private let ordinary: [String: Any] = ["audio": "/viewer/voice/7.wav", "text": "Hello.", "urgency": "note",
                                           "alarm": false, "silenceable": true, "line": 7]
    private let alarm: [String: Any] = ["audio": "/viewer/voice/8.wav", "urgency": "danger",
                                        "alarm": true, "silenceable": false]

    func testTheSwitchSilencesOnlyWhatTheServerLetsItSilence() throws {
        let line = try XCTUnwrap(VoiceLine(ordinary))
        XCTAssertEqual(line.muted(speakerOn: false, volume: 1), "The speaker switch is off.")
        XCTAssertNil(line.muted(speakerOn: true, volume: 1))
        let loud = try XCTUnwrap(VoiceLine(alarm))
        XCTAssertTrue(loud.alarm)
        XCTAssertNil(loud.muted(speakerOn: false, volume: 1), "the switch never silences an alarm the server says it can't")
    }

    func testNothingSoundsAtZeroVolume() throws {
        XCTAssertEqual(try XCTUnwrap(VoiceLine(alarm)).muted(speakerOn: true, volume: 0), "The iPad's volume is at zero.")
    }

    func testALineMustNameASoundOnThisServer() {
        XCTAssertNil(VoiceLine([:]))
        XCTAssertNil(VoiceLine(["audio": "https://elsewhere.example.org/a.wav"]))
        XCTAssertNil(VoiceLine(["audio": "//elsewhere.example.org/a.wav"]))
        XCTAssertEqual(VoiceLine(["audio": "/a.wav"])?.silenceable, true, "a line that isn't an alarm can be silenced")
    }

    @MainActor
    func testALineTheSwitchSilencesIsAnsweredMutedAndNeverFetched() async throws {
        var fetched: [String] = []
        let voice = VoicePlayer(fetch: { fetched.append($0); return Data() }, speakerOn: { false })
        guard case let .done(data) = await voice.play(ordinary) else { return XCTFail("refused") }
        XCTAssertEqual(data?["result"] as? String, "muted")
        XCTAssertEqual(data?["why"] as? String, "The speaker switch is off.")
        XCTAssertEqual(fetched, [])
        XCTAssertEqual(Set(voice.doers.keys), ["play", "stop_audio"])
    }

    @MainActor
    func testTheSpeakerSwitchIsKeptForEachPairingAndStartsOn() {
        let suite = "viewer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        let one = UUID(), two = UUID()
        XCTAssertTrue(model.speakerOn(one))
        model.setSpeaker(false, for: one)
        XCTAssertFalse(model.speakerOn(one))
        XCTAssertTrue(model.speakerOn(two))
        let again = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        XCTAssertFalse(again.speakerOn(one))
    }

    @MainActor
    func testAPlayWithNoSoundIsRefusedInWords() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        guard case let .refused(words, _) = await voice.play(["text": "Hello."]) else { return XCTFail("taken") }
        XCTAssertEqual(words, "The line names no sound on this server.")
    }
}
