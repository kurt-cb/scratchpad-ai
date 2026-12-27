import Foundation

/// The mic button's modes: mute, push to talk and open. The person chooses one for each pairing, and
/// no command changes it. The server hears the mode in the channel's `state`, and its pages hear the
/// button's state through the page bridge.
///
/// References: docs/DESIGN.md, sections 2, 3 and 5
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

    /// The modes a profile's `mic` offers, in this app's order. A `mic` that names no modes offers
    /// every one.
    static func offered(_ mic: Profile.Features.Mic?) -> [MicMode] {
        guard let mic else { return [] }
        let named = mic.modes ?? allCases.map(\.rawValue)
        return allCases.filter { named.contains($0.rawValue) }
    }

    /// The mode a pairing starts in the first time: the profile's `start` when it's offered, else push
    /// to talk when it's offered, else the first offered. Nil when none is offered.
    static func first(_ mic: Profile.Features.Mic?) -> MicMode? {
        let given = Self.offered(mic)
        if let start = mic?.start.flatMap(MicMode.init(rawValue:)), given.contains(start) { return start }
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
