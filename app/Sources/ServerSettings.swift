import Foundation

/// A server setting's value: on or off, the value of one of its choices, or a number.
enum SettingValue: Equatable {
    case on(Bool)
    case choice(String)
    case number(Double)

    var json: Any {
        switch self {
        case let .on(on): return on
        case let .choice(value): return value
        case let .number(value): return value
        }
    }

    var isOn: Bool {
        if case let .on(on) = self { return on }
        return false
    }

    var choice: String? {
        if case let .choice(value) = self { return value }
        return nil
    }

    var number: Double? {
        if case let .number(value) = self { return value }
        return nil
    }
}

/// The values of the settings a server declares for its section of Settings: read when the section
/// opens, and set one at a time, through the pinned key and with the device's token. A refusal is
/// said in the server's words, and the values stay as they were. After a change with no answer the app
/// can read, the server may have made it all the same, so the values are read again. So are they when
/// the app comes back in front, since they may have been changed elsewhere meanwhile.
///
/// References: docs/DESIGN.md, section 2, "Settings and About"
@MainActor
final class ServerSettings: ObservableObject {
    @Published private(set) var values: [String: SettingValue] = [:]
    /// The server's own words about a setting as it stands now, by setting id, shown under it.
    @Published private(set) var notes: [String: String] = [:]
    @Published private(set) var words: ViewerError?
    /// The setting being set now, if any.
    @Published private(set) var setting: String?
    /// Whether the server has answered with the values: until then none is shown as the server's.
    @Published private(set) var answered = false

    /// Whether a setting can be changed now: once the values are the server's, and while none is
    /// being set.
    var canChange: Bool {
        answered && setting == nil
    }

    /// Asks the server for the values, or with a JSON body to set one: its answer's status and body.
    typealias Ask = @MainActor (_ change: [String: Any]?) async throws -> (Int, Data)

    private let token: String?
    private let ask: Ask

    init(token: String?, ask: @escaping Ask) {
        self.token = token
        self.ask = ask
    }

    convenience init(pairing: Pairing, token: String?, values path: String, client: PairingClient = PairingClient()) {
        self.init(token: token) { change in
            try await client.request(pairing.address, pin: pairing.pin, method: change == nil ? "GET" : "POST",
                                     path: path, token: token, json: change)
        }
    }

    /// Read every setting's value.
    func read() async {
        words = await outcome(of: nil)
    }

    /// The app came back in front with the section open: read the values again. None can be changed
    /// until the server answers, so a step is never taken from an old number. One being set now ends
    /// with the values as they are, so it isn't asked for twice.
    func cameBack() async {
        guard setting == nil else { return }
        answered = false
        await read()
    }

    /// Whether to offer reading the values again: they weren't read, and this iPad can ask.
    var canTryAgain: Bool {
        token != nil && !answered && words != nil
    }

    /// Read the values again, as the person asked. The reason goes while the server is asked, so it's
    /// asked once at a time.
    func tryAgain() async {
        guard canTryAgain else { return }
        words = nil
        await read()
    }

    /// Set one setting. The values shown are the server's answer, or as before when it refused.
    /// Nothing is sent before the values have been read, or while another is being set.
    /// When it isn't known whether the server made the change, the values are read again: what went
    /// wrong is said until they show the change made.
    func set(_ id: String, to value: SettingValue) async {
        guard canChange else { return }
        setting = id
        defer { setting = nil }
        words = await outcome(of: ["id": id, "value": value.json])
        guard words?.mayBeDone == true else { return }
        if await outcome(of: nil) == nil, values[id] == value { words = nil }
    }

    /// Ask the server, and keep the values and notes it answers; or why there are none, in words.
    private func outcome(of change: [String: Any]?) async -> ViewerError? {
        guard token != nil else {
            return .words("This iPad doesn't hold this pairing's token, so its server's settings can't be read.",
                          fix: "Pair again, with the code the server shows.")
        }
        do {
            let (status, data) = try await ask(change)
            guard status == 200 else { throw ViewerError.refusal(data, status: status) }
            values = try ServerSettings.values(data)
            notes = ServerSettings.notes(data)
            answered = true
            return nil
        } catch let e as ViewerError {
            return e
        } catch {
            return .words(error.localizedDescription, fix: nil)
        }
    }

    /// The values in a server's answer, by setting id: a boolean for a toggle, a string for a choice,
    /// a number for a number.
    static func values(_ data: Data) throws -> [String: SettingValue] {
        guard let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let listed = doc["values"] as? [String: Any] else {
            throw ViewerError.unsure("The server's answer about its settings isn't the contract's.", fix: nil)
        }
        var out: [String: SettingValue] = [:]
        for (id, value) in listed {
            // A JSON true or false comes as a CFBoolean; a number never counts as one.
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                out[id] = .on(number.boolValue)
            } else if let text = value as? String {
                out[id] = .choice(text)
            } else if let number = value as? NSNumber, number.doubleValue.isFinite {
                out[id] = .number(number.doubleValue)
            }
        }
        return out
    }

    /// The notes in a server's answer, by setting id: none when it has none, and never one with no words.
    static func notes(_ data: Data) -> [String: String] {
        let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let listed = doc?["notes"] as? [String: Any] ?? [:]
        return listed.compactMapValues { $0 as? String }.filter { !$0.value.isEmpty }
    }
}

/// The app's own lines in About.
enum AppInfo {
    static let licence = "Apache License 2.0"

    static var name: String {
        (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String) ?? "scratchpad-ai"
    }

    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    static var build: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    }
}
