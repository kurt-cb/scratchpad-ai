import AVFoundation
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
        let voice = VoicePlayer(fetch: { fetched.append($0.audio); return Data() }, speakerOn: { false })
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
    func testLinesTakeTurnsInOrderAndAnAlarmEndsAnOrdinaryLineAndGoesFirst() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        let first = VoicePlayer.Turn(alarm: false), second = VoicePlayer.Turn(alarm: false)
        let alarm = VoicePlayer.Turn(alarm: true)
        let firstGoes = await voice.take(first)
        XCTAssertTrue(firstGoes)
        let order = Played()
        let a = Task { if await voice.take(second) { order.lines.append("second"); voice.pass(second) } }
        let b = Task { if await voice.take(alarm) { order.lines.append("alarm"); voice.pass(alarm) } }
        for _ in 0..<1000 where voice.waiting.count < 2 { await Task.yield() }
        XCTAssertTrue(voice.waiting.first === alarm, "the alarm waits before the ordinary line")
        XCTAssertEqual(first.stopped, "It was stopped for an alarm.")
        voice.pass(first)
        await a.value
        await b.value
        XCTAssertEqual(order.lines, ["alarm", "second"])
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testASecondAlarmGoesBeforeTheOrdinaryLinesWaitingAndLetsTheFirstPlayOn() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        let first = VoicePlayer.Turn(alarm: true), ordinary = VoicePlayer.Turn(alarm: false)
        let second = VoicePlayer.Turn(alarm: true)
        let firstGoes = await voice.take(first)
        XCTAssertTrue(firstGoes)
        let order = Played()
        let a = Task { if await voice.take(ordinary) { order.lines.append("ordinary"); voice.pass(ordinary) } }
        for _ in 0..<1000 where voice.waiting.isEmpty { await Task.yield() }
        let b = Task { if await voice.take(second) { order.lines.append("second"); voice.pass(second) } }
        for _ in 0..<1000 where voice.waiting.count < 2 { await Task.yield() }
        XCTAssertTrue(voice.waiting.first === second, "the second alarm waits before the ordinary line")
        XCTAssertNil(first.stopped, "an alarm playing isn't ended for another")
        voice.pass(first)
        await a.value
        await b.value
        XCTAssertEqual(order.lines, ["second", "ordinary"])
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testAlarmsWaitingKeepTheOrderTheyCameIn() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        let line = VoicePlayer.Turn(alarm: false)
        let one = VoicePlayer.Turn(alarm: true), two = VoicePlayer.Turn(alarm: true)
        _ = await voice.take(line)
        let order = Played()
        let a = Task { if await voice.take(one) { order.lines.append("one"); voice.pass(one) } }
        for _ in 0..<1000 where voice.waiting.isEmpty { await Task.yield() }
        let b = Task { if await voice.take(two) { order.lines.append("two"); voice.pass(two) } }
        for _ in 0..<1000 where voice.waiting.count < 2 { await Task.yield() }
        XCTAssertEqual(line.stopped, "It was stopped for an alarm.")
        voice.pass(line)
        await a.value
        await b.value
        XCTAssertEqual(order.lines, ["one", "two"])
    }

    @MainActor
    func testAnotherSoundTakingTheSpeakerEndsTheLineAndTheNextHasItsTurn() async {
        let iPad = NotificationCenter()
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true }, notifications: iPad)
        let alarm = VoicePlayer.Turn(alarm: true), next = VoicePlayer.Turn(alarm: true)
        _ = await voice.take(alarm)
        let order = Played()
        let waited = Task { if await voice.take(next) { order.lines.append("next"); voice.pass(next) } }
        for _ in 0..<1000 where voice.waiting.isEmpty { await Task.yield() }
        let ended = AVAudioSession.InterruptionType.ended.rawValue
        iPad.post(name: AVAudioSession.interruptionNotification, object: nil,
                  userInfo: [AVAudioSessionInterruptionTypeKey: ended])
        for _ in 0..<100 { await Task.yield() }
        XCTAssertNil(alarm.stopped, "an interruption's end stops nothing")
        let began = AVAudioSession.InterruptionType.began.rawValue
        iPad.post(name: AVAudioSession.interruptionNotification, object: nil,
                  userInfo: [AVAudioSessionInterruptionTypeKey: began])
        for _ in 0..<1000 where alarm.stopped == nil { await Task.yield() }
        XCTAssertEqual(alarm.stopped, VoicePlayer.interruptedWhy)
        XCTAssertNil(next.stopped, "a line waiting keeps its turn")
        voice.pass(alarm)
        await waited.value
        XCTAssertEqual(order.lines, ["next"])
    }

    @MainActor
    func testAnAlarmNeverWaitsForALineStillBeingFetched() async throws {
        let line = try XCTUnwrap(VoiceLine(ordinary)), loud = try XCTUnwrap(VoiceLine(alarm))
        let asked = Played()
        let voice = VoicePlayer(fetch: { line in
            asked.lines.append(line.audio)
            if !line.alarm { try await Task.sleep(nanoseconds: 60_000_000_000) }
            return Data([1])
        }, speakerOn: { true })
        let slow = VoicePlayer.Turn(alarm: false), next = VoicePlayer.Turn(alarm: true)
        _ = await voice.take(slow)
        let fetching = Task { () -> VoicePlayer.Fetched in
            defer { voice.pass(slow) }
            return await voice.sound(of: line, for: slow)
        }
        for _ in 0..<1000 where asked.lines.isEmpty { await Task.yield() }
        let began = Date()
        let goes = await voice.take(next)
        XCTAssertTrue(goes)
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "the alarm has its turn at once")
        guard case let .none(why) = await fetching.value else { return XCTFail("the line's sound came") }
        XCTAssertEqual(why, "It was stopped for an alarm.")
        guard case let .ready(sound) = await voice.sound(of: loud, for: next) else { return XCTFail("no alarm") }
        XCTAssertEqual(sound, Data([1]))
        voice.pass(next)
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testALineEndedBeforeItsFetchIsNeverFetched() async throws {
        let asked = Played()
        let voice = VoicePlayer(fetch: { asked.lines.append($0.audio); return Data() }, speakerOn: { true })
        let turn = VoicePlayer.Turn(alarm: false)
        _ = await voice.take(turn)
        voice.stop()
        let line = try XCTUnwrap(VoiceLine(ordinary))
        guard case let .none(why) = await voice.sound(of: line, for: turn) else {
            return XCTFail("fetched")
        }
        XCTAssertEqual(why, "It was stopped.")
        XCTAssertEqual(asked.lines, [])
    }

    func testAnOrdinaryLinesSoundIsWaitedForAMinute() throws {
        XCTAssertEqual(try XCTUnwrap(VoiceLine(ordinary)).wait, 60, "a long line takes a server that long to make")
        XCTAssertEqual(try XCTUnwrap(VoiceLine(alarm)).wait, 20)
    }

    @MainActor
    func testStopAudioEndsTheLinePlayingAndEveryLineWaiting() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        let first = VoicePlayer.Turn(alarm: false), second = VoicePlayer.Turn(alarm: true)
        _ = await voice.take(first)
        let waited = Task { await voice.take(second) }
        for _ in 0..<1000 where voice.waiting.isEmpty { await Task.yield() }
        voice.stop()
        let secondGoes = await waited.value
        XCTAssertFalse(secondGoes)
        XCTAssertEqual(second.stopped, "It was stopped.")
        XCTAssertEqual(first.stopped, "It was stopped.")
        XCTAssertTrue(voice.waiting.isEmpty)
    }

    func testALineKeepsTheMicsSessionAndTakesThePlaybackOneOtherwise() {
        XCTAssertTrue(VoiceLine.keeps(.playAndRecord, micRunning: true), "a line during a talk turn doesn't stop the mic")
        XCTAssertFalse(VoiceLine.keeps(.playAndRecord, micRunning: false), "after a talk turn, a line takes the playback one again")
        XCTAssertFalse(VoiceLine.keeps(.playback, micRunning: false))
        XCTAssertFalse(VoiceLine.keeps(.ambient, micRunning: true))
    }

    @MainActor
    func testTheSoundIsGivenBackOnlyWhenNoLineWaitsAndNoMicRuns() async {
        let given = Played()
        var micRunning = false
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true }, micRunning: { micRunning },
                                giveBack: { given.lines.append("given back") })
        let first = VoicePlayer.Turn(alarm: false), second = VoicePlayer.Turn(alarm: false)
        _ = await voice.take(first)
        let waited = Task { await voice.take(second) }
        for _ in 0..<1000 where voice.waiting.isEmpty { await Task.yield() }
        voice.pass(first)
        _ = await waited.value
        XCTAssertEqual(given.lines, [], "a line still waited")
        micRunning = true
        voice.pass(second)
        XCTAssertEqual(given.lines, [], "the mic still ran")
        let third = VoicePlayer.Turn(alarm: true)
        _ = await voice.take(third)
        micRunning = false
        voice.pass(third)
        XCTAssertEqual(given.lines, ["given back"])
        voice.pass(third)
        XCTAssertEqual(given.lines, ["given back"], "a turn already over gives nothing back again")
    }

    @MainActor
    func testTheMicClosingGivesTheSoundBackOnlyWhenNoLineHasItsTurn() async {
        let given = Played()
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true },
                                giveBack: { given.lines.append("given back") })
        let line = VoicePlayer.Turn(alarm: false)
        _ = await voice.take(line)
        voice.micClosed()
        XCTAssertEqual(given.lines, [], "a line has its turn")
        voice.pass(line)
        XCTAssertEqual(given.lines, ["given back"], "the line gives it back when its turn is over")
        voice.micClosed()
        XCTAssertEqual(given.lines, ["given back", "given back"], "no line has its turn")
    }

    @MainActor
    func testClosingAPairingWithNoVoiceGivesTheSoundBack() {
        let suite = "viewer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        let given = Played()
        model.giveBack = { given.lines.append("given back") }
        model.showList()
        XCTAssertEqual(given.lines, ["given back"], "the mic closed, and no voice holds a line")
    }

    @MainActor
    func testAPlayWithNoSoundIsRefusedInWords() async {
        let voice = VoicePlayer(fetch: { _ in Data() }, speakerOn: { true })
        guard case let .refused(words, _) = await voice.play(["text": "Hello."]) else { return XCTFail("taken") }
        XCTAssertEqual(words, "The line names no sound on this server.")
    }
}

/// The lines played, in order, kept by reference for the tasks that play them.
private final class Played {
    var lines: [String] = []
}
