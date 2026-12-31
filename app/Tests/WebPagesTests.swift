import SwiftUI
import WebKit
import XCTest
@testable import Viewer

/// The pages in WebKit: a page loads only through the pinned key, each pairing's cookies stay in its
/// own web data store, forgetting a pairing removes its store, and the app says why when a pairing
/// can't open. The pages load from the example servers the check starts (EXAMPLE_SERVERS), paired
/// with the code each one's pairing page shows.
///
/// References: docs/DESIGN.md, sections 1 and 2
@MainActor
final class WebPagesTests: XCTestCase {
    /// Defaults of this test's own, removed when it ends.
    private func freshDefaults() -> UserDefaults {
        let suite = "viewer-pages-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    private let page = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}]}"#
    private let withCookie = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}], "features": {"device_cookie": {"name": "example_device", "paths": ["/home"]}}}"#

    private func pairing(_ address: ServerAddress, pin: String, profile: String) -> Pairing {
        Pairing(id: UUID(), address: address, pin: pin, deviceId: "d", deviceName: "Example iPad",
                profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date())
    }

    private func host(_ pairing: Pairing, token: String? = nil) throws -> PageHost {
        PageHost(pairing: pairing, profile: try XCTUnwrap(pairing.profile), token: token, stopped: StoppedLog())
    }

    /// Wait, at most `seconds`, until `done` holds.
    private func until(_ what: String, seconds: Double = 20, _ done: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await done() { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTFail("\(what), not within \(seconds) s")
    }

    /// The example server whose pages are loaded: its address and its key's pin.
    private func exampleServer() throws -> (ServerAddress, String) {
        let s = try ExampleServer.numbered(1)
        return (s.address, s.pin)
    }

    /// A real pairing with example server 1, by the code its pairing page shows: the pairing, with the
    /// server's own profile, and its token.
    private func pairedWithExample() async throws -> (Pairing, String) {
        let s = try ExampleServer.numbered(1)
        let (status, data) = try await PairingClient().request(s.address, pin: s.pin, path: "/")
        XCTAssertEqual(status, 200)
        let page = String(decoding: data, as: UTF8.self)
        let shown = try XCTUnwrap(page.range(of: #"class="typed code">[0-9]{3} [0-9]{3}<"#, options: .regularExpression),
                                  "the pairing page shows a code")
        return try await PairingClient().pair(s.address, code: String(page[shown].filter(\.isNumber)),
                                              deviceName: "Example iPad")
    }

    private func listed(_ storeId: UUID, _ defaults: UserDefaults) -> Bool {
        (defaults.stringArray(forKey: AppModel.storesToRemoveKey) ?? []).contains(storeId.uuidString)
    }

    private func cookies(_ storeId: UUID) async -> [HTTPCookie] {
        await WKWebsiteDataStore(forIdentifier: storeId).httpCookieStore.allCookies()
    }

    // -- the pinned key ------------------------------------------------------------------------------

    func testAPageLoadsThroughThePinnedKey() async throws {
        let (paired, token) = try await pairedWithExample()
        let pages = try host(paired, token: token)
        await pages.prepared()
        try await until("the Home page loaded") { pages.loaded.contains("home") }
        XCTAssertTrue(pages.loaded.contains("home"),
                      "ready \(pages.ready), opened \(pages.opened), said \(pages.words?.words ?? "nothing")")
        XCTAssertNil(pages.words?.words)
        let title = try await XCTUnwrap(pages.view("home")).evaluateJavaScript("document.title") as? String
        XCTAssertEqual(title, "Example Server - Example Server", "the Home page itself, given for the device's cookie")
        pages.close()
    }

    func testAPageFromAnotherKeyIsRefusedAndSaid() async throws {
        let (address, _) = try exampleServer()
        let pages = try host(pairing(address, pin: String(repeating: "0", count: 64), profile: page))
        await pages.prepared()
        try await until("the other key said") { pages.words?.words.contains("another key") == true }
        XCTAssertFalse(pages.loaded.contains("main"))
        pages.close()
    }

    // -- the content rules ---------------------------------------------------------------------------

    func testRulesWebKitRefusesOpenNoPageAndAreSaid() async throws {
        let odd = pairing(ServerAddress(host: "ex\u{E4}mple.org", port: 8443), pin: "x", profile: page)
        let pages = try host(odd)
        await pages.prepared()
        XCTAssertFalse(pages.ready)
        XCTAssertTrue(pages.opened.isEmpty)
        XCTAssertNotNil(pages.words?.words.range(of: "can't be shown"), pages.words?.words ?? "nothing said")
    }

    // -- the page bridge ------------------------------------------------------------------------------

    func testTheServersPageHasTheBridgeAndIsStoppedFromGoingToAnotherServer() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["bridge"] = ["alias": "ExampleShell"]
            features["mic"] = ["modes": ["mute", "ptt", "open"]]
            features["talk"] = nil
            object["buttons"] = (object["buttons"] as? [[String: Any]])?.filter { $0["kind"] as? String != "talk" }
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        try await until("Home loaded") { pages.loaded.contains("home") }
        let home = try XCTUnwrap(pages.view("home"))
        let said = try await home.evaluateJavaScript("document.getElementById('in-app').textContent") as? String
        XCTAssertEqual(said, "Shown in the app (bridge version 1).", "the page's own script had it")
        let given = try await home.evaluateJavaScript("""
            window.Viewer.playsVoice = false;
            JSON.stringify([Viewer.bridge, Viewer.does, Viewer.playsVoice, window.ExampleShell === window.Viewer])
            """) as? String
        XCTAssertEqual(given, #"[1,["mic","voice"],true,true]"#)
        _ = try await home.evaluateJavaScript("Viewer.onmic = function (s) { window.heard = s; }; true")
        pages.mic = MicButton(mode: .open)
        try await until("the page told the mic's state") {
            (try? await home.evaluateJavaScript("window.heard || ''")) as? String == "open"
        }
        pages.show("pictures")
        XCTAssertEqual(pages.micHeard("pictures"), "open", "the page shown hears the mic")
        try await until("the covered page told the mic isn't live") {
            (try? await home.evaluateJavaScript("window.heard || ''")) as? String == "open-muted"
        }
        pages.mic = MicButton(mode: .ptt, held: true)
        XCTAssertEqual(pages.micHeard("pictures"), "ptt-down")
        XCTAssertEqual(pages.micHeard("home"), "ptt-up")
        pages.show("home")
        XCTAssertEqual(pages.micHeard("home"), "ptt-down")
        XCTAssertEqual(pages.micHeard("pictures"), "ptt-up")

        let other = try ExampleServer.numbered(2).address
        _ = try await home.evaluateJavaScript("window.location.href = '\(other.origin)/'; 1")
        try await until("the other server stopped") { !pages.stopped.entries.isEmpty }
        XCTAssertEqual(pages.stopped.entries.first?.url, "\(other.origin)/")
        XCTAssertEqual(home.url?.path, "/home")
        pages.close()
    }

    // -- the web data stores -------------------------------------------------------------------------

    func testEachPairingsCookieStaysInItsOwnStoreAndForgettingRemovesIt() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let a = try store.add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: String(repeating: "a", count: 64),
                                      profile: withCookie), token: "EXAMPLE-token-a").pairing
        let b = try store.add(pairing(ServerAddress(host: "127.0.0.2", port: 9), pin: String(repeating: "b", count: 64),
                                      profile: withCookie), token: "EXAMPLE-token-b").pairing
        model.open(a.id)
        await model.openHost?.prepared()
        let mine = await cookies(a.storeId).first { $0.name == "example_device" }
        XCTAssertEqual(mine?.value, "EXAMPLE-token-a")
        XCTAssertEqual(mine?.isHTTPOnly, true)
        XCTAssertEqual(mine?.isSecure, true)
        let theirs = await cookies(b.storeId)
        XCTAssertNil(theirs.first { $0.value == "EXAMPLE-token-a" }, "another pairing's store holds this one's cookie")

        let before = await AppModel.dataStoreIds()
        XCTAssertTrue(before.contains(a.storeId))
        model.forget(a.id)
        XCTAssertNotEqual(model.openHost?.pairing.id, a.id)
        try await until("the forgotten pairing's store removed", seconds: 30) {
            !(await AppModel.dataStoreIds().contains(a.storeId))
        }
        try await until("the forgotten store taken off the list to remove") {
            !(defaults.stringArray(forKey: AppModel.storesToRemoveKey) ?? []).contains(a.storeId.uuidString)
        }
        model.forget(b.id)
        await model.settled()
    }

    // -- opening a pairing ---------------------------------------------------------------------------

    func testANewProfileGivesANewHostThatIsPrepared() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let a = try store.add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: "a", profile: page), token: "EXAMPLE-a").pairing
        model.open(a.id)
        do {
            let first = try XCTUnwrap(model.openHost)
            await first.prepared()
            XCTAssertTrue(first.ready)
            store.update(a.id, profileJSON: Data(withCookie.utf8))
            model.open(a.id)
            let second = try XCTUnwrap(model.openHost)
            XCTAssertFalse(first === second)
            XCTAssertFalse(first.ready, "the old host's pages are taken down")
            await second.prepared()
            XCTAssertTrue(second.ready)
            XCTAssertEqual(second.opened, ["main"])
        }
        model.forget(a.id)
        await model.settled()
    }

    func testAnUnreadableProfileIsSaidOnceBesideThePairing() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let broken = try store.add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: "x", profile: "{ not json"),
                                   token: "EXAMPLE-x").pairing
        model.open(broken.id)
        XCTAssertNil(model.openHost)
        XCTAssertNil(store.current)
        XCTAssertNil(model.words, "no alert that comes back")
        XCTAssertNotNil(model.problems[broken.id]?.words.range(of: "can't be read"))
        model.forget(broken.id)
        XCTAssertTrue(store.pairings.isEmpty)
        await model.settled()
    }

    func testAPairingWithNoTokenSaysSoWithPairAgain() throws {
        let secrets = MemoryStore()
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let lost = try store.add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: "x", profile: page),
                                 token: "EXAMPLE-x").pairing
        secrets.remove(lost.id.uuidString)
        model.open(lost.id)
        XCTAssertNil(model.openHost)
        XCTAssertNotNil(model.problems[lost.id]?.words.range(of: "token"))
        XCTAssertNotNil(model.problems[lost.id]?.fix?.range(of: "Pair again"))
    }

    // -- asking the server at each open --------------------------------------------------------------

    func testAServerThatNoLongerKnowsTheDeviceClosesItWithPairAgain() async throws {
        let s = try ExampleServer.numbered(1)
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults)
        let gone = try store.add(pairing(s.address, pin: s.pin, profile: page), token: "EXAMPLE-a-token-it-never-gave").pairing
        model.open(gone.id)
        try await until("the server's refusal said beside the pairing") { model.problems[gone.id] != nil }
        XCTAssertNil(model.openHost)
        XCTAssertNil(store.current)
        XCTAssertNotNil(model.problems[gone.id]?.words.range(of: "no longer knows this device"))
        XCTAssertNotNil(model.problems[gone.id]?.fix?.range(of: "Pair again"))
        model.forget(gone.id)
        await model.settled()
    }

    func testPairingAgainWithAnotherKeyReplacesTheOldOneAndANewerProfileIsTaken() async throws {
        let s = try ExampleServer.numbered(3)
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults)
        let old = try store.add(pairing(s.address, pin: String(repeating: "0", count: 64), profile: page),
                                token: "EXAMPLE-old").pairing

        model.pairingSheet = true
        let said = await model.pair(typed: s.address.shown, code: s.code)
        XCTAssertNil(said?.words)
        XCTAssertFalse(model.pairingSheet)
        XCTAssertNil(model.words, "no alert while the pairing sheet goes away")
        model.pairingSheetGone()
        XCTAssertEqual(store.pairings.count, 1, "the old key's pairing is replaced, not kept beside")
        let kept = try XCTUnwrap(store.pairings.first)
        XCTAssertNotEqual(kept.id, old.id)
        XCTAssertNotEqual(kept.storeId, old.storeId)
        XCTAssertEqual(kept.pin, s.pin)
        XCTAssertNotNil(model.words?.words.range(of: "another key than when Example was paired with it, "
                                                     + "so Example Server took that pairing's place"),
                        model.words?.words ?? "nothing said")
        XCTAssertNil(store.token(for: old.id))
        model.words = nil

        // The saved profile is older than the server's: opening asks, keeps the newer one, and makes
        // its pages again.
        store.update(kept.id, profileJSON: Data(page.utf8))
        model.open(kept.id)
        try await until("the server's newer profile taken") { model.openHost?.profile.name == "Example Server" }
        XCTAssertEqual(store.pairing(kept.id)?.profile?.name, "Example Server")
        do {
            let host = try XCTUnwrap(model.openHost)
            await host.prepared()
            XCTAssertTrue(host.ready)
            XCTAssertFalse(host.opened.isEmpty)
        }
        model.forget(kept.id)
        await model.settled()
    }

    // -- a newer profile ------------------------------------------------------------------------------

    /// The profile JSON of `pairing`, with `change` made to it.
    private func changed(_ pairing: Pairing, _ change: (inout [String: Any], inout [[String: Any]]) -> Void) throws -> Data {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: pairing.profileJSON) as? [String: Any])
        var buttons = try XCTUnwrap(object["buttons"] as? [[String: Any]])
        change(&object, &buttons)
        object["buttons"] = buttons
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testANewerProfileRebuildsTheBarAndLoadsAgainOnlyThePagesThatChanged() async throws {
        let (paired, token) = try await pairedWithExample()
        let pages = try host(paired, token: token)
        await pages.prepared()
        pages.show("pictures")
        pages.show("about")
        pages.show("home")
        try await until("the three pages loaded") { ["home", "pictures", "about"].allSatisfy { pages.loaded.contains($0) } }
        let home = try XCTUnwrap(pages.view("home"))
        let pictures = try XCTUnwrap(pages.view("pictures"))
        let json = try changed(paired) { object, buttons in
            object["revision"] = "newer"
            buttons = buttons.filter { $0["id"] as? String != "about" }
            for i in buttons.indices where buttons[i]["id"] as? String == "pictures" { buttons[i]["revision"] = "changed" }
        }
        var held = paired
        held.profileJSON = json
        XCTAssertTrue(pages.take(try Profile.decode(json), from: held))
        XCTAssertEqual(pages.profile.pages.map(\.id), ["home", "pictures"], "the bar is the new profile's")
        XCTAssertNil(pages.view("about"), "a page whose button went is taken down")
        XCTAssertFalse(pages.opened.contains("about"))
        XCTAssertTrue(pages.view("home") === home, "a page that didn't change is kept")
        XCTAssertTrue(pages.loaded.contains("home"), "and isn't loaded again")
        XCTAssertTrue(pages.view("pictures") === pictures, "a page that changed keeps its view")
        XCTAssertFalse(pages.loaded.contains("pictures"), "and loads again")
        try await until("Pictures loaded again") { pages.loaded.contains("pictures") }
        XCTAssertEqual(pages.shown, "home")

        let otherFeatures = try changed(held) { object, _ in object["features"] = [String: Any]() }
        XCTAssertFalse(pages.take(try Profile.decode(otherFeatures), from: held), "other features need the pages made again")
        pages.close()
    }

    func testTheChannelShowsAPageTakesItToAPathAndLoadsItAgainWhereItIs() async throws {
        let (paired, token) = try await pairedWithExample()
        let pages = try host(paired, token: token)
        await pages.prepared()
        try await until("Home loaded") { pages.loaded.contains("home") }

        XCTAssertEqual(try pages.show("pictures", path: nil).get(), "/pictures", "a page shown at its button's path")
        XCTAssertEqual(pages.shown, "pictures")
        try await until("Pictures loaded") { pages.loaded.contains("pictures") }
        let home = try XCTUnwrap(pages.view("home"))
        XCTAssertTrue(pages.show(Picture(image: UIImage(), title: nil), turn: pages.pictureAsked()))
        XCTAssertEqual(try pages.show("home", path: "/about").get(), "/about", "a page taken to a path")
        XCTAssertEqual(pages.shown, "home")
        XCTAssertTrue(pages.view("home") === home, "in its own view")
        XCTAssertNotNil(pages.viewing, "beneath a picture, which the server's show leaves open")
        pages.closePicture()
        try await until("Home went to /about") { home.url?.path == "/about" && pages.loaded.contains("home") }

        let refused: [(String, String?)] = [("nowhere", nil), ("pictures", "//other.example/"),
                                            ("pictures", "https://other.example/")]
        for (button, path) in refused {
            guard case .failure = pages.show(button, path: path) else { return XCTFail("\(button) \(path ?? "") is shown") }
        }
        XCTAssertEqual(pages.shown, "home", "a refused show changes nothing")

        XCTAssertNil(pages.loadAgain("pictures"))
        XCTAssertFalse(pages.loaded.contains("pictures"), "a page loads again")
        XCTAssertTrue(pages.loaded.contains("home"), "and only that one")
        try await until("Pictures loaded again") { pages.loaded.contains("pictures") }
        XCTAssertNil(pages.loadAgain(nil))
        XCTAssertFalse(pages.loaded.contains("home") || pages.loaded.contains("pictures"), "every page loads again")
        try await until("every page loaded again") { pages.loaded.contains("home") && pages.loaded.contains("pictures") }
        XCTAssertEqual(home.url?.path, "/about", "where it was")
        XCTAssertNotNil(pages.loadAgain("nowhere"))
        pages.close()
    }

    func testAScreenshotIsTheShownPageAloneWithItsButtonAndPath() async throws {
        let (paired, token) = try await pairedWithExample()
        let pages = try host(paired, token: token)
        await pages.prepared()
        let doer = AppModel.screenshotDoer(host: { pages }, inFront: { true }, covered: { false })
        let home = try XCTUnwrap(pages.view("home"))
        let unseen = await doer(ChannelCommand(seq: 1, id: "c1", cmd: "screenshot", args: [:]))
        guard case .refused("No page is shown yet.", _) = unseen else { return XCTFail("a page with no size is pictured") }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        home.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.rootViewController?.view.addSubview(home)
        // Home's own load, ending late, would read as /about's.
        try await until("Home loaded") { pages.loaded.contains("home") }
        _ = try pages.show("home", path: "/about").get()
        try await until("Home went to /about") { home.url?.path == "/about" && pages.loaded.contains("home") }
        _ = try await home.evaluateJavaScript(
            "document.documentElement.style.background = '#ff0000'; document.body.style.display = 'none'; true")

        let taken = await doer(ChannelCommand(seq: 2, id: "c2", cmd: "screenshot", args: ["max_px": 400]))
        guard case let .done(given) = taken, let data = given else { return XCTFail("no picture: \(taken)") }
        XCTAssertEqual(data["button"] as? String, "home")
        XCTAssertEqual(data["url"] as? String, "/about", "where the page is, not its button's path")
        XCTAssertEqual([data["width"] as? Int, data["height"] as? Int], [400, 300], "the page's own shape")
        let jpeg = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(data["image"] as? String)))
        let picture = try XCTUnwrap(UIImage(data: jpeg)?.cgImage)
        XCTAssertEqual([picture.width, picture.height], [400, 300])
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: -200, y: -150, width: 400, height: 300))
        XCTAssertGreaterThan(pixel[0], 200, "the page as it's drawn: \(pixel)")
        XCTAssertLessThan(pixel[1], 60, "the page as it's drawn: \(pixel)")
        window.isHidden = true
        pages.close()
    }

    func testAPageIsGivenTheScreenAndTheOneBeforeItsReportPageOpened() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about"]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let home = try XCTUnwrap(pages.view("home"))
        home.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.rootViewController?.view.addSubview(home)
        try await until("Home loaded") { pages.loaded.contains("home") }

        let now = try await picture(home, "Viewer.screenshot()")
        XCTAssertEqual(now?.cgImage?.width, Int(800 * window.screen.scale), "the page's own size, in pixels")
        let none = try await picture(home, "Viewer.screenshot({at: 'report'})")
        XCTAssertNil(none, "no report page has opened")

        _ = try await home.evaluateJavaScript(
            "document.documentElement.style.background = '#ff0000'; document.body.style.display = 'none'; true")
        _ = try pages.show("home", path: "/about").get()
        try await until("the report page loaded") { home.url?.path == "/about" && pages.loaded.contains("home") }
        let before = try await picture(home, "Viewer.screenshot({at: 'report'})")
        let pixel = try middle(try XCTUnwrap(before))
        XCTAssertGreaterThan(pixel[0], 200, "the page as it was before: \(pixel)")
        XCTAssertLessThan(pixel[1], 60, "the page as it was before: \(pixel)")
        let again = try await picture(home, "Viewer.screenshot({at: 'report'})")
        XCTAssertNil(again, "it's given once")
        window.isHidden = true
        pages.close()
    }

    func testTheReportsPictureIsOfThePageThatWasOnTheScreen() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about"]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        func onScreen(_ id: String) async throws -> WKWebView {
            let view = try XCTUnwrap(pages.view(id))
            view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            window.rootViewController?.view.addSubview(view)
            try await until("\(id) loaded") { pages.loaded.contains(id) }
            return view
        }
        func paint(_ view: WKWebView, _ colour: String) async throws {
            _ = try await view.evaluateJavaScript(
                "document.documentElement.style.background = '\(colour)'; document.body.style.display = 'none'; true")
        }
        func reported(_ view: WKWebView) async throws -> [UInt8] {
            let picture = try await picture(view, "Viewer.screenshot({at: 'report'})")
            return try middle(try XCTUnwrap(picture))
        }
        let home = try await onScreen("home")
        try await paint(home, "#ff0000")

        pages.show("about")
        let about = try await onScreen("about")
        var pixel = try await reported(about)
        XCTAssertGreaterThan(pixel[0], 200, "Home, as the report page opened: \(pixel)")
        XCTAssertLessThan(pixel[2], 60, "Home, as the report page opened: \(pixel)")

        pages.show("home")
        try await paint(home, "#0000ff")
        pages.show("about")
        pixel = try await reported(about)
        XCTAssertLessThan(pixel[0], 60, "Home, as the open report page was shown again: \(pixel)")
        XCTAssertGreaterThan(pixel[2], 200, "Home, as the open report page was shown again: \(pixel)")

        pages.show("pictures")
        let beneath = try await onScreen("pictures")
        try await paint(beneath, "#ff0000")
        pages.show("home")
        _ = try await beneath.evaluateJavaScript("window.location.href = '/about'; 1")
        try await until("the page beneath at the report page") {
            (try? await beneath.evaluateJavaScript("location.pathname + document.readyState")) as? String == "/aboutcomplete"
        }
        pixel = try await reported(beneath)
        XCTAssertLessThan(pixel[0], 60, "the page on the screen, not the one beneath: \(pixel)")
        XCTAssertGreaterThan(pixel[2], 200, "the page on the screen, not the one beneath: \(pixel)")

        pages.show("home")
        _ = try pages.show("pictures", path: "/pictures").get()
        try await until("Pictures loaded again") { beneath.url?.path == "/pictures" && pages.loaded.contains("pictures") }
        try await paint(beneath, "#ff0000")
        pages.show("home")
        _ = try pages.show("pictures", path: "/about").get()
        try await until("the report page loaded") { beneath.url?.path == "/about" && pages.loaded.contains("pictures") }
        pixel = try await reported(beneath)
        XCTAssertLessThan(pixel[0], 60, "the page that was on the screen, not the kept one: \(pixel)")
        XCTAssertGreaterThan(pixel[2], 200, "the page that was on the screen, not the kept one: \(pixel)")
        window.isHidden = true
        pages.close()
    }

    func testAReportPagesPictureIsTakenAgainAfterItsLoadWasStoppedAndNeverOfAPageNotLoadedYet() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about"]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        func place(_ id: String) throws -> WKWebView {
            let view = try XCTUnwrap(pages.view(id))
            view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            window.rootViewController?.view.addSubview(view)
            return view
        }
        let home = try place("home")
        try await until("Home loaded") { pages.loaded.contains("home") }
        func paint(_ colour: String) async throws {
            _ = try await home.evaluateJavaScript(
                "document.documentElement.style.background = '\(colour)'; document.body.style.display = 'none'; true")
        }
        try await paint("#ff0000")

        // The report page's load, stopped by the app on its way: WebKit's own error for that.
        pages.show("about")
        let about = try place("about")
        about.stopLoading()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(pages.loaded.contains("about"), "its load was stopped")
        pages.webView(about, didFailProvisionalNavigation: nil, withError: NSError(domain: "WebKitErrorDomain", code: 102))
        XCTAssertNil(pages.words?.words, "it was said as it was stopped")
        try await paint("#0000ff")
        about.load(URLRequest(url: try XCTUnwrap(paired.address.url("/about"))))
        try await until("the report page loaded") { pages.loaded.contains("about") }
        var given = try await picture(about, "Viewer.screenshot({at: 'report'})")
        var pixel = try middle(try XCTUnwrap(given))
        XCTAssertLessThan(pixel[0], 60, "Home as it is now, not as the stopped load began: \(pixel)")
        XCTAssertGreaterThan(pixel[2], 200, "Home as it is now, not as the stopped load began: \(pixel)")

        // A page button on its way elsewhere at first, then taken to the report page.
        pages.show("home")
        try await paint("#ff0000")
        pages.show("pictures")
        let pictures = try place("pictures")
        _ = try pages.show("pictures", path: "/about").get()
        try await until("the report page loaded") { pictures.url?.path == "/about" && pages.loaded.contains("pictures") }
        given = try await picture(pictures, "Viewer.screenshot({at: 'report'})")
        pixel = try middle(try XCTUnwrap(given, "the page shown before, while this one had loaded nothing"))
        XCTAssertGreaterThan(pixel[0], 200, "Home, shown before it: \(pixel)")
        XCTAssertLessThan(pixel[2], 60, "Home, shown before it: \(pixel)")
        window.isHidden = true
        pages.close()
    }

    func testAReportPageIsNeverGivenAPictureOfItself() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about"]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        func place(_ id: String) throws -> WKWebView {
            let view = try XCTUnwrap(pages.view(id))
            view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            window.rootViewController?.view.addSubview(view)
            return view
        }
        func paint(_ view: WKWebView, _ colour: String) async throws {
            _ = try await view.evaluateJavaScript(
                "document.documentElement.style.background = '\(colour)'; document.body.style.display = 'none'; true")
        }
        let home = try place("home")
        try await until("Home loaded") { pages.loaded.contains("home") }
        try await paint(home, "#ff0000")
        pages.show("about")
        let about = try place("about")
        try await until("the report page loaded") { pages.loaded.contains("about") }
        try await paint(about, "#0000ff")

        // Another button, left before its page has loaded anything, then the report page's again.
        pages.show("pictures")
        try XCTUnwrap(pages.view("pictures")).stopLoading()
        pages.show("about")
        XCTAssertFalse(pages.loaded.contains("pictures"), "it was left before it loaded")
        let given = try await picture(about, "Viewer.screenshot({at: 'report'})")
        let pixel = try middle(try XCTUnwrap(given, "the last other page shown"))
        XCTAssertGreaterThan(pixel[0], 200, "Home, not the report page itself: \(pixel)")
        XCTAssertLessThan(pixel[2], 60, "Home, not the report page itself: \(pixel)")

        // The page shown at the report page too: the last page shown that isn't.
        _ = try pages.show("pictures", path: "/about").get()
        let pictures = try place("pictures")
        try await until("the report page loaded there too") { pictures.url?.path == "/about" && pages.loaded.contains("pictures") }
        let other = try await picture(pictures, "Viewer.screenshot({at: 'report'})")
        let there = try middle(try XCTUnwrap(other, "the last page shown that isn't the report page"))
        XCTAssertGreaterThan(there[0], 200, "Home, not the other report page: \(there)")
        XCTAssertLessThan(there[2], 60, "Home, not the other report page: \(there)")
        window.isHidden = true
        pages.close()
    }

    func testTheAppsReportButtonPicturesAPageThatDoesntAnswerAndOpensTheReportOverIt() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about", "button": ["label": "Feedback", "icon": "document"]]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let home = try XCTUnwrap(pages.view("home"))
        home.frame = CGRect(x: 100, y: 50, width: 600, height: 400)
        window.rootViewController?.view.addSubview(home)
        try await until("Home loaded") { pages.loaded.contains("home") }
        let agent = try await home.evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertEqual(agent?.split(separator: " ").last, "viewer-report/1")
        XCTAssertTrue(agent?.hasPrefix("Mozilla/5.0 (") == true && agent?.contains(" Mobile/") == true, agent ?? "none")
        let red = "document.documentElement.style.background = '#ff0000'; document.body.style.display = 'none';"
        _ = try await home.evaluateJavaScript(red + " true")
        _ = try await picture(home, "Viewer.screenshot()")
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = try await home.evaluateJavaScript(
            "setTimeout(function () { var end = Date.now() + 30000; while (Date.now() < end) {} }, 0); true")
        try await Task.sleep(nanoseconds: 500_000_000)

        let pressed = Date()
        pages.report()
        let report = try XCTUnwrap(pages.reporting)
        report.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        window.rootViewController?.view.addSubview(report)
        try await until("the report page loaded") {
            (try? await report.evaluateJavaScript("location.pathname + document.readyState")) as? String == "/aboutcomplete"
        }
        XCTAssertLessThan(Date().timeIntervalSince(pressed), 20, "it waited for the page that doesn't answer")
        _ = try? await report.evaluateJavaScript("window.location.href = '/about/more' + window.location.search; 1")
        try await until("the report page went to a path below its own") {
            (try? await report.evaluateJavaScript("location.pathname + document.readyState")) as? String == "/about/morecomplete"
        }
        let taken = try await picture(report, "Viewer.screenshot({at: 'report'})")
        let given = try XCTUnwrap(taken, "the press's picture is kept for a path below the report page's")
        XCTAssertEqual(given.cgImage?.width, Int(600 * window.screen.scale), "where the pages are, in pixels")
        let pixel = try middle(given)
        XCTAssertGreaterThan(pixel[0], 200, "the page that doesn't answer, as it was: \(pixel)")
        XCTAssertLessThan(pixel[1], 60, "the page that doesn't answer, as it was: \(pixel)")
        let asked = try XCTUnwrap(report.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: true) })
        XCTAssertEqual(asked.queryItems?.first { $0.name == "from" }?.value, home.url?.absoluteString)
        XCTAssertEqual(pages.shown, "home")
        XCTAssertEqual(pages.reportPath, "/about/more")

        pages.report()
        XCTAssertTrue(pages.reporting === report, "a press with the report open changes nothing")
        _ = try? await report.evaluateJavaScript("window.location.href = '/pictures'; 1")
        try await until("the report closed as it went elsewhere") { pages.reporting == nil }
        XCTAssertNil(pages.words)
        XCTAssertTrue(pages.view("home") === home, "the page beneath is kept")
        pages.report()
        XCTAssertNotNil(pages.reporting)
        pages.show("home")
        XCTAssertNil(pages.reporting, "a page button closes it")
        window.isHidden = true
        pages.close()
    }

    func testTheReportPageHearsTheMicWhileItsOverThePages() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about", "button": ["label": "Feedback", "icon": "document"]]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        pages.show("pictures")
        pages.show("home")
        pages.mic = MicButton(mode: .open)
        XCTAssertEqual(pages.micHeard("home"), "open")
        XCTAssertNil(pages.reportMicHeard)

        pages.report()
        XCTAssertEqual(pages.reportMicHeard, "open", "the report page is the one shown")
        XCTAssertEqual(pages.micHeard("home"), "open-muted", "the page beneath isn't seen")
        pages.mic = MicButton(mode: .ptt, held: true)
        XCTAssertEqual(pages.reportMicHeard, "ptt-down")
        XCTAssertEqual(pages.micHeard("home"), "ptt-up")
        pages.closeReport()
        XCTAssertEqual(pages.micHeard("home"), "ptt-down", "the page beneath is shown again")

        pages.report()
        pages.show("pictures")
        XCTAssertNil(pages.reportMicHeard)
        XCTAssertEqual(pages.micHeard("pictures"), "ptt-down")
        XCTAssertEqual(pages.micHeard("home"), "ptt-up")
        pages.close()
    }

    func testThePageBeneathTheReportNeverHearsTheMicAsAnotherPageOpens() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about", "button": ["label": "Feedback", "icon": "document"]]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        pages.report()
        pages.mic = MicButton(mode: .ptt, held: true)
        XCTAssertEqual(pages.micTold("home").last, "ptt-up")
        let before = pages.micTold("home")
        XCTAssertNil(pages.view("pictures"), "its page isn't loaded yet")
        pages.show("pictures")
        XCTAssertNil(pages.reporting)
        XCTAssertEqual(pages.micTold("home"), before, "it was never told the button is held")
        XCTAssertEqual(pages.micHeard("pictures"), "ptt-down")
        pages.close()
    }

    func testWithNoReportButtonNothingSaysSoAndAPressOpensNothing() async throws {
        let (first, token) = try await pairedWithExample()
        var paired = first
        paired.profileJSON = try changed(paired) { object, _ in
            var features = object["features"] as? [String: Any] ?? [:]
            features["screenshot"] = ["report_path": "/about"]
            object["features"] = features
        }
        let pages = try host(paired, token: token)
        await pages.prepared()
        try await until("Home loaded") { pages.loaded.contains("home") }
        let agent = try await XCTUnwrap(pages.view("home")).evaluateJavaScript("navigator.userAgent") as? String
        XCTAssertEqual(agent?.contains("viewer-report"), false)
        pages.report()
        XCTAssertNil(pages.reporting)
        pages.close()
    }

    func testTheReportPagesAddressSaysWhichPageItsAbout() {
        let page = URL(string: "https://example.org:8443/a%20b?x=1&y=/z#part")
        XCTAssertEqual(PageHost.reportAddress("/feedback", from: page),
                       "/feedback?from=https%3A%2F%2Fexample.org%3A8443%2Fa%2520b%3Fx%3D1%26y%3D%2Fz")
        XCTAssertEqual(PageHost.reportAddress("/feedback?a=1", from: URL(string: "https://example.org/")),
                       "/feedback?a=1&from=https%3A%2F%2Fexample.org%2F")
        XCTAssertEqual(PageHost.reportAddress("/feedback", from: nil), "/feedback")
        XCTAssertTrue(ReportGrabs.covers("/feedback", "/feedback/sent"))
        XCTAssertFalse(ReportGrabs.covers("/feedback", "/feedbacks"))
    }

    func testAReportsPictureIsTakenOnlyAsItsPageOpens() {
        func move(_ from: String?, _ to: String, _ report: String? = "/report") -> ReportGrabs.Move {
            ReportGrabs.move(from: from, to: to, report: report)
        }
        XCTAssertEqual(move("/home", "/report"), .opens)
        XCTAssertEqual(move(nil, "/report/"), .opens)
        XCTAssertEqual(move("/report", "/report/"), .within, "the report page's own next step isn't pictured")
        XCTAssertEqual(move("/report", "/home"), .elsewhere)
        XCTAssertEqual(move("/home", "/report/list"), .elsewhere)
        XCTAssertEqual(move("/home", "/report", nil), .elsewhere)
    }

    /// The picture a page's own script is given, or nil when it's given null.
    private func picture(_ view: WKWebView, _ asking: String) async throws -> UIImage? {
        let given = try await view.callAsyncJavaScript("return await \(asking);", arguments: [:], in: nil, contentWorld: .page)
        guard let url = given as? String else { return nil }
        XCTAssertTrue(url.hasPrefix("data:image/png;base64,"))
        return UIImage(data: try XCTUnwrap(Data(base64Encoded: String(url.dropFirst("data:image/png;base64,".count)))))
    }

    /// The colour in the middle of a picture.
    private func middle(_ image: UIImage) throws -> [UInt8] {
        let picture = try XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: -picture.width / 2, y: -picture.height / 2, width: picture.width, height: picture.height))
        return pixel
    }

    func testBackInTheForegroundTheOpenPagesTakeTheServersNewerProfile() async throws {
        let (paired, token) = try await pairedWithExample()
        var older = paired
        older.profileJSON = try changed(paired) { object, buttons in
            object["revision"] = "older"
            for i in buttons.indices where buttons[i]["id"] as? String == "home" { buttons[i]["revision"] = "older" }
        }
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let kept = try store.add(older, token: token).pairing
        let model = AppModel(store: store, defaults: defaults, asks: false)
        model.open(kept.id)
        let host = try XCTUnwrap(model.openHost)
        await host.prepared()
        try await until("Home loaded") { host.loaded.contains("home") }
        model.cameForward()
        try await until("the server's profile taken") { store.pairing(kept.id)?.profile == paired.profile }
        XCTAssertTrue(model.openHost === host, "the open pages took it, and weren't made again")
        XCTAssertEqual(host.profile, paired.profile)
        try await until("Home loaded again, for its new revision") { host.loaded.contains("home") }
        model.forget(kept.id)
        await model.settled()
    }

    // -- the server's sections of Settings and About ---------------------------------------------------

    func testTheServersSettingsAreReadAndSetAndARefusalIsSaidInItsWords() async throws {
        let (paired, token) = try await pairedWithExample()
        guard case let .items(_, path)? = paired.profile?.settings else { return XCTFail("the example declares settings") }
        let settings = ServerSettings(pairing: paired, token: token, values: path)
        XCTAssertFalse(settings.canChange, "nothing can be changed before the server's values are read")
        await settings.set("code-life", to: .choice("15"))
        XCTAssertEqual(settings.values, [:], "a change before the read sends nothing")
        await settings.read()
        XCTAssertTrue(settings.canChange)
        XCTAssertNil(settings.words?.words)
        XCTAssertEqual(settings.values["home-context"], .on(true))
        // The check's example servers give their codes an hour, so this one's code life reads 60,
        // the change tried before the read having reached nothing.
        let first = try XCTUnwrap(settings.values["code-life"])
        XCTAssertEqual(first, .choice("60"))
        await settings.set("code-life", to: .choice("15"))
        XCTAssertNil(settings.words?.words)
        XCTAssertEqual(settings.values["code-life"], .choice("15"))
        await settings.set("code-life", to: .choice("7"))
        XCTAssertNotNil(settings.words?.words.range(of: "is one of"), settings.words?.words ?? "nothing said")
        XCTAssertEqual(settings.values["code-life"], .choice("15"), "a refused value leaves the values as they were")
        await settings.set("code-life", to: first)
        XCTAssertEqual(settings.values["code-life"], first)
        XCTAssertNil(settings.words?.words, "the next answer clears the refusal")

        XCTAssertEqual(settings.notes, [:], "the server has no note yet")
        await settings.set("code-tries", to: .number(1))
        XCTAssertNotNil(settings.notes["code-tries"]?.range(of: "single typing mistake"), "the server's note is kept")
        await settings.set("code-tries", to: .number(11))
        XCTAssertNotNil(settings.words, "a refusal")
        XCTAssertNotNil(settings.notes["code-tries"], "a refusal leaves the note as it was")
        await settings.set("code-tries", to: .number(5))
        XCTAssertEqual(settings.notes, [:], "the next answer without a note ends it")

        let stranger = ServerSettings(pairing: paired, token: nil, values: path)
        await stranger.read()
        XCTAssertNotNil(stranger.words?.words.range(of: "token"))
        XCTAssertFalse(stranger.canChange, "values never read can't be changed")
    }

    func testAChangeWithNoAnswerReadsTheValuesAgain() async {
        /// The server's values, whether it makes a change, and what comes of one instead of its answer.
        var kept = 5.0, makes = true, reads = true
        var comes: () throws -> (Int, Data) = { throw ViewerError.unsure("The server didn't answer.", fix: nil) }
        var asked: [String] = []
        let settings = ServerSettings(token: "EXAMPLE-token") { change in
            asked.append(change == nil ? "read" : "set")
            if let change {
                if makes { kept = change["value"] as? Double ?? -1 }
                return try comes()
            }
            guard reads else { throw ViewerError.words("The server isn't there.", fix: nil) }
            return (200, Data(#"{"ok": true, "values": {"tries": \#(kept)}}"#.utf8))
        }
        await settings.read()
        await settings.set("tries", to: .number(4))
        XCTAssertEqual(asked, ["read", "set", "read"])
        XCTAssertEqual(settings.values["tries"], .number(4))
        XCTAssertNil(settings.words, "the values show the change made")

        makes = false
        await settings.set("tries", to: .number(3))
        XCTAssertEqual(settings.values["tries"], .number(4), "the server's value, read again")
        XCTAssertEqual(settings.words?.words, "The server didn't answer.", "a change not made is still said")

        makes = true
        comes = { (200, Data("not the contract's".utf8)) }
        await settings.set("tries", to: .number(2))
        XCTAssertEqual(settings.values["tries"], .number(2), "an answer the app can't read is no answer")
        XCTAssertNil(settings.words)

        comes = { (502, Data(#"{"ok": false, "error": "Nothing behind it answered."}"#.utf8)) }
        reads = false
        await settings.set("tries", to: .number(1))
        XCTAssertEqual(settings.values["tries"], .number(2), "with no values read, they stay as they were")
        XCTAssertEqual(settings.words?.words, "Nothing behind it answered.", "the change's own words")
        XCTAssertTrue(settings.canChange)

        asked = []
        comes = { (400, Data(#"{"ok": false, "error": "Not that."}"#.utf8)) }
        await settings.set("tries", to: .number(9))
        XCTAssertEqual(asked, ["set"], "a refusal is an answer, so nothing is read again")
        XCTAssertEqual(settings.words?.words, "Not that.")
    }

    func testAValueIsABooleanAStringOrANumberAndNothingElse() throws {
        let values = try ServerSettings.values(Data(#"{"ok": true, "values": {"a": true, "b": "15", "c": 1, "d": [1], "e": 2.5}}"#.utf8))
        XCTAssertEqual(values, ["a": .on(true), "b": .choice("15"), "c": .number(1), "e": .number(2.5)])
        XCTAssertEqual(ServerSettings.notes(Data(#"{"ok": true, "values": {}, "notes": {"a": "Words.", "b": 1, "c": ""}}"#.utf8)),
                       ["a": "Words."])
        XCTAssertEqual(ServerSettings.notes(Data(#"{"ok": true, "values": {}}"#.utf8)), [:])
        XCTAssertEqual(SettingValue.number(3).json as? Double, 3)
        XCTAssertThrowsError(try ServerSettings.values(Data(#"{"ok": true}"#.utf8)))
        XCTAssertEqual(AppInfo.licence, "Apache License 2.0")
    }

    func testAServersOwnSectionPageIsShownInThePairingsStoreAndCountsAsNoButton() async throws {
        let (paired, token) = try await pairedWithExample()
        let pages = try host(paired, token: token)
        XCTAssertNil(pages.sectionView("/about"), "nothing before the pages are prepared")
        await pages.prepared()
        XCTAssertNil(pages.sectionView("//elsewhere.example/"), "only a path on the server")
        let view = try XCTUnwrap(pages.sectionView("/about"))
        XCTAssertTrue(pages.sectionView("/about") === view, "made once")
        XCTAssertTrue(view.configuration.websiteDataStore === pages.store, "in the pairing's own store")
        try await until("the section's page loaded") { !view.isLoading && view.url?.path == "/about" }
        XCTAssertFalse(pages.loaded.contains("about"), "a section's page is no page button's")
        XCTAssertEqual(pages.opened, ["home"])
        pages.close()
        XCTAssertNil(pages.sectionView("/about"), "closed, the host shows nothing more")
    }

    // -- one server, two users ------------------------------------------------------------------------

    func testTheSettingsAreReadAgainWhenTheAppComesBack() async throws {
        var kept = 1, answers = true, asked: [String] = []
        var settings: ServerSettings!
        settings = ServerSettings(token: "EXAMPLE-token") { change in
            asked.append(change == nil ? "read" : "set")
            XCTAssertFalse(settings.canChange, "nothing can be changed while the server is asked")
            guard answers else { throw ViewerError.words("The server didn't answer.", fix: nil) }
            if let value = change?["value"] as? Double { kept = Int(value) }
            return (200, try JSONSerialization.data(withJSONObject: ["values": ["tries": kept]]))
        }
        await settings.read()
        XCTAssertEqual(settings.values["tries"], .number(1))
        kept = 7
        await settings.cameBack()
        XCTAssertEqual(settings.values["tries"], .number(7), "changed elsewhere while the app was away")
        XCTAssertTrue(settings.canChange)
        answers = false
        await settings.cameBack()
        XCTAssertFalse(settings.canChange, "the number on the screen may be old")
        XCTAssertEqual(settings.words?.words, "The server didn't answer.")
        await settings.set("tries", to: .number(2))
        XCTAssertEqual(asked, ["read", "read", "read"], "nothing is set from a number that may be old")
        XCTAssertTrue(settings.canTryAgain)
        await settings.tryAgain()
        XCTAssertEqual(asked.count, 4, "the server is asked again")
        XCTAssertEqual(settings.words?.words, "The server didn't answer.")
        XCTAssertTrue(settings.canTryAgain, "and can be once more")
        answers = true
        await settings.tryAgain()
        XCTAssertNil(settings.words)
        XCTAssertTrue(settings.canChange)
        XCTAssertFalse(settings.canTryAgain, "the values are the server's")
        await settings.tryAgain()
        XCTAssertEqual(asked.count, 5, "nothing is left to try")
        await settings.set("tries", to: .number(8))
        XCTAssertEqual(kept, 8)
        XCTAssertNil(settings.words)
    }

    func testTheSettingsSectionReadsTheValuesAgainAsTheAppComesInFront() async throws {
        let (paired, token) = try await pairedWithExample()
        guard case let .items(items, path)? = paired.profile?.settings else { return XCTFail("the example declares settings") }
        XCTAssertEqual(items.filter { $0.kind == .toggle }.map(\.id), ["home-context"], "the section has one switch")
        let elsewhere = ServerSettings(pairing: paired, token: token, values: path)
        await elsewhere.read()
        XCTAssertEqual(elsewhere.values["home-context"], .on(true))

        let pages = try host(paired, token: token)
        func section(_ phase: ScenePhase) -> AnyView {
            AnyView(Form { ServerSettingsSection(host: pages, token: token) }.environment(\.scenePhase, phase))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let screen = UIHostingController(rootView: section(.active))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        func toggle(in view: UIView) -> UISwitch? {
            (view as? UISwitch) ?? view.subviews.lazy.compactMap { toggle(in: $0) }.first
        }
        try await until("the section's switch is on") { toggle(in: screen.view)?.isOn == true }

        screen.rootView = section(.background)
        await elsewhere.set("home-context", to: .on(false))
        XCTAssertNil(elsewhere.words?.words)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(toggle(in: screen.view)?.isOn, true, "nothing is read while the app is away")
        screen.rootView = section(.active)
        try await until("the switch is off, as the server has it now") { toggle(in: screen.view)?.isOn == false }

        await elsewhere.set("home-context", to: .on(true))
        XCTAssertEqual(elsewhere.values["home-context"], .on(true), "as the other tests expect it")
        window.isHidden = true
        pages.close()
    }

    func testOneServerPairedAsTwoUsersHoldsTwoPairingsAndSettingsSwitchesBetweenThem() async throws {
        let asUser1 = try ExampleServer.numbered(5)
        let asUser2 = try ExampleServer.numbered(6)
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults)
        // As the app's sheets do it: the first from the pairing sheet, the second from Settings'
        // "Pair with another server", once Settings has gone.
        model.pairingSheet = true
        let first = await model.pair(typed: asUser1.address.shown, code: asUser1.code)
        XCTAssertNil(first?.words)
        XCTAssertFalse(model.pairingSheet)
        model.pairingSheetGone()
        model.settingsSheet = true
        model.pairAnother()
        model.settingsGone()
        XCTAssertTrue(model.pairingSheet, "the pairing sheet comes once Settings has gone")
        let second = await model.pair(typed: asUser2.address.shown, code: asUser2.code)
        XCTAssertNil(second?.words)
        model.pairingSheetGone()
        XCTAssertEqual(store.pairings.map(\.user), ["user1", "user2"], "pairing as user2 kept user1's pairing")
        XCTAssertEqual(store.pairings.map(\.detail), ["as user1, at \(asUser1.address.shown)", "as user2, at \(asUser2.address.shown)"],
                       "Settings' two rows say whose each is")
        let again = PairingStore(defaults: defaults, secrets: MemoryStore())
        XCTAssertEqual(again.pairings.map(\.user), ["user1", "user2"], "both are kept, with their users, past a restart")
        XCTAssertNil(model.words, "neither took the other's place")
        let user1 = store.pairings[0]
        let user2 = store.pairings[1]
        XCTAssertEqual(user1.pin, user2.pin, "one server")
        XCTAssertNotEqual(user1.storeId, user2.storeId)
        XCTAssertEqual(model.openHost?.pairing.id, user2.id, "the newest pairing is open")

        model.settingsSheet = true
        model.switchTo(user1.id)
        XCTAssertFalse(model.settingsSheet, "Settings goes first")
        XCTAssertEqual(model.openHost?.pairing.id, user2.id, "not while Settings is going away")
        model.settingsGone()
        XCTAssertEqual(model.openHost?.pairing.id, user1.id)
        XCTAssertEqual(store.current, user1.id)
        let host = try XCTUnwrap(model.openHost)
        await host.prepared()
        try await until("user1's Home loaded") { host.loaded.contains("home") }
        let context = try await XCTUnwrap(host.view("home"))
            .evaluateJavaScript("document.getElementById('context') ? document.getElementById('context').textContent : ''") as? String
        XCTAssertNotNil(context?.range(of: "user1's Home"), context ?? "nothing said")
        model.switchTo(user1.id)
        XCTAssertTrue(host === model.openHost, "switching to the open pairing leaves it as it is")
        let user2Token = try XCTUnwrap(store.token(for: user2.id))
        for pairing in store.pairings { model.forget(pairing.id) }
        await model.settled()

        // The same device's pairing, kept without its user, takes the user the server names when
        // it opens. Forgetting is the app's alone, so the server still knows the device.
        let keptDefaults = freshDefaults()
        let kept = PairingStore(defaults: keptDefaults, secrets: MemoryStore())
        var bare = user2
        bare.id = UUID()
        bare.storeId = UUID()
        bare.user = nil
        _ = try kept.add(bare, token: user2Token)
        XCTAssertEqual(kept.pairings.map(\.detail), [asUser2.address.shown])
        let started = AppModel(store: kept, defaults: keptDefaults)
        try await until("the pairing took its user from the server") { kept.pairings.first?.user == "user2" }
        XCTAssertEqual(kept.pairings.map(\.detail), ["as user2, at \(asUser2.address.shown)"])
        XCTAssertEqual(PairingStore(defaults: keptDefaults, secrets: MemoryStore()).pairings.map(\.user), ["user2"],
                       "kept past a restart")
        started.forget(bare.id)
        await started.settled()
    }

    func testAnotherKeyReplacingSeveralUsersPairingsSaysHowMany() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let address = ServerAddress(host: "127.0.0.1", port: 9)
        for user in ["user1", "user2"] {
            var old = pairing(address, pin: String(repeating: "0", count: 64), profile: page)
            old.user = user
            _ = try store.add(old, token: "EXAMPLE-\(user)")
        }
        var new = pairing(address, pin: String(repeating: "1", count: 64), profile: page)
        new.user = "user1"
        XCTAssertNil(model.keep(new, token: "EXAMPLE-new"))
        XCTAssertEqual(store.pairings.map(\.pin), [new.pin], "both users' pairings with the old key went")
        let said = model.words?.words ?? "nothing said"
        XCTAssertNotNil(said.range(of: "presents another key than when Example was paired with it, "
                                       + "so Example took the place of all 2 pairings there."), said)
        model.words = nil
        for kept in store.pairings { model.forget(kept.id) }
        await model.settled()
    }

    // -- a page loading while a store is removed ------------------------------------------------------

    func testAPageLoadsWhileAnotherStoresRemovalIsTried() async throws {
        for round in 1...3 {
            let defaults = freshDefaults()
            let store = PairingStore(defaults: defaults, secrets: MemoryStore())
            let model = AppModel(store: store, defaults: defaults, asks: false)
            let held = UUID()
            var inUse: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: held)
            _ = await inUse?.httpCookieStore.allCookies()
            let removing = Task { await model.removeStore(held, ruleIdentifier: "viewer-\(held.uuidString)") }

            let (paired, token) = try await pairedWithExample()
            let shown = try store.add(paired, token: token).pairing
            model.open(shown.id)
            let host = try XCTUnwrap(model.openHost)
            // Let the store go while the page loads, so its removal is refused, then done, meanwhile.
            try await Task.sleep(nanoseconds: 300_000_000)
            inUse = nil
            try await until("round \(round): the page loaded while another store's removal was tried") {
                host.loaded.contains("home")
            }
            XCTAssertNil(host.words?.words, "round \(round)")
            // Its removal is let finish, so it doesn't run into the next round.
            await removing.value
            model.forget(shown.id)
            await model.settled()
        }
    }

    // -- the sheets and the start -------------------------------------------------------------------

    func testPairWithAnotherServerFromSettingsComesOnceSettingsHasGone() {
        let defaults = freshDefaults()
        let model = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        model.settingsSheet = true
        model.pairAnother()
        XCTAssertFalse(model.settingsSheet, "Settings goes first")
        XCTAssertFalse(model.pairingSheet, "not while Settings is going away")
        model.settingsGone()
        XCTAssertTrue(model.pairingSheet)
        model.pairingSheet = false
        model.settingsGone()
        XCTAssertFalse(model.pairingSheet, "only once")
        model.pairAnother()
        XCTAssertTrue(model.pairingSheet, "from anywhere else, at once")
    }

    func testSwitchingFromSettingsOpensThePairingOnceSettingsHasGone() async throws {
        let defaults = freshDefaults()
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let model = AppModel(store: store, defaults: defaults, asks: false)
        let a = try store.add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: "a", profile: page), token: "EXAMPLE-a").pairing
        let b = try store.add(pairing(ServerAddress(host: "127.0.0.2", port: 9), pin: "b", profile: page), token: "EXAMPLE-b").pairing
        model.open(a.id)
        model.switchTo(b.id)
        XCTAssertEqual(model.openHost?.pairing.id, b.id, "from anywhere but Settings, at once")
        model.settingsSheet = true
        model.switchTo(a.id)
        XCTAssertFalse(model.settingsSheet, "Settings goes first")
        XCTAssertEqual(model.openHost?.pairing.id, b.id, "not while Settings is going away")
        model.settingsGone()
        XCTAssertEqual(model.openHost?.pairing.id, a.id)
        let open = model.openHost
        model.settingsGone()
        XCTAssertTrue(open === model.openHost, "only once")
        model.forget(a.id)
        model.forget(b.id)
        await model.settled()
    }

    func testALeftoverStoreDoesntHoldUpTheFirstOpen() async throws {
        let defaults = freshDefaults()
        let secrets = MemoryStore()
        let only = try PairingStore(defaults: defaults, secrets: secrets)
            .add(pairing(ServerAddress(host: "127.0.0.1", port: 9), pin: "x", profile: page), token: "EXAMPLE-x").pairing
        // The leftover is held by a page loaded in it, which WebKit won't remove a store from.
        let (leftover, token) = try await pairedWithExample()
        var pages: PageHost? = try host(leftover, token: token)
        await pages?.prepared()
        try await until("the leftover's page loaded") { pages?.loaded.contains("home") == true }
        defaults.set([leftover.storeId.uuidString], forKey: AppModel.storesToRemoveKey)

        let model = AppModel(store: PairingStore(defaults: defaults, secrets: secrets), defaults: defaults, asks: false)
        // The order, not the clock: the pairing is open while the leftover, still held, waits to be removed.
        try await until("the only pairing opened at the start") { model.openHost?.pairing.id == only.id }
        XCTAssertEqual(model.openHost?.pairing.id, only.id,
                       "open \(String(describing: model.openHost?.pairing.id)), current \(String(describing: model.store.current)), "
                       + "problems \(model.problems.mapValues(\.words))")
        XCTAssertTrue(listed(leftover.storeId, defaults), "the pairing opened only once the leftover was removed")
        pages?.close()
        pages = nil
        model.forget(only.id)
        await model.settled()
        XCTAssertFalse(listed(leftover.storeId, defaults), "the leftover store is removed once it's no longer in use")
    }

    func testAStoreWebKitKeepsIsSaidAndTheNextStartRemovesIt() async throws {
        let defaults = freshDefaults()
        let model = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        // WebKit refuses to remove a store while a page uses it.
        let (kept, token) = try await pairedWithExample()
        var pages: PageHost? = try host(kept, token: token)
        await pages?.prepared()
        try await until("the page in the store to be kept loaded") { pages?.loaded.contains("home") == true }
        await model.removeStore(kept.storeId, ruleIdentifier: Origin.ruleIdentifier(kept))
        XCTAssertNotNil(model.words?.words.range(of: "couldn't be removed from this iPad yet"), model.words?.words ?? "nothing said")
        XCTAssertNotNil(model.words?.fix?.range(of: "next time it starts"))
        XCTAssertTrue(listed(kept.storeId, defaults), "kept on the list for the next start")

        pages?.close()
        pages = nil
        let next = AppModel(store: PairingStore(defaults: defaults, secrets: MemoryStore()), defaults: defaults, asks: false)
        await next.settled()
        XCTAssertFalse(listed(kept.storeId, defaults), "the next start removed it")
    }
}
