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

    // An alarm the server marks `if_no_sound`, whose sound doesn't come.

    private let marked: [String: Any] = ["audio": "/viewer/voice/9.wav", "text": " Smoke in the hall. ", "urgency": "danger",
                                         "alarm": true, "silenceable": false, "if_no_sound": "tone_and_text"]

    @MainActor
    private func player(_ own: OwnVoice, within: TimeInterval = 0.3, takeSound: @escaping (Bool, Bool) throws -> Void = { _, _ in },
                        volume: @escaping () -> Float = { 1 }, fetch: @escaping VoicePlayer.Fetch) -> VoicePlayer {
        VoicePlayer(fetch: fetch, speakerOn: { true }, giveBack: {}, takeSound: takeSound, volume: volume,
                    ownVoice: own, wholeWithin: within, notifications: NotificationCenter())
    }

    /// Plays a line: its result and why.
    @MainActor
    private func outcome(_ voice: VoicePlayer, _ args: [String: Any]) async -> (String, String) {
        guard case let .done(data) = await voice.play(args) else { return ("refused", "") }
        return (data?["result"] as? String ?? "", data?["why"] as? String ?? "")
    }

    func testOnlyAMarkedAlarmWithWordsIsSaidInTheIPadsOwnVoice() {
        XCTAssertEqual(VoiceLine(marked)?.ownWords, "Smoke in the hall.")
        for change in [["if_no_sound": "silence"], ["if_no_sound": NSNull()], ["alarm": false], ["text": "  "], ["text": NSNull()]] as [[String: Any]] {
            XCTAssertNil(VoiceLine(marked.merging(change) { _, new in new })?.ownWords, "\(change)")
        }
        XCTAssertEqual(VoiceLine.wholeWithin, 8)
    }

    @MainActor
    func testAMarkedAlarmsFailedFetchIsAToneAndItsWords() async {
        let own = StandInVoice()
        let voice = player(own) { _ in throw ViewerError.words("The server has no such line.", fix: nil) }
        let (result, why) = await outcome(voice, marked)
        XCTAssertEqual(result, "played")
        XCTAssertEqual(why, "The iPad sounded a tone and said the words in its own voice, since the line's own sound was missing: The server has no such line.")
        XCTAssertEqual(own.sounded, ["tone", "Smoke in the hall."])
        XCTAssertNil(voice.current, "its turn is over")
    }

    @MainActor
    func testAnAlarmWithoutTheMarkFailsAsItDidAndIsWaitedForPastTheLimit() async {
        let own = StandInVoice()
        let voice = player(own, within: 0.05) { _ in
            try await Task.sleep(nanoseconds: 400_000_000)
            throw ViewerError.words("The server has no such line.", fix: nil)
        }
        let (result, why) = await outcome(voice, marked.filter { $0.key != "if_no_sound" })
        XCTAssertEqual(result, "failed")
        XCTAssertEqual(why, "The server has no such line.")
        XCTAssertEqual(own.sounded, [])
    }

    @MainActor
    func testASoundInATrickleIsGivenUpOnAtTheLimit() async {
        let own = StandInVoice(), came = Played()
        let voice = player(own) { _ in
            var sound = Data()
            for _ in 0..<600 {
                try await Task.sleep(nanoseconds: 50_000_000)
                sound.append(0)
            }
            came.lines.append("whole")
            return sound
        }
        let began = Date()
        let (result, why) = await outcome(voice, marked)
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        XCTAssertEqual(result, "played")
        XCTAssertTrue(why.contains("It didn't come whole within"), why)
        XCTAssertEqual(own.sounded, ["tone", "Smoke in the hall."])
        XCTAssertEqual(came.lines, [], "the fetch was ended")
    }

    @MainActor
    func testASoundThatComesOnceTheToneHasBegunIsNeverPlayed() async {
        let own = StandInVoice(), gate = Gate()
        // A fetch that takes no notice of being ended, so its sound does come.
        let voice = player(own) { _ in
            await gate.opened()
            return DeviceVoice.toneSound
        }
        own.onTone = {
            gate.open()
            for _ in 0..<1000 { await Task.yield() }
        }
        let (result, why) = await outcome(voice, marked)
        XCTAssertEqual(result, "played")
        XCTAssertTrue(why.contains("in its own voice"), why)
        XCTAssertEqual(own.sounded, ["tone", "Smoke in the hall."])
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testAMarkedAlarmsSoundTheIPadCantPlayIsAToneAndItsWords() async {
        let own = StandInVoice()
        let voice = player(own) { _ in Data("not a sound".utf8) }
        let (result, why) = await outcome(voice, marked)
        XCTAssertEqual(result, "played")
        XCTAssertTrue(why.contains("isn't WAV or MPEG"), why)
        XCTAssertEqual(own.sounded, ["tone", "Smoke in the hall."])
    }

    @MainActor
    func testWordsThatArentSaidAreFailedAndAMissingToneStillHasThem() async {
        let mute = StandInVoice()
        mute.says = false
        let failed = await outcome(player(mute) { _ in throw URLError(.timedOut) }, marked)
        XCTAssertEqual(failed.0, "failed")
        XCTAssertTrue(failed.1.contains("didn't say that its own voice finished the words"), failed.1)
        let toneless = StandInVoice()
        toneless.tones = false
        let said = await outcome(player(toneless) { _ in throw URLError(.timedOut) }, marked)
        XCTAssertEqual(said.0, "played")
        XCTAssertTrue(said.1.contains("didn't say that its tone sounded"), said.1)
        XCTAssertEqual(toneless.sounded, ["tone", "Smoke in the hall."])
    }

    @MainActor
    func testStoppedDuringItsFetchOrItsToneAnAlarmSaysNothing() async {
        let own = StandInVoice(), asked = Played()
        let fetching = player(own, within: 30) { _ in
            asked.lines.append("asked")
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return Data()
        }
        let line = Task { await self.outcome(fetching, self.marked) }
        for _ in 0..<1000 where asked.lines.isEmpty { await Task.yield() }
        fetching.stop()
        let first = await line.value
        XCTAssertEqual(first.0, "failed")
        XCTAssertEqual(first.1, "It was stopped.")
        XCTAssertEqual(own.sounded, [])

        let toning = player(own) { _ in throw URLError(.timedOut) }
        own.onTone = { toning.stop() }
        let second = await outcome(toning, marked)
        XCTAssertEqual(second.0, "failed")
        XCTAssertEqual(second.1, "It was stopped.")
        XCTAssertEqual(own.sounded, ["tone"], "no words after the stop")
        XCTAssertEqual(own.stops, 2)
    }

    @MainActor
    func testNoOwnVoiceWhenAnotherAppHoldsTheSoundOrTheVolumeIsDown() async {
        let own = StandInVoice()
        let held = player(own, takeSound: { _, _ in throw URLError(.unknown) }) { _ in throw URLError(.timedOut) }
        let first = await outcome(held, marked)
        XCTAssertEqual(first.0, "failed")
        XCTAssertTrue(first.1.contains("another app holds its sound"), first.1)
        var volume: Float = 1
        let turnedDown = player(own, volume: { volume }) { _ in
            volume = 0
            throw URLError(.timedOut)
        }
        let second = await outcome(turnedDown, marked)
        XCTAssertEqual(second.0, "muted")
        XCTAssertEqual(second.1, "The iPad's volume is at zero.")
        XCTAssertEqual(own.sounded, [])
    }

    func testTheToneIsASoundTheIPadReads() throws {
        XCTAssertEqual(try AVAudioPlayer(data: DeviceVoice.toneSound).duration, 0.9, accuracy: 0.01)
    }

    @MainActor
    func testStoppingTheIPadsOwnVoiceEndsWhatItSays() async {
        let own = DeviceVoice()
        let saying = Task { await own.say("One, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve.") }
        for _ in 0..<100 { await Task.yield() }
        own.stop()
        let whole = await saying.value
        XCTAssertFalse(whole)
        own.stop()
    }

    // A sound whose end iOS never tells.

    func testASoundIsHeldToItsOwnLengthAndToASensibleOneWhenItGivesNone() {
        XCTAssertEqual(SoundLimit.slack, 5)
        XCTAssertEqual(SoundLimit.length(0.9), 0.9)
        for none in [0, -1, TimeInterval.nan, .infinity] { XCTAssertEqual(SoundLimit.length(none), 120, "\(none)") }
        XCTAssertEqual(SoundLimit.length(1e12), 3600)
    }

    @MainActor
    func testALineWhoseEndIsNeverToldFailsAndTheNextHasItsTurn() async {
        var made: [EndlessPlayer] = []
        let voice = VoicePlayer(fetch: { _ in DeviceVoice.toneSound }, speakerOn: { true }, giveBack: {}, takeSound: { _, _ in },
                                volume: { 1 }, ownVoice: StandInVoice(), makePlayer: {
                                    let p: EndlessPlayer = try made.isEmpty ? EndlessPlayer(data: $0) : EndingPlayer(data: $0)
                                    made.append(p)
                                    return p
                                }, slack: 0.3, notifications: NotificationCenter())
        let first = Task { await self.outcome(voice, self.ordinary) }
        for _ in 0..<1000 where voice.current == nil { await Task.yield() }
        let began = Date()
        let second = await outcome(voice, ordinary)
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.8, "the first had its whole length")
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        let ended = await first.value
        XCTAssertEqual(ended.0, "failed")
        XCTAssertEqual(ended.1, VoicePlayer.endlessWhy)
        XCTAssertEqual(second.0, "played")
        XCTAssertEqual(made.map(\.stopped), [true, false])
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testALineThatStillMovesOnIsNotCutOffAtItsLimit() async {
        for ends in [true, false] {
            var made: MovingPlayer?
            let voice = VoicePlayer(fetch: { _ in DeviceVoice.toneSound }, speakerOn: { true }, giveBack: {}, takeSound: { _, _ in },
                                    volume: { 1 }, ownVoice: StandInVoice(), makePlayer: {
                                        let p = try MovingPlayer(data: $0)
                                        p.ends = ends
                                        made = p
                                        return p
                                    }, slack: 0.5, notifications: NotificationCenter())
            let began = Date()
            let (result, why) = await outcome(voice, ordinary)
            // Its length and the slack are 1.4 seconds.
            XCTAssertGreaterThan(Date().timeIntervalSince(began), MovingPlayer.moves - 0.1)
            XCTAssertLessThan(Date().timeIntervalSince(began), 20)
            XCTAssertEqual(result, ends ? "played" : "failed")
            if !ends { XCTAssertEqual(why, VoicePlayer.endlessWhy) }
            XCTAssertEqual(made?.stopped, !ends, "it's stopped only once it no longer moves on")
            XCTAssertNil(voice.current)
        }
    }

    @MainActor
    func testAToneThatStillMovesOnIsNotCutOffAtItsLimit() async {
        let own = DeviceVoice(makePlayer: {
            let p = try MovingPlayer(data: $0)
            p.ends = true
            return p
        }, slack: 0.5)
        let whole = await own.tone()
        XCTAssertTrue(whole)
    }

    @MainActor
    func testTheWordsAreSaidWhenTheTonesEndIsNeverTold() async {
        let speaker = StandInSynthesizer()
        speaker.ends = true
        let own = DeviceVoice(synthesizer: speaker, makePlayer: { try EndlessPlayer(data: $0) }, slack: 0.3)
        let voice = player(own) { _ in throw URLError(.timedOut) }
        let (result, why) = await outcome(voice, marked)
        XCTAssertEqual(result, "played")
        XCTAssertTrue(why.contains("didn't say that its tone sounded"), why)
        XCTAssertEqual(speaker.said, ["Smoke in the hall."])
        XCTAssertNil(voice.current)
    }

    @MainActor
    func testWordsThatNeverBeginOrWhoseEndIsNeverToldAreGivenUpOn() async {
        for begins in [false, true] {
            let speaker = StandInSynthesizer()
            speaker.begins = begins
            let own = DeviceVoice(synthesizer: speaker, slack: 0.3)
            let began = Date()
            let whole = await own.say("Smoke.")
            XCTAssertFalse(whole)
            XCTAssertLessThan(Date().timeIntervalSince(began), 20)
            if begins { XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.9, "it has time for its words") }
            XCTAssertEqual(speaker.stops, 1)
        }
    }

    @MainActor
    func testSlowWordsAreNotCutOffWhileTheyAreStillBeingSaid() async {
        let speaker = StandInSynthesizer()
        let own = DeviceVoice(synthesizer: speaker, slack: 1)
        let words = "Smoke."
        let saying = Task { await own.say(words) }
        for _ in 0..<1000 where speaker.said.isEmpty { await Task.yield() }
        // Each step is within the limit, and all of them together are well past the first one.
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            speaker.reach(words.count)
        }
        XCTAssertEqual(speaker.stops, 0)
        speaker.end()
        let whole = await saying.value
        XCTAssertTrue(whole)
    }
}

