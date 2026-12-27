import AVFoundation
import Foundation

/// The voice: the channel's `play` and `stop_audio`. The server decides whether a line is an alarm
/// and whether the speaker switch may keep it from playing; the app keeps no alarm rules of its own.
/// A line is fetched through the pinned key and played as it is, WAV or MPEG. A line the switch
/// silences, or the platform keeps from sounding, is answered `muted` with why, never `played`.
///
/// References: docs/DESIGN.md, section 3
struct VoiceLine {
    let audio: String
    let alarm: Bool
    let silenceable: Bool

    /// The `play` command's line, or nil when its args aren't the contract's.
    init?(_ args: [String: Any]) {
        guard let audio = args["audio"] as? String, audio.hasPrefix("/"), !audio.hasPrefix("//") else { return nil }
        self.audio = audio
        alarm = (args["alarm"] as? Bool) ?? false
        silenceable = (args["silenceable"] as? Bool) ?? !alarm
    }

    /// How long its sound is waited for, in seconds. A server may make a long line's sound only once
    /// it's asked for. An alarm that can't be fetched is said to have failed sooner.
    var wait: TimeInterval { alarm ? 20 : 60 }

    /// Whether it plays, or why not: the switch silences only a line the server lets it silence, and
    /// nothing sounds at zero volume.
    func muted(speakerOn: Bool, volume: Float) -> String? {
        if silenceable && !speakerOn { return "The speaker switch is off." }
        if volume <= 0 { return "The iPad's volume is at zero." }
        return nil
    }

    /// Whether a line plays in the session's category as it is: the mic's, while a talk turn runs,
    /// which plays as well as it records, so a line never stops the mic. Once the mic has closed, a
    /// line takes the playback category again, so an alarm interrupts other apps' sound.
    static func keeps(_ category: AVAudioSession.Category, micRunning: Bool) -> Bool {
        micRunning && category == .playAndRecord
    }

    static func data(_ result: String, why: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["result": result]
        if let why { d["why"] = why }
        return d
    }
}

/// The app's hold on the iPad's sound.
enum SoundSession {
    /// Gives the iPad's sound back once no line plays and no mic runs: other apps' sound, lowered or
    /// stopped for a line or the mic, comes back.
    static func giveBack() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Plays one line at a time, in the order they come. An alarm ends an ordinary line playing and
/// goes before the ordinary lines waiting; `stop_audio` ends the line playing and those waiting.
/// A line ended while its sound is still being fetched gives its turn up at once.
/// A line ended so is answered `failed`, saying why. When the last line's turn is over and no mic
/// runs, the iPad's sound is given back.
@MainActor
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    typealias Fetch = (VoiceLine) async throws -> Data

    /// One line's place: playing, fetching its sound, or waiting its turn.
    final class Turn {
        let alarm: Bool
        var stopped: String?
        var fetching: Task<Data, Error>?
        var go: CheckedContinuation<Bool, Never>?

        init(alarm: Bool) {
            self.alarm = alarm
        }
    }

    private let fetch: Fetch
    private let speakerOn: () -> Bool
    private let micRunning: () -> Bool
    private let giveBack: () -> Void
    private var player: AVAudioPlayer?
    private var finished: CheckedContinuation<[String: Any], Never>?
    /// The line whose turn it is, and those waiting, alarms first.
    private(set) var current: Turn?
    private(set) var waiting: [Turn] = []

    /// `notifications` is where the iPad says another sound took its speaker: the default centre.
    /// `giveBack` gives the iPad's sound back: `SoundSession.giveBack`.
    init(fetch: @escaping Fetch, speakerOn: @escaping () -> Bool,
         micRunning: @escaping () -> Bool = { false },
         giveBack: @escaping () -> Void = SoundSession.giveBack,
         notifications: NotificationCenter = .default) {
        self.fetch = fetch
        self.speakerOn = speakerOn
        self.micRunning = micRunning
        self.giveBack = giveBack
        super.init()
        notifications.addObserver(self, selector: #selector(interruption(_:)),
                                  name: AVAudioSession.interruptionNotification, object: nil)
    }

    /// Why a line ends when another sound takes the iPad's speaker.
    static let interruptedWhy = "Another sound took the iPad's speaker, such as a call."

    /// The channel's doers for the voice.
    var doers: [String: Channel.Doer] {
        ["play": { [weak self] c in await self?.play(c.args) ?? .refused("The voice isn't running.", fix: nil) },
         "stop_audio": { [weak self] _ in self?.stop(); return .done(nil) }]
    }

