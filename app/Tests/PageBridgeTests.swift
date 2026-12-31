import Network
import WebKit
import XCTest
@testable import Viewer

/// The page bridge: what it says for a profile, and which frames WebKit gives it to. The frames are
/// real ones, of two servers on this machine at two ports, so of two origins. No content rule or
/// navigation rule is set here, so it's the bridge alone that keeps itself from another origin.
///
/// References: docs/DESIGN.md, section 5
@MainActor
final class PageBridgeTests: XCTestCase {
    private func bridge(_ features: String, talkButton: Bool = false) throws -> PageBridge {
        let talk = talkButton ? #", {"id": "assistant", "kind": "talk", "label": "Assistant", "icon": "chat", "target": "assistant"}"# : ""
        let json = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/"}\#(talk)], "features": \#(features)}"#
        return PageBridge(try Profile.decode(Data(json.utf8)))
    }

    private let speaking = #"{"channel": {"path": "/channel"}, "voice": {}, "bridge": {"alias": "ExampleShell"}}"#

    func testItSaysOnlyWhatTheAppGivesForTheProfile() throws {
        let full = try bridge(speaking)
        XCTAssertTrue(full.playsVoice)
        XCTAssertEqual(full.does, ["voice"])
        XCTAssertEqual(full.alias, "ExampleShell")
        for features in ["{}", #"{"voice": {}}"#, #"{"channel": {"path": "/channel"}}"#] {
            let silent = try bridge(features)
            XCTAssertFalse(silent.playsVoice, features)
            XCTAssertEqual(silent.does, [], features)
        }
        let asked = try bridge(#"{"mic": {}, "screenshot": {}, "capture": {"upload": "/photos"}}"#)
        XCTAssertEqual(asked.does, ["mic", "screenshot"], "the app keeps no copy of a photo, so it asks for no end")
    }

    func testThePagesDontHearAMicButtonThatTalksToTheServer() throws {
        let talking = try bridge(#"{"mic": {}, "talk": {"path": "/talk"}}"#, talkButton: true)
        XCTAssertEqual(talking.does, [])
        XCTAssertFalse(talking.script(origin: "https://example.org").contains("onmic"))
        let nobody = try bridge(#"{"mic": {}, "talk": {"path": "/talk"}}"#)
        XCTAssertEqual(nobody.does, ["mic"], "with no talk button, there's nobody to send a turn to")
    }

    func testOnlyTheServersOwnFramesHaveItBeforeTheirScriptsRun() async throws {
        let other = try LoopbackPages(["/framed": .page(Self.tells("other"))])
        let otherOrigin = try await other.start()
        let server = try LoopbackPages([
            "/": .page(Self.tells("main") + """
                <iframe src="/framed"></iframe>
                <iframe src="/boxed" sandbox="allow-scripts"></iframe>
                <iframe src="\(otherOrigin)/framed"></iframe>
                <iframe src="/away"></iframe>
                """),
            "/framed": .page(Self.tells("own")),
            "/boxed": .page(Self.tells("boxed")),
            "/away": .redirect("\(otherOrigin)/framed"),
        ])
        let origin = try await server.start()
        let told = Told()
        let view = try page(told, origin: origin)
        view.load(URLRequest(url: try XCTUnwrap(URL(string: "\(origin)/"))))
        try await until("every frame told", told) { $0.count >= 5 }
        XCTAssertEqual(told.words.sorted(), [
            "boxed: undefined undefined",
            "main: object object",
            "other: undefined undefined",
            "other: undefined undefined",
            "own: object object",
        ])
        server.stop()
        other.stop()
    }

    func testAPageReachedByARedirectOffTheServerHasNone() async throws {
        let other = try LoopbackPages(["/landed": .page(Self.tells("landed"))])
        let otherOrigin = try await other.start()
        let server = try LoopbackPages(["/away": .redirect("\(otherOrigin)/landed"), "/back": .page(Self.tells("back"))])
        let origin = try await server.start()
        let told = Told()
        let view = try page(told, origin: origin)
        view.load(URLRequest(url: try XCTUnwrap(URL(string: "\(origin)/away"))))
        try await until("the page after the redirect told", told) { $0.count >= 1 }
        XCTAssertEqual(told.words, ["landed: undefined undefined"])
        XCTAssertEqual(view.url?.absoluteString, "\(otherOrigin)/landed")

        view.load(URLRequest(url: try XCTUnwrap(URL(string: "\(origin)/back"))))
        try await until("the server's page told", told) { $0.count >= 2 }
        XCTAssertEqual(told.words.last, "back: object object", "the same view, back at the server")
        server.stop()
        other.stop()
    }

    // -- the mic button's states ---------------------------------------------------------------------

    func testEveryFrameOfTheServersThatSetsOnmicHearsEachStateInOrder() async throws {
        let server = try LoopbackPages([
            "/": .page(Self.hears("main") + """
                <iframe src="/framed"></iframe>
                <iframe src="/boxed" sandbox="allow-scripts"></iframe>
                """),
            "/framed": .page(Self.hears("own")),
            "/boxed": .page(Self.asksAnyway("boxed")),
        ])
        let origin = try await server.start()
        let told = Told(), mic = MicStates()
        mic.say("mute")
        mic.say("ptt-up")
        let view = try page(told, origin: origin, mic: mic)
        view.load(URLRequest(url: try XCTUnwrap(URL(string: "\(origin)/"))))
        try await until("both frames told the state now, and the sandboxed one refused", told) { $0.count >= 3 }
        XCTAssertEqual(told.words.sorted(), ["boxed: refused", "main: ptt-up", "own: ptt-up"])
        mic.say("ptt-down")
        mic.say("ptt-down")
        mic.say("ptt-up")
        try await until("the press told", told) { $0.count >= 7 }
        for name in ["main", "own"] {
            XCTAssertEqual(told.words.filter { $0.hasPrefix(name) }, ["ptt-up", "ptt-down", "ptt-up"].map { "\(name): \($0)" })
        }

        _ = try await view.evaluateJavaScript("window.Viewer.onmic = function (s) { webkit.messageHandlers.told.postMessage('again: ' + s); }; 1")
        try await until("a new onmic told the state now", told) { $0.contains("again: ptt-up") }
        _ = try await view.evaluateJavaScript("window.Viewer.onmic = null; 1")
        mic.say("open")
        try await until("the frame told", told) { $0.last == "own: open" }
        XCTAssertFalse(told.words.contains("again: open"), "a page that took its onmic away isn't told")
        mic.end()
        server.stop()
    }

    func testAPageLoadedAgainHearsTheStateNowAndNoneBeforeIt() async throws {
        let server = try LoopbackPages(["/": .page(Self.hears("main"))])
        let origin = try await server.start()
        let told = Told(), mic = MicStates()
        mic.say("open")
        let view = try page(told, origin: origin, mic: mic)
        view.load(URLRequest(url: try XCTUnwrap(URL(string: "\(origin)/"))))
        try await until("the page told", told) { $0.count >= 1 }
        mic.say("open-muted")
        try await until("the change told", told) { $0.count >= 2 }
        view.reload()
        try await until("the page told again", told) { $0.count >= 3 }
        mic.say("open")
        try await until("the next change told", told) { $0.count >= 4 }
        XCTAssertEqual(told.words, ["main: open", "main: open-muted", "main: open-muted", "main: open"])
        mic.end()
        server.stop()
    }

    func testAProfileWithNoMicGivesNoOnmic() throws {
        XCTAssertFalse(try bridge(speaking).script(origin: "https://example.org").contains("onmic"))
        XCTAssertTrue(try bridge(#"{"mic": {}}"#).script(origin: "https://example.org").contains("onmic"))
    }

    func testAnotherOriginIsNotAnswered() {
        XCTAssertTrue(BridgeAnswers.same("https://example.org:8443", scheme: "https", host: "example.org", port: 8443))
        XCTAssertTrue(BridgeAnswers.same("https://example.org", scheme: "https", host: "example.org", port: 0))
        XCTAssertTrue(BridgeAnswers.same("https://[fd00::1]:8443", scheme: "https", host: "fd00::1", port: 8443))
        XCTAssertFalse(BridgeAnswers.same("https://example.org:8443", scheme: "https", host: "example.org", port: 0))
        XCTAssertFalse(BridgeAnswers.same("https://example.org", scheme: "http", host: "example.org", port: 0))
        XCTAssertFalse(BridgeAnswers.same("https://example.org", scheme: "https", host: "other.example", port: 0))
        XCTAssertFalse(BridgeAnswers.same("https://example.org", scheme: "", host: "", port: 0))
    }

    func testAPageThatAsksLateIsGivenTheStatesItMissed() async {
        let mic = MicStates()
        for n in 1...20 { mic.say("state \(n)") }
        let first = await mic.next(after: nil)
        XCTAssertEqual(first?["seen"] as? Int, 20)
        XCTAssertEqual(first?["states"] as? [String], ["state 20"])
        let missed = await mic.next(after: 18)
        XCTAssertEqual(missed?["states"] as? [String], ["state 19", "state 20"])
        let long = await mic.next(after: 1)
        XCTAssertEqual((long?["states"] as? [String])?.count, MicStates.most)
        mic.end()
        let over = await mic.next(after: 20)
        XCTAssertNil(over)
    }

    // -- the pieces ----------------------------------------------------------------------------------

    /// A page's own first script, which tells the test whether its frame has the bridge.
    private static func tells(_ name: String) -> String {
        "<!DOCTYPE html><script>webkit.messageHandlers.told.postMessage("
            + "'\(name): ' + typeof window.Viewer + ' ' + typeof window.ExampleShell)</script>"
    }

    /// A page that tells the test each state its `onmic` is called with.
    private static func hears(_ name: String) -> String {
        "<!DOCTYPE html><script>window.Viewer.onmic = function (s) {"
            + " webkit.messageHandlers.told.postMessage('\(name): ' + s); };</script>"
    }

    /// A page that asks the app for the mic's states past the bridge, and tells whether it was answered.
    private static func asksAnyway(_ name: String) -> String {
        "<!DOCTYPE html><script>webkit.messageHandlers.\(PageBridge.micMessages).postMessage(null).then("
            + "function () { webkit.messageHandlers.told.postMessage('\(name): answered'); },"
            + "function () { webkit.messageHandlers.told.postMessage('\(name): refused'); });</script>"
    }

    /// A web view with the bridge for `origin` and nothing else of the app's; with `mic`, a profile's
    /// that has the mic.
    private func page(_ told: Told, origin: String, mic: MicStates? = nil) throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(told, name: "told")
        try bridge(mic == nil ? speaking : #"{"mic": {}}"#)
            .give(to: configuration.userContentController, origin: origin, mic: mic ?? MicStates()) { _, _ in
                .failure(.words("No picture here.", fix: nil))
            }
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 600), configuration: configuration)
    }

    private func until(_ what: String, _ told: Told, _ done: ([String]) -> Bool) async throws {
        // A simulator that has just started can take most of a minute over its first page.
        let end = Date().addingTimeInterval(60)
        while Date() < end {
            if done(told.words) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("\(what), not within 60 s: \(told.words)")
    }
}

/// What the pages told the test, in the order they did.
private final class Told: NSObject, WKScriptMessageHandler {
    private(set) var words: [String] = []

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        words.append(message.body as? String ?? "not text")
    }
}

/// A web server on this machine for a test: a page or a redirect by its path, over plain http.
private final class LoopbackPages: @unchecked Sendable {
    enum Answer {
        case page(String)
        case redirect(String)
    }

    private let answers: [String: Answer]
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-pages")

    init(_ answers: [String: Answer]) throws {
        self.answers = answers
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Start listening; the server's origin.
    func start() async throws -> String {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            read(connection, Data())
        }
        listener.start(queue: queue)
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if case .ready = listener.state, let port = listener.port { return "http://127.0.0.1:\(port.rawValue)" }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw ViewerError.words("The test's web server didn't start: \(listener.state).", fix: nil)
    }

    func stop() {
        listener.cancel()
    }

    private func read(_ connection: NWConnection, _ held: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, ended, error in
            let request = held + (data ?? Data())
            if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                answer(connection, String(decoding: request, as: UTF8.self))
            } else if ended || error != nil {
                connection.cancel()
            } else {
                read(connection, request)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ request: String) {
        let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let head: String
        var body = ""
        switch answers[path] {
        case let .page(html):
            head = "200 OK\r\nContent-Type: text/html; charset=utf-8"
            body = html
        case let .redirect(url):
            head = "302 Found\r\nLocation: \(url)"
        case nil:
            head = "404 Not Found"
        }
        let whole = "HTTP/1.1 \(head)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(whole.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
