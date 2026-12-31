import Foundation
import WebKit

/// The page bridge: the object `window.Viewer`, which tells the server's pages what this app gives
/// them. It's also given under the profile's `bridge.alias`, when there's one.
///
/// WebKit runs the script at the start of every frame's document, before the page's own scripts, and
/// tells the app nothing of whose frame it is. So the script asks the frame for its origin, and gives
/// the object only at the paired server's. A sandboxed frame has no origin, so it isn't given one.
///
/// A page can't change `bridge`, `does` or `playsVoice`. `does` names only what this app gives now, and
/// a member it doesn't give isn't there.
///
/// A page that sets `onmic` is told the mic button's state then, and at each change after. It asks the
/// app for the next state and the app answers when there's one, so an answer reaches the document that
/// asked, and no other. Where the button's sound goes to the server's talk path, there's no `onmic`.
///
/// References: docs/DESIGN.md, section 5
struct PageBridge: Equatable {
    static let version = 1
    /// The name the script asks the app for the mic's states under.
    static let micMessages = "viewerMic"
    /// The name the script asks the app for a picture under.
    static let pictureMessages = "viewerPicture"

    /// Whether the app plays the server's lines itself. The speaker switch doesn't change it: a line
    /// the person silenced in the app isn't for the page to play.
    let playsVoice: Bool
    let does: [String]
    let alias: String?

    private var givesMic: Bool { does.contains("mic") }
    private var givesPictures: Bool { does.contains("screenshot") }

    init(_ profile: Profile) {
        let features = profile.features
        playsVoice = features.playsVoice
        let hearsMic = profile.micTarget == nil && !MicMode.offered(profile).isEmpty
        does = [("mic", hearsMic), ("screenshot", features.screenshot != nil),
                ("voice", playsVoice)].filter { $0.1 }.map { $0.0 }
        alias = features.bridge?.alias
    }

