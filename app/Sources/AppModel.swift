import Combine
import SwiftUI
import UIKit
import WebKit

/// The app's state: its pairings, the one open and its pages, why a pairing can't open, and what
/// the app said last.
///
/// References: docs/DESIGN.md, section 1
@MainActor
final class AppModel: ObservableObject {
    static let storesToRemoveKey = "viewer.storesToRemove"

    let store: PairingStore
    let stopped = StoppedLog()
    let client: PairingClient
    let finder = Finder()

    /// The open pairing's pages, made and prepared when it's opened, and made again when its
    /// profile changes.
    @Published private(set) var openHost: PageHost?
    /// Why a pairing can't open, said beside it in the list.
    @Published private(set) var problems: [UUID: ViewerError] = [:]
    @Published var words: ViewerError?
    @Published var pairingSheet = false {
        didSet { coverChanged() }
    }
    @Published var settingsSheet = false {
        didSet { coverChanged() }
    }
    /// The photo the open pairing's server is asking the person for now.
    @Published private(set) var capturing: Capture? {
        didSet { coverChanged() }
    }

    /// Said once the pairing sheet has gone: an alert isn't shown while a sheet is going away.
    private var afterPairingSheet: ViewerError?
    private var pairAfterSettings = false
    private var openAfterSettings: UUID?
    /// Work started in the background and not yet done: the start, and removing web data stores.
    private var pending: [UUID: Task<Void, Never>] = [:]

    private let defaults: UserDefaults
    private let asks: Bool
    /// Who asks a server at a start, and how the channel reaches it.
    private let asker: ServerAsking
    private let channelTransport: (Pairing, String, Profile.Features.Channel) -> ChannelTransport
    /// The last asking of a server for its profile, which the next one waits for.
    private var asking: Task<ViewerError?, Never>?
    private var watching: AnyCancellable?
    /// The open pairing's channel and voice, when its profile has both.
    private var channel: Channel?
    /// The mic, open only while a talk button or the mic button is held, and the turn it's sending.
    private let mic = Mic()
    private var talking: TalkSender?
    /// The talk button held now, by its id.
    @Published private(set) var talkingTo: String?
    /// Whether the mic button is held, and whether the app is behind another.
    @Published private(set) var micHeld = false
    private var away = false
    private var voice: VoicePlayer?
    /// Gives the iPad's sound back, once no line has its turn and no mic runs:
    /// `SoundSession.giveBack`, unless a test gives its own.
    var giveBack: () -> Void = SoundSession.giveBack
    /// Whether the person lets the app use the mic: `Mic.allowed`, unless a test gives its own.
    var micAllowed: () async -> Bool = Mic.allowed
    /// When the channel was last told what's shown, and the telling waiting for its second.
    private var stateTold = Date.distantPast
    private var stateLater: Task<Void, Never>?

    /// - Parameters:
    ///   - asks: ask the server what it knows of the device each time a pairing opens.
    ///   - asker: who asks it: the client, unless a test gives its own.
    ///   - channelTransport: how the channel reaches the server, given the pairing, its token and the
    ///     profile's channel: through the pinned key, unless a test gives its own.
    init(store: PairingStore = PairingStore(), defaults: UserDefaults = .standard,
         client: PairingClient = PairingClient(), asks: Bool = true, asker: ServerAsking? = nil,
         channelTransport: ((Pairing, String, Profile.Features.Channel) -> ChannelTransport)? = nil) {
        self.store = store
        self.defaults = defaults
        self.client = client
        self.asks = asks
        self.asker = asker ?? client
        if let channelTransport {
            self.channelTransport = channelTransport
        } else {
            self.channelTransport = { pairing, token, channel in
                PinnedChannelTransport(pairing: pairing, token: token, path: channel.path, waitS: channel.waitS ?? 25)
            }
        }
        watching = store.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        let first = store.current
        store.current = nil
        later {
            if let first, self.openHost == nil { self.open(first) }
            await self.removeLeftoverStores()
        }
    }

