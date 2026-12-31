import Foundation
import UIKit

/// The agent channel, version 1: a long poll over https through the pinned key, with the token as
/// Bearer. The app starts the commands in seq order, each in a task of its own so the channel keeps
/// asking while one runs, answers each with exactly one result when it's done, and posts its events
/// oldest first. A result a post didn't take is posted again before the next poll. A 401 stops the channel; no answer, or a 5xx, is asked again after 1, 2,
/// 4… seconds, up to 30.
///
/// References: docs/DESIGN.md, section 3
struct ChannelCommand {
    let seq: Int
    let id: String
    let cmd: String
    let args: [String: Any]
}

/// What a command came to: its result's data, or why not, in words.
enum ChannelOutcome {
    case done([String: Any]?)
    case refused(String, fix: String?)
}

/// Where the channel stands: the last seq taken, in the server's numbering (its epoch).
struct ChannelLedger {
    private(set) var after: Int?
    private(set) var epoch: String?

    /// The poll's query: none on a run's first poll, so the server gives every command it holds.
    var query: String {
        guard let after, let epoch,
              let e = epoch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+")))
        else { return "" }
        return "?after=\(after)&epoch=\(e)"
    }

    /// The commands of a poll's answer not yet taken, in seq order, and whether the server started
    /// its numbering again, so the app says hello again. An answer that isn't the contract's is nil.
    mutating func take(_ answer: [String: Any]) -> (commands: [ChannelCommand], restarted: Bool)? {
        guard let epoch = answer["epoch"] as? String, let seq = answer["seq"] as? Int,
              let listed = answer["commands"] as? [Any] else { return nil }
        let restarted = self.epoch != nil && epoch != self.epoch
        let since = self.epoch == epoch ? after : nil
        var commands: [ChannelCommand] = []
        for item in listed {
            guard let c = item as? [String: Any], let s = c["seq"] as? Int, let id = c["id"] as? String,
                  let cmd = c["cmd"] as? String else { return nil }
            if let since, s <= since { continue }
            commands.append(ChannelCommand(seq: s, id: id, cmd: cmd, args: (c["args"] as? [String: Any]) ?? [:]))
        }
        commands.sort { $0.seq < $1.seq }
        self.epoch = epoch
        after = max(since ?? 0, seq, commands.last?.seq ?? 0)
        return (commands, restarted)
    }

    /// How long to wait before asking again, after this many failures in a row.
    static func retry(after failures: Int) -> TimeInterval {
        min(30, pow(2, Double(max(0, failures - 1))))
    }
}

/// How the channel reaches its server: a poll, and a post of events.
protocol ChannelTransport {
    func poll(_ query: String) async throws -> [String: Any]
    func post(_ events: [[String: Any]]) async throws
}

/// The channel through the pinned key, as the profile's `channel` names it.
struct PinnedChannelTransport: ChannelTransport {
    let pairing: Pairing
    let token: String
    let path: String
    let waitS: Int

    func poll(_ query: String) async throws -> [String: Any] {
        var client = PairingClient()
        client.timeout = TimeInterval(waitS + 15)
        let (status, data) = try await client.request(pairing.address, pin: pairing.pin, path: path + query, token: token)
        guard status == 200 else { throw ViewerError.refusal(data, status: status) }
        guard let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ViewerError.words("The server's channel answer isn't the contract's.", fix: nil)
        }
        return doc
    }

    func post(_ events: [[String: Any]]) async throws {
        let (status, data) = try await PairingClient().request(pairing.address, pin: pairing.pin, method: "POST",
                                                               path: path, token: token, json: ["events": events])
        guard (200..<300).contains(status) else { throw ViewerError.refusal(data, status: status) }
    }
}

/// One run of the channel: hello, then poll and start each command, until stopped or the server no
/// longer knows this device. Each command's result is posted when it's done.
@MainActor
final class Channel {
    /// What a command does, by its name. A command named nowhere here is answered that the app
    /// doesn't do it.
    typealias Doer = @MainActor (ChannelCommand) async -> ChannelOutcome

    private let transport: ChannelTransport
    private let doers: [String: Doer]
    private let hello: @MainActor ([String]) -> [String: Any]
    private let whatsShown: (@MainActor () -> [String: Any]?)?
    private let unpaired: @MainActor (ViewerError) -> Void
    private let sleep: (TimeInterval) async -> Void
    private var ledger = ChannelLedger()
    private var task: Task<Void, Never>?
    private(set) var failures = 0
    /// Set once the server has said it no longer knows this device.
    private(set) var refused = false
    /// The commands being done, and the results not posted yet, oldest first.
    private var doing: [UUID: Task<Void, Never>] = [:]
    private var unsent: [[String: Any]] = []
    /// Whether results are being posted, and who waits to post: one post at a time, so none is
    /// posted twice.
    private var posting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Set once this run's hello has gone.
    private(set) var greeted = false

