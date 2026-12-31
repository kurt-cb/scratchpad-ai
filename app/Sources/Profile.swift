import Foundation

/// A server's profile, version 1: the buttons on the app's bar and the features it turns on.
///
/// It's read tolerantly: a field, a button kind or a feature the app doesn't know is left out.
/// `problems()` says what makes a profile one the app can't use, in words.
///
/// References: docs/DESIGN.md, section 2; schema/profile.schema.json
struct Profile: Decodable, Equatable {
    static let version = 1
    static let maxButtons = 8

    let viewer: Int
    let minApp: String?
    /// Opaque: another revision is another profile. The app sends the one it holds when it asks again.
    let revision: String?
    let name: String
    let icon: String?
    let theme: Theme?
    let buttons: [Button]
    let features: Features
    /// The server's section of the app's Settings, and of its About, when it has them.
    let settings: SettingsSection?
    let about: AboutSection?
    /// The buttons the profile listed, the ones left out included.
    let listed: Int

    /// The server's section of Settings: a page of its own, or the settings it declares and where
    /// their values are read and set.
    enum SettingsSection: Equatable {
        case page(path: String)
        case items([Setting], values: String)
    }

    /// One setting a server declares: on or off, one of a few choices, or a number in steps.
    struct Setting: Equatable, Identifiable {
        enum Kind: Equatable {
            case toggle
            case choice([Choice])
            case number(Steps)
        }

        struct Choice: Decodable, Equatable {
            let value: String
            let label: String
        }

        /// A number's least and greatest values, its step, and the words after it.
        struct Steps: Equatable {
            let min: Double
            let max: Double
            let step: Double
            let unit: String?

            /// A value as the person reads it, with its unit; empty until the value is read.
            /// It has as many decimals as the steps have, or more when the value itself needs them.
            func said(_ value: Double?) -> String {
                guard let value, value.isFinite else { return "" }
                let places = Swift.max(decimals, Self.fewestDecimals(value))
                let text = String(format: "%.\(places)f", value == 0 ? 0 : value)
                return unit.map { "\(text) \($0)" } ?? text
            }

            /// The value on the steps nearest to `value`: min and a whole number of steps, no more
            /// than max, with the steps' own decimals, so adding a step of 0.1 to 0.2 gives 0.3.
            func snapped(_ value: Double) -> Double {
                guard value.isFinite else { return min }
                let most = ((max - min) / step + 1e-9).rounded(.down)
                let count = Swift.min(Swift.max(((value - min) / step).rounded(), 0), most)
                let scale = pow(10, Double(decimals))
                return ((min + count * step) * scale).rounded() / scale + 0
            }

            /// The decimals a value on the steps can have: the step's, or min's if it has more.
            var decimals: Int { Swift.max(Self.fewestDecimals(step), Self.fewestDecimals(min)) }

            /// The fewest decimals, up to 6, that write `value` without losing it.
            static func fewestDecimals(_ value: Double) -> Int {
                for places in 0..<6 {
                    let scaled = value * pow(10, Double(places))
                    if abs(scaled - scaled.rounded()) <= 1e-9 * Swift.max(1, abs(scaled)) { return places }
                }
                return 6
            }
        }

        let id: String
        let label: String
        let kind: Kind
        let help: String?
    }

    /// The server's section of About: a page of its own, or the lines it declares.
    enum AboutSection: Equatable {
        case page(path: String)
        case items([Line])

        struct Line: Decodable, Equatable {
            let label: String
            let value: String
        }
    }

    struct Theme: Decodable, Equatable {
        var bar: String?
        var text: String?
        var accent: String?
    }

    struct Button: Equatable, Identifiable {
        enum Keep: String { case alive, under }

        enum Kind: Equatable {
            case page(path: String, keep: Keep, start: Bool)
            case talk(target: String, hold: Bool)
            case action(confirm: String?)
        }

        let id: String
        let label: String
        let icon: String
        let kind: Kind
        /// A page's own revision: another one means the page's content changed.
        var revision: String? = nil

        var path: String? {
            if case let .page(path, _, _) = kind { return path }
            return nil
        }

        /// A talk button's turn lasts while it's held; otherwise one press starts it and the next
        /// ends it.
        var holds: Bool {
            if case let .talk(_, hold) = kind { return hold }
            return false
        }
    }

