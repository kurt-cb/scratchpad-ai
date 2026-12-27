import Foundation

/// The mic button's modes: mute, push to talk and open. The person chooses one for each pairing, and
/// no command changes it. The server hears the mode in the channel's `state`, and its pages hear the
/// button's state through the page bridge, unless the button's sound goes to the server's talk path.
///
/// References: docs/DESIGN.md, sections 2 to 5
enum MicMode: String, CaseIterable {
    case mute
    case ptt
    case open

    var label: String {
        switch self {
        case .mute: return "Mute"
        case .ptt: return "Push to talk"
        case .open: return "Open mic"
        }
    }

    var icon: String {
        switch self {
        case .mute: return "mic.slash"
        case .ptt: return "mic"
        case .open: return "mic.fill"
        }
    }

    /// The modes the app gives for a profile. A turn on the talk path has an end and an open mic has
    /// none, so there's no open mic where the button's sound goes there. A profile that asks for
    /// nothing else there is given the other two.
    static func offered(_ profile: Profile) -> [MicMode] {
        let named = offered(profile.features.mic)
        guard profile.micTarget != nil, named.contains(.open) else { return named }
        return named == [.open] ? [.mute, .ptt] : named.filter { $0 != .open }
    }

    /// The modes a profile's `mic` offers, in this app's order. A `mic` that names no modes offers
    /// every one.
    static func offered(_ mic: Profile.Features.Mic?) -> [MicMode] {
        guard let mic else { return [] }
        let named = mic.modes ?? allCases.map(\.rawValue)
        return allCases.filter { named.contains($0.rawValue) }
    }

    /// The mode a pairing starts in the first time: the profile's `start` when the app gives it, else
    /// push to talk when it does, else the first given. Nil when none is.
    static func first(_ profile: Profile) -> MicMode? {
        let given = offered(profile)
        if let start = profile.features.mic?.start.flatMap(MicMode.init(rawValue:)), given.contains(start) { return start }
        return given.contains(.ptt) ? .ptt : given.first
    }
}

/// The mic button now: its mode, whether it's held for push to talk, whether a tap muted the open mic,
/// and whether the app is in front. Behind another app, nothing is live.
struct MicButton: Equatable {
    var mode: MicMode
    var held = false
    var openMuted = false
    var inFront = true

    /// The button as a page hears it that the person can't see: never live.
    var unseen: MicButton {
        var button = self
        button.inFront = false
        return button
    }

    /// The state the pages hear, in the contract's words.
    var state: String {
        switch mode {
        case .mute: return "mute"
        case .ptt: return held && inFront ? "ptt-down" : "ptt-up"
        case .open: return openMuted || !inFront ? "open-muted" : "open"
        }
    }

    /// Whether the person has the mic live.
    var live: Bool { state == "ptt-down" || state == "open" }

    var label: String { mode == .open && openMuted ? "Open mic, muted" : mode.label }
    var icon: String { mode == .open && openMuted ? "mic.slash.fill" : mode.icon }
}