    /// Give the object to every frame of `origin` that a web view with this controller shows. `picture`
    /// answers a page's `screenshot()`: a PNG data URL, nil when there's none, or why not. It's asked
    /// with true for the grab taken as the report page opened, and the web view that asks.
    @MainActor
    func give(to controller: WKUserContentController, origin: String, mic: MicStates,
              picture: @escaping @MainActor (Bool, WKWebView?) async -> Result<String?, ViewerError>) {
        if givesMic {
            controller.addScriptMessageHandler(BridgeAnswers(origin: origin) { message in
                guard let news = await mic.next(after: message.body as? Int) else {
                    return (nil, "This pairing's pages are closed.")
                }
                return (news, nil)
            }, contentWorld: .page, name: PageBridge.micMessages)
        }
        if givesPictures {
            controller.addScriptMessageHandler(BridgeAnswers(origin: origin) { message in
                switch await picture(message.body as? String == "report", message.webView) {
                case let .success(url): return (url, nil)
                case let .failure(e): return (nil, e.words)
                }
            }, contentWorld: .page, name: PageBridge.pictureMessages)
        }
        controller.addUserScript(WKUserScript(source: script(origin: origin), injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
    }

    /// The script that gives the object to a frame of `origin`, and does nothing in any other.
    func script(origin: String) -> String {
        """
        (function () {
          'use strict';
          if (window.origin !== new URL(\(Self.literal(origin))).origin) return;
          if (Object.prototype.hasOwnProperty.call(window, 'Viewer')) return;
          var viewer = {};
          Object.defineProperties(viewer, {
            bridge: {value: \(Self.version), enumerable: true},
            does: {value: Object.freeze(\(Self.literal(does))), enumerable: true},
            playsVoice: {value: \(playsVoice), enumerable: true}
          });
          \(givesMic ? Self.micScript : "")
          \(givesPictures ? Self.pictureScript : "")
          \(Self.literal(names)).forEach(function (name) {
            Object.defineProperty(window, name, {value: viewer, enumerable: true});
          });
        })();
        """
    }

    /// `onmic`. `seen` is the number of the last state the app gave this document, and `state` is that
    /// state. A page brought back from WebKit's page cache asks afresh, since its last asking may have
    /// been lost while it was away.
    private static let micScript = """
        var app = window.webkit.messageHandlers.\(micMessages);
          var onmic = null, state = null, seen = null, asking = 0, waiting = false;
          function tell() {
            if (!onmic || state === null) return;
            try { onmic.call(viewer, state); } catch (e) { console.error('Viewer.onmic threw', e); }
          }
          function ask() {
            var mine = ++asking;
            waiting = true;
            app.postMessage(seen).then(function (news) {
              if (mine !== asking) return;
              waiting = false;
              seen = news.seen;
              ask();
              news.states.forEach(function (s) { state = s; tell(); });
            }, function () {
              if (mine === asking) waiting = false;
            });
          }
          Object.defineProperty(viewer, 'onmic', {
            enumerable: true,
            get: function () { return onmic; },
            set: function (f) {
              onmic = typeof f === 'function' ? f : null;
              if (!onmic) return;
              if (state !== null) Promise.resolve().then(tell);
              if (!waiting) ask();
            }
          });
          window.addEventListener('pageshow', function (e) {
            if (!e.persisted || asking === 0) return;
            seen = null;
            ask();
          });
        """

    /// `screenshot()`. No picture is null to the page.
    private static let pictureScript = """
        var pictures = window.webkit.messageHandlers.\(pictureMessages);
          Object.defineProperty(viewer, 'screenshot', {
            enumerable: true,
            value: function (options) {
              return pictures.postMessage(options && options.at === 'report' ? 'report' : 'now').then(function (url) {
                return typeof url === 'string' ? url : null;
              });
            }
          });
        """

    private var names: [String] {
        guard let alias, alias != "Viewer" else { return ["Viewer"] }
        return ["Viewer", alias]
    }

    /// A string, or a list of them, as JavaScript writes it.
    private static func literal<T: Encodable>(_ value: T) -> String {
        // Text always encodes.
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }
}

/// The mic button's states as one web view hears them, for its documents that ask: each is numbered, and
/// a document is given those after the last it saw, in order, or waits for the next.
@MainActor
final class MicStates {
    /// How many states are kept for a page that asks late. An older one no longer matters to it.
    static let most = 16

    private var said: [(number: Int, state: String)] = []
    private var waiting: [(after: Int?, go: CheckedContinuation<[String: Any]?, Never>)] = []
    private var ended = false

    var latest: String? { said.last?.state }
    var states: [String] { said.map(\.state) }

    /// The mic button is in this state now. The same one again isn't news.
    func say(_ state: String) {
        guard !ended, state != latest else { return }
        said.append(((said.last?.number ?? 0) + 1, state))
        if said.count > MicStates.most { said.removeFirst() }
        let asked = waiting
        waiting = []
        for one in asked { one.go.resume(returning: news(after: one.after)) }
    }

    /// The states after the one numbered `after`, or with none seen yet, the latest alone. Waits until
    /// there's one. Nil once no more will come.
    func next(after: Int?) async -> [String: Any]? {
        if ended { return nil }
        if let now = news(after: after) { return now }
        return await withCheckedContinuation { waiting.append((after, $0)) }
    }

    /// No more states come, and nobody waits for one.
    func end() {
        ended = true
        let asked = waiting
        waiting = []
        for one in asked { one.go.resume(returning: nil) }
    }

    private func news(after: Int?) -> [String: Any]? {
        guard let last = said.last else { return nil }
        guard let after else { return ["seen": last.number, "states": [last.state]] }
        let new = said.filter { $0.number > after }
        return new.isEmpty ? nil : ["seen": last.number, "states": new.map(\.state)]
    }
}

/// Answers the bridge's script in the server's own frames, and refuses any other's.
@MainActor
final class BridgeAnswers: NSObject, WKScriptMessageHandlerWithReply {
    /// What to answer a message with: a value for the page, or why there's none.
    typealias Answer = @MainActor (WKScriptMessage) async -> (Any?, String?)

    private let origin: String
    private let answer: Answer

    init(origin: String, answer: @escaping Answer) {
        self.origin = origin
        self.answer = answer
    }

    func userContentController(_ controller: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let asker = message.frameInfo.securityOrigin
        guard BridgeAnswers.same(origin, scheme: asker.protocol, host: asker.host, port: asker.port) else {
            return (nil, "This page isn't the paired server's.")
        }
        return await answer(message)
    }

    /// Whether WebKit's origin of a frame is this one. WebKit gives a scheme's own port as 0.
    nonisolated static func same(_ origin: String, scheme: String, host: String, port: Int) -> Bool {
        guard let mine = URLComponents(string: origin), let myScheme = mine.scheme, let myHost = mine.host else { return false }
        func bare(_ host: String) -> String { host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased() }
        func whole(_ port: Int?) -> Int { port == nil || port == 0 ? (myScheme == "https" ? 443 : 80) : port! }
        return !host.isEmpty && scheme == myScheme && bare(host) == bare(myHost) && whole(port) == whole(mine.port)
    }
}