    struct Features: Decodable, Equatable {
        struct Channel: Decodable, Equatable { var path: String; var waitS: Int? }
        struct DeviceCookie: Decodable, Equatable { var name: String; var paths: [String] }
        struct Mic: Decodable, Equatable { var modes: [String]?; var start: String? }
        struct AtPath: Decodable, Equatable { var path: String }
        struct Voice: Decodable, Equatable { var background: Bool? }
        struct Capture: Decodable, Equatable { var upload: String; var maxMb: Int? }
        struct Screenshot: Decodable, Equatable {
            /// The app's own button for the report page.
            struct Button: Decodable, Equatable { var label: String; var icon: String }
            var reportPath: String?
            var button: Button?
        }
        struct Bridge: Decodable, Equatable { var alias: String? }
        struct Finder: Decodable, Equatable { var addresses: String? }

        var channel: Channel?
        var deviceCookie: DeviceCookie?
        var mic: Mic?
        var talk: AtPath?
        var voice: Voice?
        var capture: Capture?
        var screenshot: Screenshot?
        var bridge: Bridge?
        var blockedLog: AtPath?
        var finder: Finder?
        var update: AtPath?

        /// Whether the app plays the server's lines: they come on the channel.
        var playsVoice: Bool { channel != nil && voice != nil }

        /// Every path the features name.
        var paths: [String] {
            [channel?.path, talk?.path, capture?.upload, screenshot?.reportPath, blockedLog?.path,
             finder?.addresses, update?.path].compactMap { $0 } + (deviceCookie?.paths ?? [])
        }
    }

    /// A button as listed, before the app knows whether it can use it.
    private struct Listed: Decodable {
        var id: String?
        var kind: String?
        var label: String?
        var icon: String?
        var path: String?
        var keep: String?
        var start: Bool?
        var target: String?
        var hold: Bool?
        var confirm: String?
        var revision: String?

        var button: Button? {
            guard let id, let label, let icon else { return nil }
            switch kind {
            case "page":
                guard let path else { return nil }
                let keep = keep.flatMap(Button.Keep.init(rawValue:)) ?? .alive
                return Button(id: id, label: label, icon: icon,
                              kind: .page(path: path, keep: keep, start: start ?? false), revision: revision)
            case "talk":
                guard let target else { return nil }
                return Button(id: id, label: label, icon: icon, kind: .talk(target: target, hold: hold ?? true))
            case "action":
                return Button(id: id, label: label, icon: icon, kind: .action(confirm: confirm))
            default:
                return nil
            }
        }
    }

    /// The server's Settings section as listed: a page, or items with their values' path, never
    /// both. One that is neither is left out, and so is a setting the app can't show.
    private struct ListedSettings: Decodable {
        var path: String?
        var items: [ListedSetting]?
        var values: String?

        var section: SettingsSection? {
            switch (path, items, values) {
            case (let path?, nil, nil):
                return .page(path: path)
            case (nil, let items?, let values?):
                let usable = items.compactMap(\.setting)
                return usable.isEmpty ? nil : .items(Array(usable.prefix(8)), values: values)
            default:
                return nil
            }
        }
    }

    private struct ListedSetting: Decodable {
        var id: String?
        var label: String?
        var kind: String?
        var choices: [Setting.Choice]?
        var min: Double?
        var max: Double?
        var step: Double?
        var unit: String?
        var help: String?

        var setting: Setting? {
            guard let id, let label else { return nil }
            switch kind {
            case "toggle":
                return Setting(id: id, label: label, kind: .toggle, help: help)
            case "choice":
                guard let choices, choices.count >= 2 else { return nil }
                return Setting(id: id, label: label, kind: .choice(choices), help: help)
            case "number":
                guard let min, let max, let step, min.isFinite, max.isFinite, step.isFinite, step > 0,
                      max > min else { return nil }
                let steps = Setting.Steps(min: min, max: max, step: step, unit: unit.flatMap { $0.isEmpty ? nil : $0 })
                return Setting(id: id, label: label, kind: .number(steps), help: help)
            default:
                return nil
            }
        }
    }

    /// The server's About section as listed: a page, or lines, never both.
    private struct ListedAbout: Decodable {
        var path: String?
        var items: [AboutSection.Line]?