/// A player that begins, and never says that it ended.
private class EndlessPlayer: AVAudioPlayer {
    var stopped = false

    override func play() -> Bool { true }
    override func stop() { stopped = true }
}

/// A player that plays to its end at once.
private final class EndingPlayer: EndlessPlayer {
    override func play() -> Bool {
        delegate?.audioPlayerDidFinishPlaying?(self, successfully: true)
        return true
    }
}

/// A player whose sound moves on for longer than the length it gives, and then says that it ended,
/// or never does.
private final class MovingPlayer: EndlessPlayer {
    static let moves: TimeInterval = 3
    var ends = false
    private var began = Date()

    override var currentTime: TimeInterval {
        get { min(Date().timeIntervalSince(began), Self.moves) }
        set { _ = newValue }
    }

    override func play() -> Bool {
        began = Date()
        guard ends else { return true }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.moves) {
            self.delegate?.audioPlayerDidFinishPlaying?(self, successfully: true)
        }
        return true
    }
}

/// The platform's voice, stood in for: it says only what a test has it say.
private final class StandInSynthesizer: AVSpeechSynthesizer {
    var begins = true
    var ends = false
    var said: [String] = []
    var stops = 0
    private var saying: AVSpeechUtterance?

    override func speak(_ utterance: AVSpeechUtterance) {
        said.append(utterance.speechString)
        saying = utterance
        if begins { delegate?.speechSynthesizer?(self, didStart: utterance) }
        if ends { end() }
    }

    @discardableResult
    override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stops += 1
        return true
    }

    func reach(_ place: Int) {
        guard let saying else { return }
        delegate?.speechSynthesizer?(self, willSpeakRangeOfSpeechString: NSRange(location: place, length: 0), utterance: saying)
    }

    func end() {
        guard let saying else { return }
        delegate?.speechSynthesizer?(self, didFinish: saying)
    }
}

/// The iPad's own voice, stood in for: what it was asked to sound, in order.
@MainActor
private final class StandInVoice: OwnVoice {
    var sounded: [String] = []
    var stops = 0
    var tones = true
    var says = true
    var onTone: () async -> Void = {}

    func tone() async -> Bool {
        sounded.append("tone")
        await onTone()
        return tones
    }

    func say(_ words: String) async -> Bool {
        sounded.append(words)
        return says
    }

    func stop() { stops += 1 }
}

/// Holds whoever waits at it until it's opened.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiting: CheckedContinuation<Void, Never>?

    func opened() async {
        if isOpen { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func open() {
        isOpen = true
        waiting?.resume()
        waiting = nil
    }
}

/// The lines played, in order, kept by reference for the tasks that play them.
private final class Played {
    var lines: [String] = []
}
