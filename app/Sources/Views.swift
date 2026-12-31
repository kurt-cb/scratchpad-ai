import SwiftUI
import UIKit
import VisionKit
import WebKit

/// What the app shows: the pairing screen when it holds none, the chooser when it holds several
/// and none is open, else the open pairing's pages.
struct RootView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    /// Whether the app has been in the background since it was last in front.
    @State private var wasAway = false

    private var store: PairingStore { model.store }

    var body: some View {
        Group {
            if store.pairings.isEmpty {
                PairView(model: model, finder: model.finder)
            } else if let host = model.openHost {
                ServerView(model: model, host: host)
                    .id(ObjectIdentifier(host))
            } else {
                ChooserView(model: model, store: model.store)
            }
        }
        .sheet(isPresented: $model.pairingSheet, onDismiss: { model.pairingSheetGone() }) {
            PairView(model: model, finder: model.finder)
        }
        .alert(model.words?.words ?? "", isPresented: Binding(get: { model.words != nil }, set: { if !$0 { model.words = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.words?.fix ?? "")
        }
        .onChange(of: phase) { _, now in
            if now == .background {
                wasAway = true
                model.wentAway()
            } else if now == .active, wasAway {
                wasAway = false
                model.cameForward()
            }
        }
    }
}

/// The pairings this app holds, to choose one.
struct ChooserView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: PairingStore

    var body: some View {
        NavigationStack {
            List {
                Section("Open a server") {
                    ForEach(store.pairings) { pairing in
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                model.open(pairing.id)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(pairing.name).font(.headline)
                                    Text(pairing.detail).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("open-" + pairing.address.shown + (pairing.user.map { "-" + $0 } ?? ""))
                            if let problem = model.problems[pairing.id] {
                                Text(problem.words).font(.callout).foregroundStyle(.red)
                                if let fix = problem.fix { Text(fix).font(.callout) }
                                HStack {
                                    Button("Pair again") { model.pairingSheet = true }
                                    Button("Forget", role: .destructive) { model.forget(pairing.id) }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .swipeActions {
                            Button("Forget", role: .destructive) { model.forget(pairing.id) }
                        }
                    }
                }
                Section {
                    Button("Pair with another server") { model.pairingSheet = true }
                }
            }
            .navigationTitle("Servers")
        }
    }
}

/// Pairing: the server's name and the code its screen shows, typed or scanned.
struct PairView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var finder: Finder
    @State private var name = ""
    @State private var code = ""
    @State private var busy = false
    @State private var said: ViewerError?
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("The server's name, as its screen shows it", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("pair-name")
                    TextField("The 6-digit code beside it", text: $code)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("pair-code")
                } footer: {
                    Text("The server's screen shows its name and a code. Type both, or scan them.")
                }
                if finder.localNetworkRefused {
                    Section {
                        Text("This app isn't allowed to reach devices on your network, so it can't reach a server here.")
                            .foregroundStyle(.red)
                        Button("Allow it in Settings, under Privacy & Security, Local Network") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                } else if !finder.found.isEmpty {
                    Section("Found on this network") {
                        ForEach(finder.found) { server in
                            Button {
                                if let address = server.address { name = address.shown }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(server.name)
                                    Text(server.address?.shown ?? server.unusable ?? "finding its address…")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .disabled(server.address == nil)
                        }
                    }
                }
                if let said {
                    Section {
                        Text(said.words).foregroundStyle(.red)
                        if let fix = said.fix { Text(fix) }
                    }
                }
                Section {
                    Button(busy ? "Pairing…" : "Pair") {
                        busy = true
                        Task {
                            said = await model.pair(typed: name, code: code)
                            busy = false
                        }
                    }
                    .disabled(busy || name.isEmpty || code.isEmpty)
                    .accessibilityIdentifier("pair")
                    if Scanner.supported {
                        Button("Scan the server's code") {
                            if Scanner.available {
                                scanning = true
                            } else {
                                said = .words("The camera isn't available to this app.",
                                              fix: "Allow it in Settings, under Privacy & Security, Camera, or type the name and code.")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pair with a server")
            .onAppear { finder.start() }
            .onDisappear { finder.stop() }
            .sheet(isPresented: $scanning) {
                Scanner { result in
                    scanning = false
                    switch result {
                    case let .success(text):
                        if let found = ServerAddress.parseCode(text) {
                            name = found.0.shown
                            code = found.1
                        } else {
                            said = .words("That code isn't a server's: it should be its name and 6 digits.", fix: nil)
                        }
                    case let .failure(e):
                        said = e
                    }
                }
            }
        }
    }
}

/// The camera, reading a QR's text, or why it couldn't.
struct Scanner: UIViewControllerRepresentable {
    let found: (Result<String, ViewerError>) -> Void

    @MainActor static var supported: Bool {
        DataScannerViewController.isSupported
    }

    @MainActor static var available: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                qualityLevel: .balanced, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            let found = self.found
            DispatchQueue.main.async {
                found(.failure(.words("The camera couldn't start: \(error.localizedDescription)",
                                      fix: "Type the name and code instead.")))
            }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(found: found)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (Result<String, ViewerError>) -> Void
        private var done = false

        init(found: @escaping (Result<String, ViewerError>) -> Void) {
            self.found = found
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for item in addedItems {
                if case let .barcode(code) = item, let text = code.payloadStringValue, !done {
                    done = true
                    found(.success(text))
                }
            }
        }
    }
}

/// One pairing open: its pages, kept alive, and the bar of its buttons.
struct ServerView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var host: PageHost
    /// The talk button under the finger now: one press is one turn, however the finger moves, and
    /// the turn ends when the press does, a press the system cancels included.
    @GestureState private var pressing: String?
    /// Whether the mic button is under the finger now.
    @GestureState private var pressingMic = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(host.opened, id: \.self) { id in
                    if let view = host.view(id) {
                        WebPage(view: view)
                            .opacity(id == host.shown ? 1 : 0)
                            .allowsHitTesting(id == host.shown)
                    }
                }
            }
            .accessibilityHidden(host.viewing != nil || host.reporting != nil)
            .overlay {
                if let report = host.reporting {
                    reportPage(report)
                }
            }
            .overlay {
                if let picture = host.viewing {
                    PictureView(picture: picture) {
                        host.closePicture()
                        model.tellState()
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let note = host.note {
                    NoteView(note: note) { host.dismissNote() }
                }
            }
            bar
        }
        .overlay {
            if let capture = model.capturing {
                CaptureView(capture: capture, server: host.pairing.name)
            }
        }
        .sheet(isPresented: $model.settingsSheet, onDismiss: { model.settingsGone() }) {
            SettingsView(model: model, store: model.store, stopped: model.stopped, host: host)
        }
        .alert(host.words?.words ?? "", isPresented: Binding(get: { host.words != nil }, set: { if !$0 { host.words = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(host.words?.fix ?? "")
        }
    }

    /// The report page over the pages, under a line that closes it.
    private func reportPage(_ report: WKWebView) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(host.profile.reportButton?.label ?? "").font(.headline)
                Spacer()
                Button("Close") {
                    host.closeReport()
                    model.tellState()
                }
                .frame(minWidth: 64, minHeight: 44)
                .accessibilityIdentifier("report-close")
            }
            .padding(.horizontal, 16)
            .foregroundStyle(tint)
            .background(Color(hex: host.profile.theme?.bar) ?? Color(.secondarySystemBackground))
            WebPage(view: report).id(ObjectIdentifier(report))
        }
    }

    private var tint: Color { Color(hex: host.profile.theme?.text) ?? .primary }
    private var accent: Color { Color(hex: host.profile.theme?.accent) ?? .accentColor }

    /// A talk button: held, or pressed once to start and again to end, as the profile says.
    @ViewBuilder
    private func talkButton(_ button: Profile.Button) -> some View {
        let held = model.talkingTo == button.id
        let label = VStack(spacing: 2) {
            icon(button.icon)
            Text(button.label).font(.caption)
        }
        .frame(minWidth: 64, minHeight: 44)
        .foregroundStyle(held ? accent : tint)
        if button.holds {
            label
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, now, _ in now = button.id })
                .onChange(of: pressing == button.id) { _, down in
                    if down {
                        model.talkPressed(button)
                    } else if model.talkingTo == button.id {
                        model.talkReleased()
                    }
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("talk-\(button.id)")
                .accessibilityValue(held ? "Talking" : "")
        } else {
            Button {
                if held { model.talkReleased() } else { model.talkPressed(button) }
            } label: { label }
                .accessibilityIdentifier("talk-\(button.id)")
                .accessibilityValue(held ? "Talking" : "")
        }
    }

    /// The mic button, by its mode: held for push to talk, tapped to mute an open mic and back, and
    /// when muted, tapped for the modes. The arrow beside it opens the modes in any mode.
    @ViewBuilder
    private func micButton(_ mic: MicButton) -> some View {
        let face = VStack(spacing: 2) {
            Image(systemName: mic.icon)
            Text(mic.label).font(.caption).lineLimit(1)
        }
        .frame(minWidth: 64, minHeight: 44)
        .foregroundStyle(mic.live ? accent : tint)
        HStack(spacing: 0) {
            switch mic.mode {
            case .mute:
                Menu { micModes } label: { face }
                    .accessibilityIdentifier("mic")
                    .accessibilityValue(mic.label)
            case .ptt:
                face
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).updating($pressingMic) { _, now, _ in now = true })
                    .onChange(of: pressingMic) { _, down in model.holdMic(down) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("mic")
                    .accessibilityValue(mic.live ? "Talking" : "")
            case .open:
                Button { model.tapMic() } label: { face }
                    .accessibilityIdentifier("mic")
                    .accessibilityValue(mic.live ? "On" : "Muted")
            }
            if mic.mode != .mute {
                Menu { micModes } label: {
                    Image(systemName: "chevron.up")
                        .frame(minWidth: 44, minHeight: 44)
                        .foregroundStyle(tint)
                }
                .accessibilityIdentifier("mic-modes")
                .accessibilityLabel("Mic modes")
            }
        }
    }

    private var micModes: some View {
        ForEach(MicMode.offered(host.profile), id: \.self) { choice in
            Button {
                model.setMicMode(choice, for: host.pairing.id)
            } label: {
                Label(choice.label, systemImage: choice.icon)
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 4) {
            ForEach(host.profile.pages) { button in
                Button {
                    host.show(button.id)
                    model.tellState()
                } label: {
                    VStack(spacing: 2) {
                        icon(button.icon)
                        Text(button.label).font(.caption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(button.id == host.shown ? accent : tint)
                }
                .accessibilityIdentifier("button-\(button.id)")
            }
            if let button = host.profile.reportButton {
                Button {
                    host.report()
                    model.tellState()
                } label: {
                    VStack(spacing: 2) {
                        icon(button.icon)
                        Text(button.label).font(.caption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(host.reporting != nil ? accent : tint)
                }
                .accessibilityIdentifier("report")
            }
            ForEach(host.profile.talks) { button in
                talkButton(button)
            }
            if let mic = model.micButton(host.pairing.id, profile: host.profile) {
                micButton(mic)
            }
            if host.profile.features.voice != nil {
                let on = model.speakerOn(host.pairing.id)
                Button {
                    model.setSpeaker(!on, for: host.pairing.id)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: on ? "speaker.wave.2" : "speaker.slash")
                        Text("Speaker").font(.caption)
                    }
                    .frame(minWidth: 64, minHeight: 44)
                    .foregroundStyle(tint)
                }
                .accessibilityIdentifier("speaker")
                .accessibilityValue(on ? "On" : "Off")
            }
            if model.store.pairings.count > 1 {
                Button {
                    model.showList()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.left.arrow.right")
                        Text("Switch").font(.caption)
                    }
                    .frame(minWidth: 64, minHeight: 44)
                    .foregroundStyle(tint)
                }
                .accessibilityIdentifier("switch")
            }
            Button {
                model.settingsSheet = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "gearshape")
                    Text("Settings").font(.caption)
                }
                .frame(minWidth: 64, minHeight: 44)
                .foregroundStyle(tint)
            }
            .accessibilityIdentifier("settings")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(hex: host.profile.theme?.bar) ?? Color(.secondarySystemBackground))
    }

    @ViewBuilder
    private func icon(_ name: String) -> some View {
        if let image = host.icons[name] {
            Image(uiImage: image).resizable().scaledToFit().frame(width: 24, height: 24)
        } else {
            Image(systemName: Icons.symbol(name)).frame(width: 24, height: 24)
        }
    }
}

