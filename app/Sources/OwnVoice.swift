import AVFoundation
import Foundation

/// What the iPad sounds itself for an alarm whose sound didn't come: a tone, and words.
@MainActor
protocol OwnVoice: AnyObject {
    /// Sounds the tone: true once it has sounded to its end.
    func tone() async -> Bool
    /// Says the words: true once they're said to their end.
    func say(_ words: String) async -> Bool
    /// Ends what it's sounding, which answers false.
    func stop()
}

/// The iPad's own voice, in the language its owner chose, and a tone the app makes. Neither needs
/// the server or a network. Both sound in the session the app already holds.
@MainActor
final class DeviceVoice: NSObject, OwnVoice, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    /// How long the voice has to begin, in seconds. One that never begins would hold up every line
    /// after it.
    static let beginsWithin: TimeInterval = 5

    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var utterance: AVSpeechUtterance?
    private var begun = false
    private var finished: CheckedContinuation<Bool, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func tone() async -> Bool {
        guard let p = try? AVAudioPlayer(data: Self.toneSound) else { return false }
        p.delegate = self
        player = p
        guard p.play() else {
            player = nil
            return false
        }
        return await withCheckedContinuation { finished = $0 }
    }

    func say(_ words: String) async -> Bool {
        let u = AVSpeechUtterance(string: words)
        utterance = u
        begun = false
        let clock = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.beginsWithin * 1_000_000_000))
            guard !Task.isCancelled, let self, self.utterance === u, !self.begun else { return }
            self.stop()
        }
        defer { clock.cancel() }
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

    private func finish(_ whole: Bool) {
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
        Task { @MainActor in if utterance === self.utterance { self.begun = true } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.finish(true) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.finish(false) } }
    }
}