        var section: AboutSection? {
            switch (path, items) {
            case (let path?, nil): return .page(path: path)
            case (nil, let items?) where !items.isEmpty: return .items(Array(items.prefix(8)))
            default: return nil
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case viewer, minApp, revision, name, icon, theme, buttons, features, settings, about
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        viewer = try c.decode(Int.self, forKey: .viewer)
        minApp = try c.decodeIfPresent(String.self, forKey: .minApp)
        revision = try? c.decodeIfPresent(String.self, forKey: .revision)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        theme = try? c.decodeIfPresent(Theme.self, forKey: .theme)
        let listedButtons = try c.decode([Listed].self, forKey: .buttons)
        listed = listedButtons.count
        buttons = listedButtons.compactMap(\.button)
        features = try c.decodeIfPresent(Features.self, forKey: .features) ?? Features()
        settings = (try? c.decodeIfPresent(ListedSettings.self, forKey: .settings))?.section
        about = (try? c.decodeIfPresent(ListedAbout.self, forKey: .about))?.section
    }

    static func decode(_ data: Data) throws -> Profile {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Profile.self, from: data)
    }

    var pages: [Button] {
        buttons.filter { $0.path != nil }
    }

    /// The app's own report button, when the profile has one and a page for it to open.
    var reportButton: Features.Screenshot.Button? {
        features.screenshot?.reportPath == nil ? nil : features.screenshot?.button
    }

    /// The talk buttons, when the profile has somewhere to send the voice.
    var talks: [Button] {
        guard features.talk != nil else { return [] }
        return buttons.filter { if case .talk = $0.kind { return true }; return false }
    }

    /// Who hears the mic button on the talk path: whoever the first talk button's turns go to. Nil when
    /// there's no talk path or no talk button; then the pages hear the button through the bridge.
    var micTarget: String? {
        guard case let .talk(target, _)? = talks.first?.kind else { return nil }
        return target
    }

    /// The page the app opens on: the one marked `start`, else the first.
    var startPage: Button? {
        pages.first { if case let .page(_, _, start) = $0.kind { return start }; return false } ?? pages.first
    }

    /// What makes this profile one the app can't use, each in words. None when it can.
    func problems() -> [String] {
        guard viewer == Profile.version else {
            return ["This server's profile is version \(viewer), and this app reads version \(Profile.version)."]
        }
        var out: [String] = []
        if listed > Profile.maxButtons {
            out.append("The profile lists \(listed) buttons, and the bar holds \(Profile.maxButtons).")
        }
        let ids = buttons.map(\.id)
        if Set(ids).count != ids.count {
            out.append("Two buttons share an id.")
        }
        var paths = features.paths
        var under = 0, starts = 0, pages = 0, talks = 0
        for button in buttons {
            if button.icon.hasPrefix("/") { paths.append(button.icon) }
            switch button.kind {
            case let .page(path, keep, start):
                pages += 1
                paths.append(path)
                if keep == .under { under += 1 }
                if start { starts += 1 }
            case .talk:
                talks += 1
            case .action:
                break
            }
        }
        if let icon, icon.hasPrefix("/") { paths.append(icon) }
        if let icon = reportButton?.icon, icon.hasPrefix("/") { paths.append(icon) }
        switch settings {
        case let .page(path)?: paths.append(path)
        case let .items(_, values)?: paths.append(values)
        case nil: break
        }
        if case let .page(path)? = about { paths.append(path) }
        if under > 1 { out.append("More than one button runs under the others.") }
        if starts > 1 { out.append("More than one button says the app starts on it.") }
        if pages == 0 { out.append("No button shows a page.") }
        if talks > 0 && features.talk == nil { out.append("A talk button has nowhere to send the voice.") }
        for path in paths where !Profile.isServerPath(path) {
            out.append("\(path) isn't a path on the server.")
        }
        return out
    }

    /// Whether a path stays on the paired server: from its root, printable ASCII with no space or
    /// backslash, and never another host.
    static func isServerPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard (1...2048).contains(bytes.count), bytes[0] == UInt8(ascii: "/") else { return false }
        if bytes.count > 1, bytes[1] == UInt8(ascii: "/") || bytes[1] == UInt8(ascii: "\\") {
            return false
        }
        return bytes.allSatisfy { (0x21...0x7E).contains($0) && $0 != UInt8(ascii: "\\") }
    }
}
