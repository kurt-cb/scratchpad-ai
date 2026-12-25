import Foundation

/// The mic button's modes this app gives: mute and push to talk. The person chooses one for each
/// pairing, and no command changes it. The server hears the mode in the channel's `state`; the
/// pages will hear it through the page bridge, which this app doesn't give yet. Open mic comes
/// with the bridge.
///
/// References: docs/DESIGN.md, sections 2 and 3
enum MicMode: String, CaseIterable {
    case mute
    case ptt

    var label: String {
        switch self {
        case .mute: return "Mute"
        case .ptt: return "Push to talk"
        }
    }

    var icon: String {
        switch self {
        case .mute: return "mic.slash"
        case .ptt: return "mic"
        }
    }

    /// The modes a profile's `mic` offers that this app gives, in this app's order. A `mic` that
    /// names no modes offers every one.
    static func offered(_ mic: Profile.Features.Mic?) -> [MicMode] {
        guard let mic else { return [] }
        let named = mic.modes ?? ["mute", "ptt", "open"]
        return allCases.filter { named.contains($0.rawValue) }
    }

    /// The mode a pairing starts in the first time: the profile's `start` when this app gives it,
    /// else push to talk when it's offered, else the first offered. Nil when none is offered.
    static func first(_ mic: Profile.Features.Mic?) -> MicMode? {
        let given = Self.offered(mic)
        if let start = mic?.start.flatMap(MicMode.init(rawValue:)), given.contains(start) { return start }
        return given.contains(.ptt) ? .ptt : given.first
    }
}
