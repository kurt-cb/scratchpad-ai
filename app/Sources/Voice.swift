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

    /// Whether it plays, or why not: the switch silences only a line the server lets it silence, and
    /// nothing sounds at zero volume.
    func muted(speakerOn: Bool, volume: Float) -> String? {
        if silenceable && !speakerOn { return "The speaker switch is off." }
        if volume <= 0 { return "The iPad's volume is at zero." }
        return nil
    }

    static func data(_ result: String, why: String? = nil) -> [String: Any] {
        var d: [String: Any] = ["result": result]
        if let why { d["why"] = why }
        return d
    }
}

/// Plays one line at a time. A new line, or `stop_audio`, ends the one playing, which is answered
/// `failed`, saying it was stopped.
@MainActor
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    typealias Fetch = (String) async throws -> Data

    private let fetch: Fetch
    private let speakerOn: () -> Bool
    private var player: AVAudioPlayer?
    private var finished: CheckedContinuation<[String: Any], Never>?

    init(fetch: @escaping Fetch, speakerOn: @escaping () -> Bool) {
        self.fetch = fetch
        self.speakerOn = speakerOn
    }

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
        let sound: Data
        do {
            sound = try await fetch(line.audio)
        } catch let e as ViewerError {
            return .done(VoiceLine.data("failed", why: e.words))
        } catch {
            return .done(VoiceLine.data("failed", why: "The line's sound couldn't be fetched."))
        }
        stop()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: line.alarm ? [] : [.duckOthers])
            try session.setActive(true)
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

    func stop() {
        guard let p = player else { return }
        p.stop()
        player = nil
        end(VoiceLine.data("failed", why: "It was stopped."))
    }

    private func end(_ data: [String: Any]) {
        let c = finished
        finished = nil
        c?.resume(returning: data)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.player = nil
            self.end(flag ? VoiceLine.data("played") : VoiceLine.data("failed", why: "The line didn't play to its end."))
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.player = nil
            self.end(VoiceLine.data("failed", why: "The line's sound couldn't be read."))
        }
    }
}