/// The app's own icons, by the profile's names, as system symbols.
enum Icons {
    static let symbols: [String: String] = [
        "home": "house", "chart": "map", "plan": "point.topleft.down.to.point.bottomright.curvepath",
        "instruments": "gauge.with.dots.needle.33percent", "photos": "photo.on.rectangle", "camera": "camera",
        "setup": "gearshape", "help": "questionmark.circle", "robot": "person.crop.square", "chat": "bubble.left",
        "document": "doc.text", "list": "list.bullet", "map": "map", "person": "person", "info": "info.circle",
        "power": "power",
    ]

    static func symbol(_ name: String) -> String {
        symbols[name] ?? "square"
    }
}

/// Settings, in two sections: the app's own first (the pairings, each its server and its user, to
/// switch to one or forget it, the open pairing's mic and speaker when its profile has them, the
/// addresses the app stopped, and About), then the open pairing's server's.
///
/// References: docs/DESIGN.md, section 2, "Settings and About"
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: PairingStore
    @ObservedObject var stopped: StoppedLog
    @ObservedObject var host: PageHost
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: Pairing?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.pairings) { pairing in
                        HStack {
                            Button {
                                model.switchTo(pairing.id)
                            } label: {
                                HStack {
                                    Image(systemName: "checkmark")
                                        .opacity(store.current == pairing.id ? 1 : 0)
                                        .accessibilityHidden(store.current != pairing.id)
                                    VStack(alignment: .leading) {
                                        Text(pairing.name)
                                        Text("\(pairing.detail); this iPad is \(pairing.deviceName) there")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            // Each button takes only its own taps: a list row would otherwise press both.
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("switch-\(pairing.id.uuidString)")
                            Button("Forget", role: .destructive) { forgetting = pairing }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("Pair with another server") {
                        model.pairAnother()
                    }
                } header: {
                    Text("Servers this app is paired with")
                } footer: {
                    Text("Tap one to switch to it. One server can be paired as several users, each its own pairing.")
                }
                soundSection
                Section("Addresses stopped") {
                    if stopped.entries.isEmpty {
                        Text("None. A page that tries to go to another server is stopped, and listed here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(stopped.entries) { entry in
                        VStack(alignment: .leading) {
                            Text(entry.url).font(.callout)
                            Text("\(entry.server), \(entry.button): \(entry.reason)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    // The build, in plain sight: TestFlight's builds share one version.
                    LabeledContent("This app", value: "version \(AppInfo.version), build \(AppInfo.build)")
                    NavigationLink("About") {
                        AboutView(host: host)
                    }
                    .accessibilityIdentifier("about")
                }
                ServerSettingsSection(host: host, token: store.token(for: host.pairing.id))
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Forget \(forgetting?.name ?? "")?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
                Button("Forget it", role: .destructive) {
                    if let pairing = forgetting { model.forget(pairing.id) }
                    forgetting = nil
                }
            } message: {
                Text("Its key, its token and its pages' data go from this iPad. Pairing again needs a new code from the server.")
            }
        }
    }
}

extension SettingsView {
    /// The open pairing's mic mode and speaker switch, the same ones the bar's buttons set, when its
    /// profile has the mic or the voice.
    @ViewBuilder
    var soundSection: some View {
        let id = host.pairing.id
        let mode = model.micMode(id, profile: host.profile)
        let voice = host.profile.features.voice != nil
        if mode != nil || voice {
            Section {
                if let mode {
                    Picker("Mic", selection: Binding(get: { mode }, set: { model.setMicMode($0, for: id) })) {
                        ForEach(MicMode.offered(host.profile), id: \.self) { choice in
                            Label(choice.label, systemImage: choice.icon).tag(choice)
                        }
                    }
                    .accessibilityIdentifier("settings-mic")
                }
                if voice {
                    Toggle("Speaker", isOn: Binding(get: { model.speakerOn(id) }, set: { model.setSpeaker($0, for: id) }))
                        .accessibilityIdentifier("settings-speaker")
                }
            } header: {
                Text("Mic and speaker for \(host.pairing.name)")
            } footer: {
                Text("Kept for this pairing, the same as the bar's buttons. The speaker switch never silences a line the server says it can't.")
            }
        }
    }
}

/// The open pairing's server's section of Settings: the settings it declares, read when the section
/// opens and set one at a time, a refusal said in its words; or its own page; or a line saying it
/// has none.
struct ServerSettingsSection: View {
    @ObservedObject var host: PageHost
    @StateObject private var settings: ServerSettings
    @Environment(\.scenePhase) private var phase

    init(host: PageHost, token: String?) {
        _host = ObservedObject(wrappedValue: host)
        var values = ""
        if case let .items(_, path)? = host.profile.settings { values = path }
        _settings = StateObject(wrappedValue: ServerSettings(pairing: host.pairing, token: token, values: values))
    }

    var body: some View {
        Section {
            switch host.profile.settings {
            case let .items(items, _)?:
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        control(item)
                            .disabled(!settings.canChange)
                        if let help = item.help {
                            Text(help).font(.caption).foregroundStyle(.secondary)
                        }
                        if let note = settings.notes[item.id] {
                            Text(note).font(.callout).accessibilityIdentifier("note-\(item.id)")
                        }
                    }
                }
                if let said = settings.words {
                    VStack(alignment: .leading) {
                        Text(said.words).foregroundStyle(.red)
                        if let fix = said.fix { Text(fix).font(.callout) }
                        if settings.canTryAgain {
                            Button("Try again") { Task { await settings.tryAgain() } }
                                .accessibilityIdentifier("settings-try-again")
                        }
                    }
                }
            case let .page(path)?:
                NavigationLink("\(host.profile.name)'s settings") {
                    ServerPage(host: host, path: path).navigationTitle(host.profile.name)
                }
            case nil:
                Text("\(host.profile.name) has no settings of its own.").foregroundStyle(.secondary)
            }
        } header: {
            Text("The server: \(host.profile.name)")
        }
        .task {
            if case .items? = host.profile.settings { await settings.read() }
        }
        .onChange(of: phase) { _, now in
            guard now == .active, case .items? = host.profile.settings else { return }
            Task { await settings.cameBack() }
        }
    }

    @ViewBuilder
    private func control(_ item: Profile.Setting) -> some View {
        switch item.kind {
        case .toggle:
            Toggle(item.label, isOn: Binding(
                get: { settings.values[item.id]?.isOn ?? false },
                set: { on in Task { await settings.set(item.id, to: .on(on)) } }))
            .accessibilityIdentifier("setting-\(item.id)")
        case let .choice(choices):
            Picker(item.label, selection: Binding(
                get: { settings.values[item.id]?.choice ?? "" },
                set: { value in Task { await settings.set(item.id, to: .choice(value)) } })) {
                ForEach(choices, id: \.value) { choice in
                    Text(choice.label).tag(choice.value)
                }
            }
            .accessibilityIdentifier("setting-\(item.id)")
        case let .number(steps):
            Stepper(value: Binding(
                get: { settings.values[item.id]?.number ?? steps.min },
                set: { value in Task { await settings.set(item.id, to: .number(steps.snapped(value))) } }),
                in: steps.min...steps.max, step: steps.step) {
                LabeledContent(item.label, value: steps.said(settings.values[item.id]?.number))
            }
            .accessibilityIdentifier("setting-\(item.id)")
        }
    }
}

/// A page of the server's in a section of Settings or About, in the pairing's own store.
struct ServerPage: View {
    @ObservedObject var host: PageHost
    let path: String

    var body: some View {
        if let view = host.sectionView(path) {
            WebPage(view: view)
        } else {
            Text("This page can't be shown until the server's pages are ready.").foregroundStyle(.secondary)
        }
    }
}

/// About, in two sections: the app's own (its name, version, build and licence), then the open
/// pairing's server's (its name, then the lines it declares, or its own page).
///
/// References: docs/DESIGN.md, section 2, "Settings and About"
struct AboutView: View {
    @ObservedObject var host: PageHost

    var body: some View {
        List {
            Section("This app") {
                LabeledContent("Name", value: AppInfo.name)
                LabeledContent("Version", value: AppInfo.version)
                LabeledContent("Build", value: AppInfo.build)
                LabeledContent("Licence", value: AppInfo.licence)
            }
            Section("The server") {
                LabeledContent("Name", value: host.profile.name)
                switch host.profile.about {
                case let .items(lines)?:
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        LabeledContent(line.label, value: line.value)
                    }
                case let .page(path)?:
                    NavigationLink("More about \(host.profile.name)") {
                        ServerPage(host: host, path: path).navigationTitle(host.profile.name)
                    }
                case nil:
                    EmptyView()
                }
            }
        }
        .navigationTitle("About")
    }
}

extension Color {
    /// A colour from `#RRGGBB`, or nil.
    init?(hex: String?) {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let v = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