    private func later(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        pending[id] = Task {
            await work()
            self.pending[id] = nil
        }
    }

    /// Wait until the work started in the background is done.
    func settled() async {
        while let task = pending.values.first {
            await task.value
        }
    }

    /// Open a pairing: its pages are made and prepared at once, and the server is asked what it
    /// knows of this device and for its newer profile. A pairing that can't open stays in the list,
    /// with why.
    func open(_ id: UUID) {
        open(id, asking: asks)
    }

    private func open(_ id: UUID, asking: Bool) {
        guard let pairing = store.pairing(id) else { return }
        problems[id] = nil
        closeOpen()
        guard let profile = pairing.profile else {
            cannotOpen(id, .words("This pairing's saved profile can't be read.", fix: "Forget it, and pair again."))
            return
        }
        guard let token = store.token(for: id) else {
            cannotOpen(id, .words("This iPad doesn't hold this pairing's token, as after a backup restored to another iPad.",
                                  fix: "Pair again, with the code the server shows."))
            return
        }
        store.current = id
        let host = PageHost(pairing: pairing, profile: profile, token: token, stopped: stopped)
        host.shownChanged = { [weak self] in self?.tellState() }
        openHost = host
        micHeld = false
        tellPages()
        host.start()
        startChannel(pairing, profile: profile, token: token)
        if asking {
            ask(pairing, token: token)
        }
    }

    /// The app came back to the foreground: the open pairing's server is asked again, as at a start.
    func cameForward() {
        away = false
        tellPages()
        guard let pairing = openHost?.pairing, let token = store.token(for: pairing.id) else { return }
        channel?.start()
        ask(pairing, token: token)
    }

    /// The app went to the background: the channel stops asking until it's in front again.
    func wentAway() {
        away = true
        micHeld = false
        tellPages()
        talkReleased()
        channel?.stop()
    }

    /// Whether the speaker switch is on for a pairing: on until the person turns it off.
    func speakerOn(_ id: UUID) -> Bool {
        defaults.object(forKey: "viewer.speaker.\(id.uuidString)") as? Bool ?? true
    }

    /// Turn the speaker switch on or off for a pairing. Only the person does: no command changes it.
    func setSpeaker(_ on: Bool, for id: UUID) {
        objectWillChange.send()
        defaults.set(on, forKey: "viewer.speaker.\(id.uuidString)")
        if openHost?.pairing.id == id { tellState() }
    }

    /// The mic button's mode for a pairing: the one the person chose, else the profile's first.
    /// Nil when the profile has no mic, or offers no mode this app gives.
    func micMode(_ id: UUID, profile: Profile) -> MicMode? {
        let offered = MicMode.offered(profile)
        if let kept = defaults.string(forKey: "viewer.mic.\(id.uuidString)").flatMap(MicMode.init(rawValue:)),
           offered.contains(kept) {
            return kept
        }
        return MicMode.first(profile)
    }

    /// The mic button as it is for a pairing, or nil when its profile has none. An open mic the person
    /// hasn't chosen starts muted: only the person's press opens the mic.
    func micButton(_ id: UUID, profile: Profile) -> MicButton? {
        guard let mode = micMode(id, profile: profile) else { return nil }
        let muted = defaults.object(forKey: "viewer.mic-muted.\(id.uuidString)") as? Bool ?? true
        return MicButton(mode: mode, held: micHeld && openHost?.pairing.id == id, openMuted: muted, inFront: !away)
    }

    /// The person chose the mic's mode for a pairing, open mic unmuted. No command changes it.
    func setMicMode(_ mode: MicMode, for id: UUID) {
        objectWillChange.send()
        defaults.set(mode.rawValue, forKey: "viewer.mic.\(id.uuidString)")
        defaults.set(mode != .open, forKey: "viewer.mic-muted.\(id.uuidString)")
        guard openHost?.pairing.id == id else { return }
        if micHeld { talkReleased() }
        micHeld = false
        tellPages()
        tellState()
    }