    init(transport: ChannelTransport, doers: [String: Doer],
         hello: (@MainActor ([String]) -> [String: Any])? = nil,
         state: (@MainActor () -> [String: Any]?)? = nil,
         unpaired: @escaping @MainActor (ViewerError) -> Void,
         sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.transport = transport
        self.doers = doers
        self.hello = hello ?? { Channel.hello($0) }
        self.whatsShown = state
        self.unpaired = unpaired
        self.sleep = sleep
    }

    /// The commands this app does here, in the order the hello lists them.
    var does: [String] { doers.keys.sorted() }

    var running: Bool { task != nil }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Stops asking, and says bye: the app is closing this pairing, or forgetting it. A server that
    /// no longer knows the device, or can't be reached, isn't told.
    func farewell() async {
        stop()
        unsent = []
        guard !refused else { return }
        try? await transport.post([["event": "bye"]])
    }

    /// Posts one event of the app's own, such as `state`, once hello has gone. One the server can't
    /// take now is let go: the next `state` says what's shown again.
    func tell(_ event: [String: Any]) async {
        guard !refused, greeted else { return }
        try? await transport.post([event])
    }

    /// Runs until cancelled, or until a 401, which it reports once.
    func run() async {
        greeted = false
        while !Task.isCancelled {
            do {
                if !greeted {
                    try await transport.post(greeting())
                    greeted = true
                }
                try await flush()
                let answer = try await transport.poll(ledger.query)
                guard let taken = ledger.take(answer) else {
                    throw ViewerError.words("The server's channel answer isn't the contract's.", fix: nil)
                }
                failures = 0
                if taken.restarted { try await transport.post(greeting()) }
                for command in taken.commands {
                    if Task.isCancelled { return }
                    begin(command)
                }
            } catch let e as ViewerError where e.unpaired {
                task = nil
                refused = true
                unpaired(e)
                return
            } catch {
                if Task.isCancelled { return }
                failures += 1
                await sleep(ChannelLedger.retry(after: failures))
            }
        }
    }

    /// Does a command in a task of its own, and posts its result when it's done.
    private func begin(_ command: ChannelCommand) {
        let id = UUID()
        doing[id] = Task { [weak self] in
            guard let self else { return }
            let result = await self.result(of: command)
            self.unsent.append(result)
            try? await self.flush()
            self.doing[id] = nil
        }
    }

    /// Waits until every command started is done, and its result posted or kept for the next post.
    func settled() async {
        while let task = doing.values.first {
            await task.value
        }
    }

    /// Posts the results not posted yet, oldest first, one post at a time. Those a failed post
    /// didn't take stay for the next.
    private func flush() async throws {
        while posting {
            await withCheckedContinuation { waiters.append($0) }
        }
        posting = true
        defer {
            posting = false
            let waiting = waiters
            waiters = []
            for w in waiting { w.resume() }
        }
        while !unsent.isEmpty {
            let batch = Array(unsent.prefix(50))
            let ids = Set(batch.compactMap { $0["id"] as? String })
            try await transport.post(batch)
            unsent.removeAll { ids.contains(($0["id"] as? String) ?? "") }
        }
    }

    /// The hello, then what's shown now, when the app says.
    private func greeting() -> [[String: Any]] {
        guard let shown = whatsShown?() else { return [hello(does)] }
        return [hello(does), shown]
    }

    /// The one result a command is answered with.
    func result(of command: ChannelCommand) async -> [String: Any] {
        var event: [String: Any] = ["event": "result", "id": command.id]
        guard let doer = doers[command.cmd] else {
            event["ok"] = false
            event["error"] = "This app doesn't do \(command.cmd.prefix(32))."
            return event
        }
        switch await doer(command) {
        case let .done(data):
            event["ok"] = true
            if let data { event["data"] = data }
        case let .refused(words, fix):
            event["ok"] = false
            event["error"] = words
            if let fix { event["fix"] = fix }
        }
        return event
    }

    /// The hello event: the app, the device's model, what it does, the screen, and in front or not.
    static func hello(_ does: [String]) -> [String: Any] {
        let screen = UIScreen.main
        return ["event": "hello", "app": PairingClient.app, "model": String(UIDevice.current.model.prefix(64)),
                "does": does,
                "screen": ["width": max(1, Int(screen.bounds.width)), "height": max(1, Int(screen.bounds.height)),
                           "scale": Double(screen.scale)],
                "foreground": UIApplication.shared.applicationState != .background]
    }

    /// The `state` event: the page button shown and its path, the page over it or none, what the app's viewer
    /// shows over the page or nothing, in front or not, and the mic's mode and the speaker switch when the profile has them.
    nonisolated static func state(button: String, url: String, overlay: String? = nil, view: String? = nil, foreground: Bool,
                                  mic: MicMode?, speakerOn: Bool?) -> [String: Any] {
        var event: [String: Any] = ["event": "state", "button": button, "url": url,
                                    "overlay": overlay.map { $0 as Any } ?? NSNull(),
                                    "view": view.map { $0 as Any } ?? NSNull(), "foreground": foreground]
        if let mic { event["mic"] = mic.rawValue }
        if let speakerOn { event["speaker"] = speakerOn ? "on" : "off" }
        return event
    }
}
