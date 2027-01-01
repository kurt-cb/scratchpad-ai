import AVFoundation
import Foundation

/// What the iPad sounds itself for an alarm whose sound didn't come: a tone, and words.
@MainActor
protocol OwnVoice: AnyObject {
    /// Sounds the tone: true once it has sounded to its end.
    func tone() async -> Bool
    /// Says the words: true once they're said to their end.
    func say(_ words: String) async -> Bool
    /// Ends what it's sounding, which answers false. A sound whose end iOS never tells ends so too,
    /// once its limit has passed.
    func stop()
}

/// How long a sound may take before it's given up on. iOS may never say that a sound has ended, and
/// every line after it would wait.
enum SoundLimit {
    /// How long a sound may take to begin, and over its own length, in seconds.
    static let slack: TimeInterval = 5
    /// The length a sound is taken to have when it gives none, in seconds.
    static let unknownLength: TimeInterval = 120
    /// The longest length a sound is believed to have, in seconds.
    static let longest: TimeInterval = 3600

    /// The length to hold a sound to.
    static func length(_ given: TimeInterval) -> TimeInterval {
        given.isFinite && given > 0 ? min(given, longest) : unknownLength
    }

    /// Does `then` once the seconds have passed, unless it's cancelled first.
    @MainActor
    static func after(_ seconds: TimeInterval, _ then: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { then() }
        }
    }

    /// Does `then` once a sound that began now is past its length by `slack`, and didn't move on in
    /// that time, unless it's cancelled first. One that still moves on is looked at again each `slack`.
    @MainActor
    static func past(_ p: AVAudioPlayer, slack: TimeInterval, _ then: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(length(p.duration) * 1_000_000_000))
            while !Task.isCancelled {
                let place = p.currentTime
                try? await Task.sleep(nanoseconds: UInt64(slack * 1_000_000_000))
                if Task.isCancelled { return }
                if p.currentTime <= place { return then() }
            }
        }
    }
}

/// The iPad's own voice, in the language its owner chose, and a tone the app makes. Neither needs
/// the server or a network. Both sound in the session the app already holds.
@MainActor
final class DeviceVoice: NSObject, OwnVoice, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    /// How long the voice may take over each character it has left to say, in seconds: slower than it
    /// speaks.
    static let perCharacter: TimeInterval = 0.12

    private let synthesizer: AVSpeechSynthesizer
    private let makePlayer: (Data) throws -> AVAudioPlayer
    private let slack: TimeInterval
    private var player: AVAudioPlayer?
    private var utterance: AVSpeechUtterance?
    private var limit: Task<Void, Never>?
    private var finished: CheckedContinuation<Bool, Never>?

    /// `slack` is how long the voice has to begin, and how far over its length a sound may run.
    init(synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer(),
         makePlayer: @escaping (Data) throws -> AVAudioPlayer = { try AVAudioPlayer(data: $0) },
         slack: TimeInterval = SoundLimit.slack) {
        self.synthesizer = synthesizer
        self.makePlayer = makePlayer
        self.slack = slack
        super.init()
        synthesizer.delegate = self
    }

    func tone() async -> Bool {
        guard let p = try? makePlayer(Self.toneSound) else { return false }
        p.delegate = self
        player = p
        guard p.play() else {
            player = nil
            return false
        }
        limit = SoundLimit.past(p, slack: slack) { [weak self] in
            if let self, self.player === p { self.stop() }
        }
        return await withCheckedContinuation { finished = $0 }
    }

    func say(_ words: String) async -> Bool {
        let u = AVSpeechUtterance(string: words)
        utterance = u
        hold(u, to: slack)
        return await withCheckedContinuation {
            finished = $0
            synthesizer.speak(u)
        }
    }

    func stop() {
        player?.stop()
        if utterance != nil { synthesizer.stopSpeaking(at: .immediate) }
        finish(false)
    }

    /// Gives the voice this long from now, in place of what it had.
    private func hold(_ u: AVSpeechUtterance, to seconds: TimeInterval) {
        limit?.cancel()
        limit = SoundLimit.after(seconds) { [weak self] in
            if let self, self.utterance === u { self.stop() }
        }
    }

    /// The voice has come this far in the words: it has time for what's left, so slow words are never
    /// cut off while it still says them.
    private func reached(_ place: Int, in u: AVSpeechUtterance) {
        guard u === utterance else { return }
        let left = max(0, u.speechString.utf16.count - place)
        hold(u, to: slack + Double(left) * Self.perCharacter)
    }

    private func finish(_ whole: Bool) {
        limit?.cancel()
        limit = nil
        player = nil
        utterance = nil
        let c = finished
        finished = nil
        c?.resume(returning: whole)
    }

    /// Three short beeps, as WAV: 16-bit mono.
    static let toneSound: Data = {
        let rate = 22_050, beep = rate / 5, gap = rate / 10, fade = 200.0
        var samples: [Int16] = []
        for _ in 0..<3 {
            for i in 0..<beep {
                let edge = min(1, Double(min(i, beep - i)) / fade)
                let turns = 880 * Double(i) / Double(rate)
                samples.append(Int16(sin(2 * Double.pi * turns) * edge * 26_000))
            }
            samples.append(contentsOf: [Int16](repeating: 0, count: gap))
        }
        var wav = Data()
        func put<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { wav.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        wav.append(contentsOf: "RIFF".utf8)
        put(36 + bytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(rate))
        put(UInt32(rate * 2))
        put(UInt16(2))
        put(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        put(bytes)
        samples.forEach { put($0) }
        return wav
    }()

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.finish(flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.finish(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.reached(0, in: utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let place = characterRange.location
        Task { @MainActor in self.reached(place, in: utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.finish(true) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.finish(false) } }
    }
}