    /// The person holds the mic button, or lets it go. Only push to talk is held. With a talk path,
    /// each hold is a turn there; without one, the page shown hears it.
    func holdMic(_ down: Bool) {
        guard let host = openHost, micMode(host.pairing.id, profile: host.profile) == .ptt else { return }
        if let target = host.profile.micTarget {
            if !down {
                if micHeld { talkReleased() }
            } else if !away, !micHeld {
                micHeld = startTurn(to: target)
            }
            return
        }
        micHeld = down && !away
        tellPages()
    }

    /// The person tapped the mic button in open mic: it's muted, or live again.
    func tapMic() {
        guard let host = openHost, let button = micButton(host.pairing.id, profile: host.profile),
              button.mode == .open else { return }
        objectWillChange.send()
        defaults.set(!button.openMuted, forKey: "viewer.mic-muted.\(host.pairing.id.uuidString)")
        tellPages()
    }

    /// Tells the open pairing's pages the mic button's state. Under one of the app's own screens, the
    /// page isn't seen.
    private func tellPages() {
        guard let host = openHost, let button = micButton(host.pairing.id, profile: host.profile) else { return }
        host.mic = covered ? button.unseen : button
    }

    /// Whether one of the app's own screens is over the page.
    private var covered: Bool { settingsSheet || pairingSheet || capturing != nil }

    /// One of the app's own screens came over the page, or went. A press the page heard ends with it,
    /// and a turn on the talk path goes on.
    private func coverChanged() {
        if covered, openHost?.profile.micTarget == nil { micHeld = false }
        tellPages()
    }

    /// What the open pairing shows now, as the channel's `state` event.
    func shownState() -> [String: Any]? {
        guard let host = openHost else { return nil }
        return Channel.state(button: host.shown, url: host.path(of: host.shown), overlay: host.reportPath,
                             view: host.viewing != nil ? "image" : nil,
                             foreground: UIApplication.shared.applicationState != .background,
                             mic: micMode(host.pairing.id, profile: host.profile),
                             speakerOn: host.profile.features.voice != nil ? speakerOn(host.pairing.id) : nil)
    }

