import AVFoundation
import Foundation

/// The talk path: a talk button's turn or the mic button's, sent while the person talks, in parts of 16 kHz mono signed
/// 16-bit little-endian PCM. Each part is at most 64 KB, numbered from 0, and the last carries
/// end=1. Only the person's press opens the mic, and the reply comes back as `play` on the channel.
///
/// References: docs/DESIGN.md, section 4
struct TalkTurn {
    static let partBytes = 64 * 1024
    static let rate = 16_000.0

    let id: String
    let target: String
    private(set) var next = 0
    private var held = Data()

    init(target: String, id: String = UUID().uuidString.lowercased()) {
        self.target = target
        self.id = id
    }

    /// Takes more of the turn's sound: the parts now whole, in order.
    mutating func take(_ pcm: Data) -> [(part: Int, body: Data)] {
        held.append(pcm)
        var whole: [(part: Int, body: Data)] = []
        while held.count >= TalkTurn.partBytes {
            whole.append((next, Data(held.prefix(TalkTurn.partBytes))))
            held = Data(held.dropFirst(TalkTurn.partBytes))
            next += 1
        }
        return whole
    }

    /// The turn's last part: whatever is left, which may be nothing.
    mutating func end() -> (part: Int, body: Data) {
        let last = (next, held)
        held = Data()
        next += 1
        return last
    }

    /// A part's query on the talk path.
    func query(part: Int, end: Bool) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
        let t = target.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "?turn=\(id)&target=\(t)&part=\(part)" + (end ? "&end=1" : "")
    }
}

/// What a turn came to: what the server heard, which may be nothing, or why it was ended.
enum TalkOutcome: Equatable {
    case heard(String?)
    case ended(String)
}

/// Sends one turn's parts in order, each after the one before is answered. A refusal ends the turn:
/// the parts after it aren't sent, and the turn is answered with the server's words.
@MainActor
final class TalkSender {
    typealias Post = (String, Data) async throws -> (Int, Data)

    private let path: String
    private let post: Post
    private var turn: TalkTurn
    private var sending: Task<Void, Never>?
    private var failed: String?
    private var heard: String?

    init(path: String, target: String, post: @escaping Post) {
        self.path = path
        self.post = post
        turn = TalkTurn(target: target)
    }

    /// More of the person's voice.
    func take(_ pcm: Data) {
        for part in turn.take(pcm) { send(part.part, part.body, end: false) }
    }

    /// The person let go: the last part, and what the server heard.
    func finish() async -> TalkOutcome {
        let last = turn.end()
        send(last.part, last.body, end: true)
        await sending?.value
        if let failed { return .ended(failed) }
        return .heard(heard)
    }

    private func send(_ part: Int, _ body: Data, end: Bool) {
        let before = sending
        let query = turn.query(part: part, end: end)
        sending = Task { [weak self] in
            await before?.value
            guard let self, self.failed == nil else { return }
            do {
                let (status, data) = try await self.post(self.path + query, body)
                let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                guard (200..<300).contains(status) else {
                    self.failed = (doc?["error"] as? String) ?? "The server refused the turn (\(status))."
                    return
                }
                if end { self.heard = doc?["heard"] as? String }
            } catch let e as ViewerError {
                self.failed = e.words
            } catch {
                self.failed = "The turn couldn't be sent."
            }
        }
    }
}

/// The mic, open only while the person presses a talk button or the mic button. It gives its sound as the talk path's
/// PCM, on the main actor.
@MainActor
final class Mic {
    private let engine = AVAudioEngine()
    private(set) var running = false

    /// Whether the person lets this app use the mic; asked the first time.
    static func allowed() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func start(_ deliver: @escaping @MainActor (Data) -> Void) throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .duckOthers])
        try session.setActive(true)
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: TalkTurn.rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: from, to: to)
        else { throw ViewerError.words("This iPad's mic can't be read.", fix: nil) }
        input.installTap(onBus: 0, bufferSize: 4096, format: from) { buffer, _ in
            let frames = AVAudioFrameCount(Double(buffer.frameLength) * TalkTurn.rate / from.sampleRate) + 1
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: frames) else { return }
            var given = false
            var error: NSError?
            _ = converter.convert(to: out, error: &error) { _, status in
                if given {
                    status.pointee = .noDataNow
                    return nil
                }
                given = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let samples = out.int16ChannelData, out.frameLength > 0 else { return }
            let pcm = Data(bytes: samples[0], count: Int(out.frameLength) * 2)
            Task { @MainActor in deliver(pcm) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw ViewerError.words("This iPad's mic wouldn't start.", fix: nil)
        }
        running = true
    }

    func close() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }
}
