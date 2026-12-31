import SwiftUI
import UIKit
import WebKit

/// An address the app stopped a page from going to, and why.
struct Stopped: Identifiable, Equatable {
    let id = UUID()
    let server: String
    let button: String
    let url: String
    let reason: String
    let at: Date
}

/// The addresses stopped in this run of the app, newest first, at most 100.
final class StoppedLog: ObservableObject {
    @Published private(set) var entries: [Stopped] = []

    func add(_ entry: Stopped) {
        entries.insert(entry, at: 0)
        if entries.count > 100 {
            entries.removeLast(entries.count - 100)
        }
    }
}

/// Whether a page may go to a URL: to the paired server, over https or wss, or to what stays in
/// the page (about:, blob:, data:). Only another server is refused.
enum Origin {
    static func allows(_ url: URL?, _ address: ServerAddress) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return true }
        if ["about", "blob", "data"].contains(scheme) { return true }
        guard scheme == "https" || scheme == "wss", let host = url.host?.lowercased() else { return false }
        let bare = address.host.lowercased()
        return (host == bare || host == "[\(bare)]") && (url.port ?? ServerAddress.defaultPort) == address.port
    }

    /// The content rules that block every load from another server: the server's own over https
    /// and wss, and what stays in the page, pass. Nothing is recorded of what's blocked.
    static func rules(_ address: ServerAddress) -> String {
        // A URL leaves out the port when it's 443, as the origin does.
        let authority = String(address.origin.dropFirst("https://".count))
        func pattern(_ scheme: String) -> String {
            NSRegularExpression.escapedPattern(for: "\(scheme)://\(authority)/")
                .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let pass = [pattern("https"), pattern("wss"), "about:", "blob:", "data:"].map {
            #"{"trigger": {"url-filter": "^\#($0)"}, "action": {"type": "ignore-previous-rules"}}"#
        }
        return "[" + ([#"{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}"#] + pass).joined(separator: ",\n ") + "]"
    }

    /// The rules compiled by WebKit, or why they couldn't be.
    @MainActor
    static func compile(_ address: ServerAddress, identifier: String) async -> Result<WKContentRuleList, ViewerError> {
        await withCheckedContinuation { (done: CheckedContinuation<Result<WKContentRuleList, ViewerError>, Never>) in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier, encodedContentRuleList: rules(address)) { list, error in
                    if let list {
                        done.resume(returning: .success(list))
                    } else {
                        done.resume(returning: .failure(.words(
                            "This server's pages can't be shown: the app couldn't set the rules that keep them to "
                            + "\(address.shown) (\(error?.localizedDescription ?? "no reason given")).",
                            fix: "Pair with the server by its address, in plain letters and digits.")))
                    }
            }
        }
    }

    static func ruleIdentifier(_ pairing: Pairing) -> String {
        "viewer-\(pairing.storeId.uuidString)"
    }
}

/// One pairing's pages: a web view for each page button, kept alive once shown, all in the
/// pairing's own web data store, trusting only the pinned key and going nowhere but the server.
///
/// References: docs/DESIGN.md, sections 1 and 2
@MainActor
final class PageHost: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var pairing: Pairing
    @Published private(set) var profile: Profile
    let token: String?
    let stopped: StoppedLog
    let store: WKWebsiteDataStore

    @Published var shown: String {
        didSet {
            if oldValue != shown, let before = views[oldValue], arrived[ObjectIdentifier(before)] != nil {
                shownBefore.removeAll { $0 == oldValue }
                shownBefore.append(oldValue)
            }
            tellMic()
        }
    }
    /// The page buttons shown before this one whose page had loaded something, the last one last.
    private var shownBefore: [String] = []
    @Published private(set) var opened: [String] = []
    @Published var words: ViewerError?
    @Published private(set) var icons: [String: UIImage] = [:]
    /// The page buttons whose page has finished loading.
    @Published private(set) var loaded: Set<String> = []
    @Published private(set) var ready = false
    /// The server's note over the page shown, until it's tapped or its seconds are over.
    @Published private(set) var note: Note?
    /// Told when the report page closes itself.
    var shownChanged: (() -> Void)?
    private var noteEnds: Task<Void, Never>?
    /// The server's picture over the page shown, until it's closed.
    @Published private(set) var viewing: Picture?
    /// The report page over the pages, opened by the app's own button, until it's closed.
    @Published private(set) var reporting: WKWebView?
    /// The last picture asked for or closed: one still being fetched before it is never shown.
    private var pictureTurn = 0
    /// The mic button now, which only the page shown hears as live. Nil when the profile has none.
    var mic: MicButton? {
        didSet { tellMic() }
    }
    /// The mic button's states as each web view hears them.
    private var micStates: [ObjectIdentifier: MicStates] = [:]
    /// The pictures taken as a report page opened, each for that page's own asking.
    private var grabs = ReportGrabs()
    /// The path each web view last arrived at. Its own URL is already the next one while it loads.
    private var arrived: [ObjectIdentifier: String] = [:]
    /// The web views on their way to the report page whose picture was taken as they were shown.
    private var pictured: Set<ObjectIdentifier> = []

    private var views: [String: WKWebView] = [:]
    /// The server's own pages shown in a section of Settings or About, by path.
    private var sections: [String: WKWebView] = [:]
    private var rules: WKContentRuleList?
    private var preparing: Task<Void, Never>?
    private var closed = false
    /// The pages whose server presented another key than the pinned one: that's what's said for
    /// each, not the load that fails after it.
    private var keyRefused: Set<ObjectIdentifier> = []

    init(pairing: Pairing, profile: Profile, token: String?, stopped: StoppedLog) {
        self.pairing = pairing
        self.profile = profile
        self.token = token
        self.stopped = stopped
        self.store = WKWebsiteDataStore(forIdentifier: pairing.storeId)
        self.shown = profile.startPage?.id ?? ""
        super.init()
    }

    /// Start preparing the pages, once.
    func start() {
        if preparing == nil {
            preparing = Task { await prepare() }
        }
    }

    /// Wait until the pages are prepared, or have failed to be.
    func prepared() async {
        start()
        await preparing?.value
    }

    /// Set the device's cookie and the content rules, then open the start page and any page that
    /// runs under the others. Rules that can't be compiled open no page, and say why.
    private func prepare() async {
        guard !ready, !closed else { return }
        if let cookie = profile.features.deviceCookie, let token {
            for path in cookie.paths {
                if let c = HTTPCookie(properties: [
                    .name: cookie.name, .value: token, .domain: pairing.address.host, .path: path,
                    .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE",
                ]) {
                    await store.httpCookieStore.setCookie(c)
                }
            }
        }
        switch await Origin.compile(pairing.address, identifier: Origin.ruleIdentifier(pairing)) {
        case let .success(list):
            rules = list
        case let .failure(e):
            words = e
            return
        }
        guard !closed else { return }
        ready = true
        for button in profile.pages {
            if case let .page(_, keep, _) = button.kind, keep == .under { open(button.id) }
        }
        open(shown)
        await loadIcons()
    }

    /// The person pressed a page button: its page is shown, loading it the first time, and a picture
    /// over the page goes.
    func show(_ id: String) {
        closePicture()
        let kept = views[id] != nil
        // The report page goes last: until then it's the one seen, so the page before never hears the
        // mic as live. `shown` tells the state once it's set.
        open(id)
        dropReport()
        nowShown(id, at: nil, loading: !kept)
    }

    /// The person pressed the app's own report button: what's on the screen is pictured, and the report
    /// page opens over the pages in a web view of its own, so a page that doesn't answer holds up
    /// neither. With the report page open already, nothing changes.
    func report() {
        guard ready, !closed, reporting == nil, profile.reportButton != nil,
              let path = profile.features.screenshot?.reportPath,
              let url = pairing.address.url(Self.reportAddress(path, from: views[shown]?.url)) else { return }
        let screen = onScreen()
        closePicture()
        let view = makeView(named: "report-page")
        let page = ObjectIdentifier(view)
        grabs.hold(Task { (screen?.pngData()).map { "data:image/png;base64," + $0.base64EncodedString() } }, for: page)
        pictured.insert(page)
        reporting = view
        tellMic()
        view.load(URLRequest(url: url))
    }

    /// The report page goes, and the pages are as they were.
    func closeReport() {
        dropReport()
        tellMic()
    }

    private func dropReport() {
        guard let view = reporting else { return }
        reporting = nil
        letGo(view)
    }

    /// Where the open report page is, or nil when none is.
    var reportPath: String? {
        guard let reporting else { return nil }
        if let now = reporting.url?.path, now.hasPrefix("/") { return now }
        return profile.features.screenshot?.reportPath
    }

    /// The report page's path with the address of the page it's about, as `from`, without its fragment.
    static func reportAddress(_ path: String, from page: URL?) -> String {
        guard let page, var parts = URLComponents(url: page, resolvingAgainstBaseURL: true) else { return path }
        parts.fragment = nil
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let from = parts.string?.addingPercentEncoding(withAllowedCharacters: plain) else { return path }
        return path + (path.contains("?") ? "&" : "?") + "from=" + from
    }

    /// A page button's page is the one shown now, at `path`, or where it was. When that's the report
    /// page, the page it takes the place of is pictured for it. `loading` is whether it still has to
    /// go there.
    private func nowShown(_ id: String, at path: String?, loading: Bool) {
        let before = shown
        shown = id
        guard id != before, let view = views[id] else { return }
        let page = ObjectIdentifier(view)
        let start = profile.pages.first { $0.id == id }?.path
        guard let going = path.flatMap({ pairing.address.url($0)?.path }) ?? arrived[page]
                ?? start.flatMap({ pairing.address.url($0)?.path }),
              ReportGrabs.move(from: nil, to: going, report: profile.features.screenshot?.reportPath) == .opens
        else { return }
        let source = seen(before, by: view)
        grabs.hold(Task { [weak self] in await self?.taken(of: source) }, for: page)
        if loading { pictured.insert(page) }
    }

    /// Tells each web view the mic button's state, as it hears it. The report page is the one seen
    /// while it's open over the pages.
    private func tellMic() {
        guard let mic else { return }
        let seen = reporting ?? views[shown]
        for view in Array(views.values) + Array(sections.values) + (reporting.map { [$0] } ?? []) {
            micStates[ObjectIdentifier(view)]?.say(view === seen ? mic.state : mic.unseen.state)
        }
    }

    /// The mic button's state as a page button's page last heard it.
    func micHeard(_ id: String) -> String? {
        views[id].flatMap { micStates[ObjectIdentifier($0)]?.latest }
    }

    /// Every state of the mic button a page button's page was told, the latest last.
    func micTold(_ id: String) -> [String] {
        views[id].flatMap { micStates[ObjectIdentifier($0)]?.states } ?? []
    }

    /// The mic button's state as the report page over the pages last heard it.
    var reportMicHeard: String? {
        reporting.flatMap { micStates[ObjectIdentifier($0)]?.latest }
    }

    /// The channel's `show`: a page button's page shown and, with a path on the server, taken there.
    /// The path it shows, or why not. A refused show changes nothing.
    func show(_ id: String, path: String?) -> Result<String, ViewerError> {
        guard let start = profile.pages.first(where: { $0.id == id })?.path else {
            return .failure(.words("This server's profile has no page button \(id.prefix(64)).", fix: nil))
        }
        if let path, !Profile.isServerPath(path) || pairing.address.url(path) == nil {
            return .failure(.words("\(path.prefix(64)) isn't a path on this server.", fix: nil))
        }
        guard ready, !closed else {
            return .failure(.words("This server's pages aren't ready yet.", fix: "Send it again in a moment."))
        }
        let kept = views[id]
        if kept == nil {
            open(id, at: path)
        } else if let path, let view = kept, let url = pairing.address.url(path) {
            loaded.remove(id)
            view.load(URLRequest(url: url))
        }
        nowShown(id, at: path, loading: kept == nil || path != nil)
        if let path { return .success(path) }
        if let now = kept?.url?.path, now.hasPrefix("/") { return .success(now) }
        return .success(start)
    }

    /// The channel's `reload`: a page button's page loaded again where it is, past any cached copy,
    /// or with no button, every page kept. A page not loaded yet loads when it's first shown.
    func loadAgain(_ id: String?) -> ViewerError? {
        guard let id else {
            for kept in Array(views.keys) { again(kept) }
            return nil
        }
        guard profile.pages.contains(where: { $0.id == id }) else {
            return .words("This server's profile has no page button \(id.prefix(64)).", fix: nil)
        }
        again(id)
        return nil
    }

    private func again(_ id: String) {
        guard let view = views[id] else { return }
        if view.url == nil {
            reload(id)
        } else {
            loaded.remove(id)
            _ = view.reloadFromOrigin()
        }
    }

    func view(_ id: String) -> WKWebView? {
        views[id]
    }

    /// Where a page button's page is now: the path loaded, or the button's own before it's loaded.
    func path(of id: String) -> String {
        if let now = views[id]?.url?.path, now.hasPrefix("/") { return now }
        return profile.pages.first(where: { $0.id == id })?.path ?? "/"
    }

    /// Show a note over the page, in the place of the one before; gone by itself after `seconds`,
    /// when it has any.
    func post(_ text: String, seconds: Int?) {
        dismissNote()
        note = Note(text: text)
        guard let seconds else { return }
        noteEnds = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            if !Task.isCancelled { self?.dismissNote() }
        }
    }

    func dismissNote() {
        noteEnds?.cancel()
        noteEnds = nil
        note = nil
    }

    /// A picture was asked for: its turn, which `show(_:turn:)` takes once it has been fetched.
    func pictureAsked() -> Int {
        pictureTurn += 1
        return pictureTurn
    }

    /// Show a picture over the page, in the place of the one before. False, showing nothing, when
    /// another was asked for since, or the picture was closed.
    func show(_ picture: Picture, turn: Int) -> Bool {
        guard !closed, turn == pictureTurn else { return false }
        viewing = picture
        return true
    }

    /// The picture goes, and one still being fetched is never shown.
    func closePicture() {
        pictureTurn += 1
        if viewing != nil { viewing = nil }
    }

    /// Take the pages down: stop them, take them out of the window and let them go, so the web
    /// data store is no longer in use.
    func close() {
        closed = true
        preparing?.cancel()
        dismissNote()
        closePicture()
        dropReport()
        for id in Array(views.keys) {
            takeDown(id)
        }
        for view in sections.values {
            letGo(view)
        }
        sections = [:]
        opened = []
        ready = false
    }

    /// A page of the server's shown in a section of Settings or About: in this pairing's own web data
    /// store, under the same rules and key as its other pages. Made once, and kept while they are.
    /// Nil until the pages are prepared, or when the path isn't the server's.
    func sectionView(_ path: String) -> WKWebView? {
        if let view = sections[path] { return view }
        guard ready, !closed, Profile.isServerPath(path), let url = pairing.address.url(path) else { return nil }
        let view = makeView(named: "section-\(path)")
        sections[path] = view
        tellMic()
        view.load(URLRequest(url: url))
        return view
    }

    /// Take a newer profile, and the pairing that holds it, without making the pages again. The bar
    /// becomes the new profile's. A page is loaded again only when its button's path, keep or start,
    /// or its own revision, changed, and a page whose button is gone is taken down; the others are
    /// kept as they are. False when the change needs the pages made again: another version, other
    /// features, or a mic button that sends its sound another way.
    func take(_ newer: Profile, from held: Pairing) -> Bool {
        guard !closed, newer.viewer == profile.viewer, newer.features == profile.features,
              (newer.micTarget == nil) == (profile.micTarget == nil) else { return false }
        let older = profile
        profile = newer
        pairing = held
        for id in Array(views.keys) {
            guard let now = newer.pages.first(where: { $0.id == id }) else {
                takeDown(id)
                continue
            }
            let before = older.pages.first { $0.id == id }
            if before?.kind != now.kind || before?.revision != now.revision {
                reload(id)
            }
        }
        if !newer.pages.contains(where: { $0.id == shown }) {
            shown = newer.startPage?.id ?? ""
        }
        if ready {
            for button in newer.pages {
                if case let .page(_, keep, _) = button.kind, keep == .under { open(button.id) }
            }
            open(shown)
        }
        Task { await loadIcons() }
        return true
    }

    /// Load a kept page again, from its button's path now, past any cached copy.
    private func reload(_ id: String) {
        guard let view = views[id], let path = profile.pages.first(where: { $0.id == id })?.path,
              let url = pairing.address.url(path) else { return }
        loaded.remove(id)
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    /// Stop a page and let it go.
    private func takeDown(_ id: String) {
        guard let view = views.removeValue(forKey: id) else { return }
        letGo(view)
        opened.removeAll { $0 == id }
        loaded.remove(id)
    }

    private func letGo(_ view: WKWebView) {
        grabs.hold(nil, for: ObjectIdentifier(view))
        arrived[ObjectIdentifier(view)] = nil
        pictured.remove(ObjectIdentifier(view))
        micStates.removeValue(forKey: ObjectIdentifier(view))?.end()
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
    }

    /// Make a page button's page and load it, at its button's path or at `path`.
    private func open(_ id: String, at path: String? = nil) {
        guard ready, !closed, views[id] == nil, let button = profile.pages.first(where: { $0.id == id }),
              let start = button.path, let url = pairing.address.url(path ?? start) else { return }
        let view = makeView(named: "page-\(id)")
        views[id] = view
        tellMic()
        opened.append(id)
        view.load(URLRequest(url: url))
    }

    /// What the User-Agent says when the app has a report button of its own.
    static let reports = "viewer-report/1"

    /// A web view in this pairing's store, under its rules, with the page bridge for the server's own
    /// frames, and with this host deciding its navigation.
    private func makeView(named name: String) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        if profile.reportButton != nil {
            configuration.applicationNameForUserAgent =
                [configuration.applicationNameForUserAgent, Self.reports].compactMap { $0 }.joined(separator: " ")
        }
        if let rules { configuration.userContentController.add(rules) }
        let states = MicStates()
        PageBridge(profile).give(to: configuration.userContentController, origin: pairing.address.origin,
                                 mic: states) { [weak self] report, asker in
            guard let self else { return .failure(.words("This pairing's pages are closed.", fix: nil)) }
            guard report else { return await self.picture() }
            return .success(await asker.flatMap { self.grabs.take(ObjectIdentifier($0)) }?.value)
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.accessibilityIdentifier = name
        micStates[ObjectIdentifier(view)] = states
        return view
    }

    /// The page button a web view shows, or the section's path.
    private func button(of webView: WKWebView) -> String {
        views.first { $0.value === webView }?.key ?? sections.first { $0.value === webView }?.key ?? "?"
    }

    // -- WKNavigationDelegate ------------------------------------------------------------------

    func webView(_ webView: WKWebView,
                 respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let (disposition, credential, presented) = Pin.answer(challenge, pin: pairing.pin)
        if disposition == .cancelAuthenticationChallenge, presented != nil {
            keyRefused.insert(ObjectIdentifier(webView))
            words = ViewerError.unreachable(URLError(.cancelled), address: pairing.address, presented: presented,
                                            pin: pairing.pin)
        }
        return (disposition, credential)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url
        if Origin.allows(url, pairing.address) {
            // The report page over the pages has its picture from the press, wherever below its path it goes.
            if webView === reporting {
                if navigationAction.targetFrame?.isMainFrame == true, let url, leavesReport(url) { return .cancel }
                return .allow
            }
            if navigationAction.targetFrame?.isMainFrame == true, let url { await grab(before: url, in: webView) }
            return .allow
        }
        let reason = "Not this server's address: the app is paired with \(pairing.address.origin)."
        let entry = Stopped(server: pairing.name, button: button(of: webView), url: url?.absoluteString ?? "?",
                            reason: reason, at: Date())
        stopped.add(entry)
        words = .words("A page tried to go to \(entry.url), and was stopped.", fix: reason)
        return .cancel
    }

    /// Whether the report page was going to another page: it's closed instead, onto the pages as they
    /// were. One that never arrived says so.
    private func leavesReport(_ url: URL) -> Bool {
        guard let view = reporting, let report = profile.features.screenshot?.reportPath,
              !ReportGrabs.covers(report, url.path) else { return false }
        let came = arrived[ObjectIdentifier(view)] != nil
        closeReport()
        shownChanged?()
        if !came { words = .words("This server didn't open its report page.", fix: "Try again in a moment.") }
        return true
    }

    /// The page on the screen, pictured before a page goes to the profile's report page and kept for
    /// that page to ask for. A page being shown as it goes there has its picture already.
    private func grab(before url: URL, in webView: WKWebView) async {
        let page = ObjectIdentifier(webView)
        let path = profile.features.screenshot?.reportPath
        switch ReportGrabs.move(from: arrived[page], to: url.path, report: path) {
        case .elsewhere:
            pictured.remove(page)
            grabs.hold(nil, for: page)
        case .within:
            break
        case .opens:
            // A redirect on the way there asks again, so this holds until the page has arrived.
            if pictured.contains(page) { return }
            let source = seen(shown)
            let taking = Task { [weak self] in await self?.taken(of: source) }
            grabs.hold(taking, for: page)
            // The page goes on once it has been pictured as it was.
            _ = await taking.value
        }
    }

    /// The page to picture for a report page while a page button is shown: the button's own, or the
    /// last one shown before it that can be. One that has loaded nothing can't be, nor one at the
    /// report page, nor `opening`, the page the picture is for as it's shown.
    private func seen(_ id: String, by opening: WKWebView? = nil) -> WKWebView? {
        let report = profile.features.screenshot?.reportPath
        for button in [id] + shownBefore.reversed() {
            guard let view = views[button], view !== opening, let at = arrived[ObjectIdentifier(view)],
                  ReportGrabs.move(from: nil, to: at, report: report) != .opens else { continue }
            return view
        }
        return nil
    }

    /// A page's picture, or nil: a page that has loaded nothing has nothing to picture.
    private func taken(of page: WKWebView?) async -> String? {
        guard let page, arrived[ObjectIdentifier(page)] != nil, case let .success(url) = await pngURL(of: page) else { return nil }
        return url
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        arrived[ObjectIdentifier(webView)] = webView.url?.path
        pictured.remove(ObjectIdentifier(webView))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A key refused for something the page asked for doesn't silence the page's next failure.
        keyRefused.remove(ObjectIdentifier(webView))
        if let id = views.first(where: { $0.value === webView })?.key { loaded.insert(id) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        said(error, webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        said(error, webView)
    }

    private func said(_ error: Error, _ webView: WKWebView) {
        let page = ObjectIdentifier(webView)
        // The load a refused key ended was said already, whatever error it ends with.
        if keyRefused.remove(page) != nil {
            pictured.remove(page)
            return
        }
        let e = error as NSError
        // A newer load took this one's place. If it goes to the report page too, the picture is its.
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        pictured.remove(page)
        // A navigation the app cancelled ends this way, and was said already.
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        words = ViewerError.unreachable(error, address: pairing.address, presented: nil, pin: nil)
    }

    // -- WKUIDelegate ---------------------------------------------------------------------------------

    /// A link to a new window, or window.open, opens its page in this one; its navigation is then
    /// decided like any other, so only the server's own pages open. A new window with nothing to
    /// load opens nothing.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.targetFrame == nil, let scheme = navigationAction.request.url?.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        webView.load(navigationAction.request)
        return nil
    }

    // -- icons --------------------------------------------------------------------------------------

    /// The server's own icons, fetched through the pinned key, drawn as templates the bar tints. One
    /// fetched already is kept.
    private func loadIcons() async {
        let named = profile.buttons.map(\.icon) + [profile.reportButton?.icon].compactMap { $0 }
        let paths = Set(named.filter { $0.hasPrefix("/") && icons[$0] == nil })
        for path in paths {
            guard let answer = try? await PairingClient().request(pairing.address, pin: pairing.pin, path: path),
                  answer.0 == 200, answer.1.count <= 64 * 1024, let image = UIImage(data: answer.1) else { continue }
            icons[path] = image.withRenderingMode(.alwaysTemplate)
        }
    }
}

/// A web view the host keeps, shown where SwiftUI puts it.
struct WebPage: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