    /// Tells the open pairing's channel what's shown, at most once a second: a change within the
    /// second is told at its end, once.
    func tellState() {
        guard let channel, stateLater == nil else { return }
        let wait = max(0, 1 - Date().timeIntervalSince(stateTold))
        stateLater = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard let self else { return }
            self.stateLater = nil
            guard self.channel === channel, let state = self.shownState() else { return }
            self.stateTold = Date()
            await channel.tell(state)
        }
    }

    /// The channel, for a profile that has it: the page commands, and the screenshot's, the
    /// photo's and the voice's when the profile has those too.
    private func startChannel(_ pairing: Pairing, profile: Profile, token: String) {
        guard let feature = profile.features.channel else { return }
        let host: @MainActor () -> PageHost? = { [weak self] in
            self?.openHost?.pairing.id == pairing.id ? self?.openHost : nil
        }
        var doers = AppModel.pageDoers(host: host, asked: { [weak self] in
            guard let self else { return .words("This pairing's pages are closed.", fix: nil) }
            return await self.refresh(pairing, token: token)
        }, shownChanged: { [weak self] in self?.tellState() })
        let inFront: @MainActor () -> Bool = { UIApplication.shared.applicationState != .background }
        let covered: @MainActor () -> Bool = { [weak self] in
            self?.covered == true
        }
        doers["note"] = AppModel.noteDoer(host: host, inFront: inFront, covered: covered)
        let shownChanged: @MainActor () -> Void = { [weak self] in self?.tellState() }
        doers["view"] = AppModel.viewDoer(host: host, inFront: inFront, covered: covered, shownChanged: shownChanged,
                                          fetch: Picture.fetcher(client, pairing, token: token))
        doers["close_view"] = AppModel.closeViewDoer(host: host, shownChanged: shownChanged)
        if profile.features.screenshot != nil {
            doers["screenshot"] = AppModel.screenshotDoer(host: host, inFront: inFront, covered: covered)
        }
        if let feature = profile.features.capture {
            let send = Capture.sender(client, pairing, token: token, upload: feature.upload)
            let most = (feature.maxMb ?? Capture.defaultMb) * 1_000_000
            doers["capture"] = AppModel.captureDoer(host: host, inFront: inFront, covered: covered,
                                                    camera: { Camera.unavailable() },
                                                    asking: { [weak self] in self?.capturing != nil }) { [weak self] prompt, caption in
                let capture = Capture(prompt: prompt, caption: caption, maxBytes: most, send: send)
                self?.capturing = capture
                let outcome = await capture.answered()
                if self?.capturing === capture { self?.capturing = nil }
                return outcome
            }
        }
        if profile.features.playsVoice {
            let client = client
            let voice = VoicePlayer(fetch: { line in
                var client = client
                client.timeout = line.wait
                let (status, data) = try await client.request(pairing.address, pin: pairing.pin, path: line.audio, token: token)
                guard status == 200 else { throw ViewerError.refusal(data, status: status) }
                return data
            }, speakerOn: { [weak self] in self?.speakerOn(pairing.id) ?? true },
               micRunning: { [weak self] in self?.mic.running ?? false }, giveBack: giveBack)
            doers.merge(voice.doers) { _, voices in voices }
            self.voice = voice
        }
        let transport = channelTransport(pairing, token, feature)
        let channel = Channel(transport: transport, doers: doers, state: { [weak self] in self?.shownState() },
                              unpaired: { [weak self] e in
            self?.cannotOpen(pairing.id, .words("\(pairing.name) no longer knows this device: \(e.words)",
                                                fix: "Pair again, with the code the server shows."))
        })
        self.channel = channel
        channel.start()
    }

    /// The channel's page commands: `show` and `reload` on the open pairing's pages, and `profile`,
    /// which asks the server again as at a start. Each is answered in words when it can't be done.
    static func pageDoers(host: @escaping @MainActor () -> PageHost?,
                          asked: @escaping @MainActor () async -> ViewerError?,
                          shownChanged: @escaping @MainActor () -> Void) -> [String: Channel.Doer] {
        let closed = ChannelOutcome.refused("This pairing's pages are closed.", fix: nil)
        return [
            "show": { c in
                guard let button = c.args["button"] as? String else {
                    return .refused("The show names no page button.", fix: nil)
                }
                guard c.args["path"] == nil || c.args["path"] is String else {
                    return .refused("The show's path isn't a path on this server.", fix: nil)
                }
                guard let pages = host() else { return closed }
                switch pages.show(button, path: c.args["path"] as? String) {
                case let .success(url):
                    shownChanged()
                    return .done(["button": button, "url": url])
                case let .failure(e):
                    return .refused(e.words, fix: e.fix)
                }
            },
            "reload": { c in
                guard c.args["button"] == nil || c.args["button"] is String else {
                    return .refused("The reload's button isn't a page button's name.", fix: nil)
                }
                guard let pages = host() else { return closed }
                if let e = pages.loadAgain(c.args["button"] as? String) { return .refused(e.words, fix: e.fix) }
                return .done(nil)
            },
            "profile": { _ in
                if let e = await asked() { return .refused(e.words, fix: e.fix) }
                return .done(nil)
            },
        ]
    }

    /// The channel's `screenshot`: the shown page alone. An app in the background shows nothing, and
    /// one with its own screen open over the page shows that, which no server is given a picture of.
    static func screenshotDoer(host: @escaping @MainActor () -> PageHost?,
                               inFront: @escaping @MainActor () -> Bool,
                               covered: @escaping @MainActor () -> Bool) -> Channel.Doer {
        { c in
            var side = Screenshot.defaultSide
            if let asked = c.args["max_px"] {
                guard let asked = asked as? Int, Screenshot.sides.contains(asked) else {
                    return .refused("The screenshot's max_px isn't a whole number from \(Screenshot.sides.lowerBound) "
                                    + "to \(Screenshot.sides.upperBound).", fix: nil)
                }
                side = asked
            }
            switch seen(host: host, inFront: inFront, covered: covered) {
            case let .failure(e):
                return .refused(e.words, fix: e.fix)
            case let .success(pages):
                guard pages.viewing == nil else {
                    return .refused("A picture is open over the page.", fix: "Close it with close_view, or on the device.")
                }
                switch await pages.screenshot(side: side) {
                case let .success(shot): return .done(shot.data)
                case let .failure(e): return .refused(e.words, fix: e.fix)
                }
            }
        }
    }

    /// The channel's `note`: done once it's over a page the person can see, so a note is never said
    /// to be shown behind the app's own screen or in the background.
    static func noteDoer(host: @escaping @MainActor () -> PageHost?,
                         inFront: @escaping @MainActor () -> Bool,
                         covered: @escaping @MainActor () -> Bool) -> Channel.Doer {
        { c in
            switch Note.read(c.args) {
            case let .failure(e):
                return .refused(e.words, fix: e.fix)
            case let .success(asked):
                switch seen(host: host, inFront: inFront, covered: covered) {
                case let .failure(e):
                    return .refused(e.words, fix: e.fix)
                case let .success(pages):
                    pages.post(asked.text, seconds: asked.seconds)
                    return .done(nil)
                }
            }
        }
    }

    /// The channel's `view`, for a picture: done once it's over a page the person can see. One that
    /// can't be fetched or read, or that another took the place of on its way, is refused in words,
    /// and the picture before it stays.
    static func viewDoer(host: @escaping @MainActor () -> PageHost?,
                         inFront: @escaping @MainActor () -> Bool,
                         covered: @escaping @MainActor () -> Bool,
                         shownChanged: @escaping @MainActor () -> Void,
                         fetch: @escaping Picture.Fetch) -> Channel.Doer {
        { c in
            do {
                let asked = try Picture.read(c.args).get()
                let pages = try seen(host: host, inFront: inFront, covered: covered).get()
                let turn = pages.pictureAsked()
                let data = try await fetch(asked.path)
                guard let image = await Task.detached(operation: { Picture.decode(data) }).value else {
                    return .refused("What the server gave isn't a picture this app can read.", fix: nil)
                }
                // The person may have opened another screen, or left, while it was fetched.
                let now = try seen(host: host, inFront: inFront, covered: covered).get()
                guard now === pages, pages.show(Picture(image: image, title: asked.title), turn: turn) else {
                    return .refused("The picture was closed, or another asked for, before it came.", fix: nil)
                }
                shownChanged()
                return .done(nil)
            } catch let e as ViewerError {
                return .refused(e.words, fix: e.fix)
            } catch {
                return .refused("The picture couldn't be fetched: \(error.localizedDescription)", fix: nil)
            }
        }
    }

    /// The channel's `close_view`: the picture goes, and one still being fetched isn't shown.
    static func closeViewDoer(host: @escaping @MainActor () -> PageHost?,
                              shownChanged: @escaping @MainActor () -> Void) -> Channel.Doer {
        { _ in
            guard let pages = host() else { return .refused("This pairing's pages are closed.", fix: nil) }
            pages.closePicture()
            shownChanged()
            return .done(nil)
        }
    }

    /// The channel's `capture`: the person is asked, one asking at a time, over a page they can see
    /// and only where there's a camera. `ask` shows the prompt, and waits for what it comes to.
    static func captureDoer(host: @escaping @MainActor () -> PageHost?,
                            inFront: @escaping @MainActor () -> Bool,
                            covered: @escaping @MainActor () -> Bool,
                            camera: @escaping @MainActor () -> ViewerError?,
                            asking: @escaping @MainActor () -> Bool,
                            ask: @escaping @MainActor (String, String?) async -> ChannelOutcome) -> Channel.Doer {
        { c in
            switch Capture.read(c.args) {
            case let .failure(e):
                return .refused(e.words, fix: e.fix)
            case let .success(asked):
                guard !asking() else {
                    return .refused("The person is already being asked for a photo.", fix: "Wait for that one.")
                }
                if case let .failure(e) = seen(host: host, inFront: inFront, covered: covered) {
                    return .refused(e.words, fix: e.fix)
                }
                if let e = camera() { return .refused(e.words, fix: e.fix) }
                return await ask(asked.prompt, asked.caption)
            }
        }
    }

    /// The open pairing's pages, when the person can see them now, or why not.
    private static func seen(host: @MainActor () -> PageHost?, inFront: @MainActor () -> Bool,
                             covered: @MainActor () -> Bool) -> Result<PageHost, ViewerError> {
        guard inFront() else {
            return .failure(.words("The app is in the background, so it shows nothing now.", fix: "Open the app on the device."))
        }
        guard let pages = host() else { return .failure(.words("This pairing's pages are closed.", fix: nil)) }
        guard !covered() else {
            return .failure(.words("The app's own screen is open over the page.", fix: "Close it on the device."))
        }
        return .success(pages)
    }

    // -- the talk path -----------------------------------------------------------------------------

    /// The person pressed a talk button.
    func talkPressed(_ button: Profile.Button) {
        guard case let .talk(target, _) = button.kind, startTurn(to: target) else { return }
        talkingTo = button.id
    }

    /// The mic opens, and the turn goes to the server as it's said. False when another turn is going,
    /// or there's nowhere to send one.
    private func startTurn(to target: String) -> Bool {
        guard talking == nil, let host = openHost,
              let path = host.profile.features.talk?.path, let token = store.token(for: host.pairing.id)
        else { return false }
        let pairing = host.pairing
        let client = client
        let sender = TalkSender(path: path, target: target) { query, body in
            try await client.request(pairing.address, pin: pairing.pin, method: "POST", path: query,
                                     token: token, body: body)
        }
        talking = sender
        Task { [weak self] in
            guard let ask = self?.micAllowed else { return }
            let allowed = await ask()
            guard let self, self.talking === sender else { return }
            guard allowed else {
                self.talkStopped(.words("This app isn't allowed to use the mic.",
                                        fix: "Allow it in the iPad's Settings, under this app."))
                return
            }
            do {
                try self.mic.start { [weak sender] pcm in sender?.take(pcm) }
            } catch let e as ViewerError {
                self.talkStopped(e)
            } catch {
                self.talkStopped(.words("This iPad's mic wouldn't start.", fix: nil))
            }
        }
        return true
    }

    /// The person let go: the mic closes, and the turn's last part is sent. A turn the server ended
    /// is said in its words.
    func talkReleased() {
        guard let sender = talking else { return }
        closeMic()
        talking = nil
        talkingTo = nil
        micHeld = false
        Task { [weak self] in
            if case let .ended(why) = await sender.finish() {
                self?.openHost?.words = .words(why, fix: nil)
            }
        }
    }

    /// The mic closes, and with no line having its turn, the iPad's sound is given back.
    private func closeMic() {
        mic.close()
        if let voice { voice.micClosed() } else { giveBack() }
    }

    private func talkStopped(_ why: ViewerError) {
        closeMic()
        talking = nil
        talkingTo = nil
        micHeld = false
        openHost?.words = why
    }

    /// Go back to the list of pairings.
    func showList() {
        closeOpen()
        store.current = nil
    }

    private func cannotOpen(_ id: UUID, _ why: ViewerError) {
        problems[id] = why
        if openHost?.pairing.id == id || openHost == nil {
            closeOpen()
            store.current = nil
        }
    }

    private func closeOpen() {
        stateLater?.cancel()
        stateLater = nil
        closeMic()
        talking = nil
        talkingTo = nil
        if let channel { Task { await channel.farewell() } }
        channel = nil
        voice?.stop()
        voice = nil
        capturing?.close()
        capturing = nil
        openHost?.close()
        openHost = nil
        micHeld = false
        settingsSheet = false
    }

    // -- the sheets ---------------------------------------------------------------------------------

    /// Pair with another server. From Settings, Settings goes away first, then the pairing sheet comes.
    func pairAnother() {
        if settingsSheet {
            pairAfterSettings = true
            settingsSheet = false
        } else {
            pairingSheet = true
        }
    }

    /// Switch to another pairing. From Settings, Settings goes away first, then the pairing opens.
    func switchTo(_ id: UUID) {
        if openHost?.pairing.id == id {
            settingsSheet = false
        } else if settingsSheet {
            openAfterSettings = id
            settingsSheet = false
        } else {
            open(id)
        }
    }

    /// Settings has gone away.
    func settingsGone() {
        if pairAfterSettings {
            pairAfterSettings = false
            pairingSheet = true
        }
        if let id = openAfterSettings {
            openAfterSettings = nil
            open(id)
        }
    }

    /// The pairing sheet has gone away.
    func pairingSheetGone() {
        if let said = afterPairingSheet {
            afterPairingSheet = nil
            words = said
        }
    }

    private func isOpen(_ pairing: Pairing) -> Bool {
        openHost?.pairing.id == pairing.id
    }

    /// Ask the server what it knows of this device, then for its profile, holding the revision the
    /// app has. A pairing kept without its user takes the user the server names. A newer profile is kept, and the open pages take it: the bar is rebuilt and only the
    /// pages that changed load again, or the pages are made again when its features changed. A
    /// server that no longer knows the device closes the pairing, with why. A server that can't be
    /// reached is said by the pages themselves.
    private func ask(_ pairing: Pairing, token: String) {
        Task { _ = await refresh(pairing, token: token) }
    }

    /// Asks as `ask` says, one asking at a time, so two never both take the same newer profile.
    /// Why it couldn't, or nil.
    func refresh(_ pairing: Pairing, token: String) async -> ViewerError? {
        let before = asking
        let this = Task { () -> ViewerError? in
            _ = await before?.value
            return await self.askNow(pairing, token: token)
        }
        asking = this
        return await this.value
    }

    private func askNow(_ pairing: Pairing, token: String) async -> ViewerError? {
        do {
            let me = try await asker.me(pairing, token: token)
            if let user = PairingClient.user(of: me["device"]) { store.learn(user, for: pairing.id) }
            let held = store.pairing(pairing.id)?.profile
            guard let json = try await asker.profile(pairing, token: token, holding: held?.revision) else { return nil }
            // Compared as profiles: the same profile can be written with its keys in another order.
            let newer = try Profile.decode(json)
            if newer != held {
                store.update(pairing.id, profileJSON: json)
                if let host = openHost, host.pairing.id == pairing.id, let kept = store.pairing(pairing.id) {
                    if !host.take(newer, from: kept) { open(pairing.id, asking: false) }
                }
            }
            return nil
        } catch let e as ViewerError where e.unpaired {
            cannotOpen(pairing.id, .words("\(pairing.name) no longer knows this device: \(e.words)",
                                          fix: "Pair again, with the code the server shows."))
            return e
        } catch let e as ViewerError {
            if case .refused = e, isOpen(pairing) {
                words = .words("\(pairing.name): \(e.words)", fix: e.fix)
            }
            return e
        } catch {
            return .words("\(pairing.name)'s profile couldn't be read: \(error.localizedDescription)", fix: nil)
        }
    }

    /// Pair with a server by its name (or name:port) and the code its screen shows. A name that a
    /// Bonjour advertisement names takes its address and port.
    func pair(typed: String, code: String) async -> ViewerError? {
        guard let digits = PairingCode.digits(code) else {
            return .words("Type the 6-digit code the server shows beside its name.", fix: nil)
        }
        let address: ServerAddress
        if let found = finder.address(for: typed) {
            address = found
        } else {
            switch ServerAddress.parse(typed) {
            case let .success(a): address = a
            case let .failure(e): return e
            }
        }
        do {
            let (pairing, token) = try await client.pair(address, code: digits, deviceName: UIDevice.current.name)
            return keep(pairing, token: token)
        } catch let e as ViewerError {
            return e
        } catch {
            return .words(error.localizedDescription, fix: nil)
        }
    }

    /// Keep a pairing that's proven, open it, and say so when it took the place of another key.
    func keep(_ pairing: Pairing, token: String) -> ViewerError? {
        let kept: PairingStore.Kept
        do {
            kept = try store.add(pairing, token: token)
        } catch let e as ViewerError {
            return e
        } catch {
            return .words(error.localizedDescription, fix: nil)
        }
        for replaced in kept.replaced where replaced.storeId != kept.pairing.storeId {
            if openHost?.pairing.id == replaced.id { closeOpen() }
            problems[replaced.id] = nil
            markForRemoval(replaced.storeId)
            later { await self.removeStore(replaced.storeId, ruleIdentifier: Origin.ruleIdentifier(replaced)) }
        }
        let fromSheet = pairingSheet
        pairingSheet = false
        open(kept.pairing.id)
        let gone = kept.keyChangedFrom
        if let old = gone.first {
            let place = gone.count == 1 ? "that pairing's place" : "the place of all \(gone.count) pairings there"
            let said = ViewerError.words("The server at \(old.address.shown) presents another key than when \(old.name) "
                                         + "was paired with it, so \(kept.pairing.name) took \(place).",
                                         fix: "If you didn't expect the server to change, forget \(kept.pairing.name).")
            if fromSheet { afterPairingSheet = said } else { words = said }
        }
        return nil
    }

    /// Forget a pairing: its pages are taken down, then its token, its record, its content rules
    /// and its web data store go.
    func forget(_ id: UUID) {
        guard let pairing = store.pairing(id) else { return }
        if openHost?.pairing.id == id {
            closeOpen()
        }
        problems[id] = nil
        store.forget(id)
        markForRemoval(pairing.storeId)
        later {
            await self.removeStore(pairing.storeId, ruleIdentifier: Origin.ruleIdentifier(pairing))
        }
        if openHost == nil, let left = store.current {
            open(left)
        }
    }

    // -- web data stores to remove ------------------------------------------------------------------

    /// Remove a web data store, and its content rules. WebKit refuses while the store is still in
    /// use, so it's tried again for a few seconds. One that can't be removed is kept on a list, tried
    /// again at the next start, and said in words.
    func removeStore(_ storeId: UUID, ruleIdentifier: String) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            WKContentRuleListStore.default().removeContentRuleList(forIdentifier: ruleIdentifier) { _ in
                done.resume()
            }
        }
        markForRemoval(storeId)
        for attempt in 0..<8 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            }
            if await AppModel.removeDataStore(storeId) {
                unmark(storeId)
                return
            }
            if !(await AppModel.dataStoreIds().contains(storeId)) {
                unmark(storeId)
                return
            }
        }
        words = .words("A forgotten pairing's cookies and page data couldn't be removed from this iPad yet.",
                       fix: "The app tries again the next time it starts.")
    }

    private func removeLeftoverStores() async {
        let ids = defaults.stringArray(forKey: AppModel.storesToRemoveKey)?.compactMap(UUID.init(uuidString:)) ?? []
        for storeId in ids {
            await removeStore(storeId, ruleIdentifier: "viewer-\(storeId.uuidString)")
        }
    }

    private func markForRemoval(_ storeId: UUID) {
        var ids = defaults.stringArray(forKey: AppModel.storesToRemoveKey) ?? []
        if !ids.contains(storeId.uuidString) {
            ids.append(storeId.uuidString)
            defaults.set(ids, forKey: AppModel.storesToRemoveKey)
        }
    }

    private func unmark(_ storeId: UUID) {
        let ids = (defaults.stringArray(forKey: AppModel.storesToRemoveKey) ?? []).filter { $0 != storeId.uuidString }
        defaults.set(ids, forKey: AppModel.storesToRemoveKey)
    }

    static func removeDataStore(_ storeId: UUID) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            WKWebsiteDataStore.remove(forIdentifier: storeId) { error in
                done.resume(returning: error == nil)
            }
        }
    }

    static func dataStoreIds() async -> [UUID] {
        await withCheckedContinuation { (done: CheckedContinuation<[UUID], Never>) in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { ids in
                done.resume(returning: ids)
            }
        }
    }
}