    func play(_ args: [String: Any]) async -> ChannelOutcome {
        guard let line = VoiceLine(args) else { return .refused("The line names no sound on this server.", fix: nil) }
        let session = AVAudioSession.sharedInstance()
        if let why = line.muted(speakerOn: speakerOn(), volume: session.outputVolume) {
            return .done(VoiceLine.data("muted", why: why))
        }
        let turn = Turn(alarm: line.alarm)
        guard await take(turn) else { return .done(VoiceLine.data("failed", why: turn.stopped ?? "It was stopped.")) }
        defer { pass(turn) }
        let sound: Data
        switch await self.sound(of: line, for: turn) {
        case let .ready(data): sound = data
        case let .none(why): return .done(VoiceLine.data("failed", why: why))
        }
        do {
            if !VoiceLine.keeps(session.category, micRunning: micRunning()) {
                try session.setCategory(.playback, mode: .spokenAudio, options: line.alarm ? [] : [.duckOthers])
            }
            try session.setActive(true)
        } catch {
            return .done(VoiceLine.data("failed", why: "The iPad didn't give this app its speaker: another app holds its sound, such as a call."))
        }
        do {
            let p = try AVAudioPlayer(data: sound)
            p.delegate = self
            player = p
            guard p.play() else {
                player = nil
                return .done(VoiceLine.data("failed", why: "The iPad wouldn't play the line."))
            }
        } catch {
            player = nil
            return .done(VoiceLine.data("failed", why: "The line's sound isn't WAV or MPEG the iPad can play."))
        }
        return .done(await withCheckedContinuation { finished = $0 })
    }

    enum Fetched {
        case ready(Data)
        case none(why: String)
    }

    /// A line's sound, or why there's none: the line's end, when it's ended first.
    func sound(of line: VoiceLine, for turn: Turn) async -> Fetched {
        if let why = turn.stopped { return .none(why: why) }
        let fetching = Task { try await fetch(line) }
        turn.fetching = fetching
        defer { turn.fetching = nil }
        do {
            let sound = try await withTaskCancellationHandler { try await fetching.value } onCancel: { fetching.cancel() }
            if let why = turn.stopped { return .none(why: why) }
            return .ready(sound)
        } catch {
            return .none(why: turn.stopped ?? (error as? ViewerError)?.words ?? "The line's sound couldn't be fetched.")
        }
    }

    /// Ends the line playing and every line waiting.
    func stop() {
        let left = waiting
        waiting = []
        for turn in left {
            turn.stopped = "It was stopped."
            turn.go?.resume(returning: false)
            turn.go = nil
        }
        if let now = current { end(now, why: "It was stopped.") }
    }

    /// Waits for a line's turn: true to play it, false when it was stopped while it waited.
    func take(_ turn: Turn) async -> Bool {
        guard let now = current else {
            current = turn
            return true
        }
        if turn.alarm {
            waiting.insert(turn, at: waiting.firstIndex { !$0.alarm } ?? waiting.count)
            if !now.alarm { end(now, why: "It was stopped for an alarm.") }
        } else {
            waiting.append(turn)
        }
        return await withCheckedContinuation { c in
            if current === turn { c.resume(returning: true) } else { turn.go = c }
        }
    }

    /// Another sound took the iPad's speaker: the line whose turn it is ends, since the iPad pauses
    /// it and says nothing when it would have ended. The lines waiting keep their turns.
    func interrupted() {
        if let now = current { end(now, why: Self.interruptedWhy) }
    }

    @objc nonisolated private func interruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        Task { @MainActor in self.interrupted() }
    }

    /// The mic closed: with no line having its turn, the iPad's sound is given back. A line that
    /// has it gives the sound back when its turn is over.
    func micClosed() {
        if current == nil { giveBack() }
    }

    /// A line's turn is over: the next line waiting has its turn. With none waiting and no mic
    /// running, the iPad's sound is given back.
    func pass(_ turn: Turn) {
        guard current === turn else { return }
        current = nil
        guard !waiting.isEmpty else {
            if !micRunning() { giveBack() }
            return
        }
        let next = waiting.removeFirst()
        current = next
        next.go?.resume(returning: true)
        next.go = nil
    }

    /// Ends a line: one fetching its sound stops fetching, and one playing stops now.
    private func end(_ turn: Turn, why: String) {
        turn.stopped = why
        turn.fetching?.cancel()
        guard current === turn, let p = player else { return }
        p.stop()
        player = nil
        finish(VoiceLine.data("failed", why: why))
    }

    private func finish(_ data: [String: Any]) {
        let c = finished
        finished = nil
        c?.resume(returning: data)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.player = nil
            self.finish(flag ? VoiceLine.data("played") : VoiceLine.data("failed", why: "The line didn't play to its end."))
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.player = nil
            self.finish(VoiceLine.data("failed", why: "The line's sound couldn't be read."))
        }
    }
}
