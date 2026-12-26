import Foundation

/// The page bridge: the object `window.Viewer`, which tells the server's pages what this app gives
/// them. It's also given under the profile's `bridge.alias`, when there's one.
///
/// WebKit runs the script at the start of every frame's document, before the page's own scripts, and
/// tells the app nothing of whose frame it is. So the script asks the frame for its origin, and gives
/// the object only at the paired server's. A sandboxed frame has no origin, so it isn't given one.
///
/// A page can't change `bridge`, `does` or `playsVoice`. `does` names only what this app gives now, and
/// a member it doesn't give isn't there.
///
/// References: docs/DESIGN.md, section 5
struct PageBridge: Equatable {
    static let version = 1

    /// Whether the app plays the server's lines itself. The speaker switch doesn't change it: a line
    /// the person silenced in the app isn't for the page to play.
    let playsVoice: Bool
    let does: [String]
    let alias: String?

    init(_ features: Profile.Features) {
        playsVoice = features.playsVoice
        does = playsVoice ? ["voice"] : []
        alias = features.bridge?.alias
    }

    /// The script that gives the object to a frame of `origin`, and does nothing in any other.
    func script(origin: String) -> String {
        """
        (function () {
          'use strict';
          if (window.origin !== new URL(\(Self.literal(origin))).origin) return;
          if (Object.prototype.hasOwnProperty.call(window, 'Viewer')) return;
          var viewer = {};
          Object.defineProperties(viewer, {
            bridge: {value: \(Self.version), enumerable: true},
            does: {value: Object.freeze(\(Self.literal(does))), enumerable: true},
            playsVoice: {value: \(playsVoice), enumerable: true}
          });
          \(Self.literal(names)).forEach(function (name) {
            Object.defineProperty(window, name, {value: viewer, enumerable: true});
          });
        })();
        """
    }

    private var names: [String] {
        guard let alias, alias != "Viewer" else { return ["Viewer"] }
        return ["Viewer", alias]
    }

    /// A string, or a list of them, as JavaScript writes it.
    private static func literal<T: Encodable>(_ value: T) -> String {
        // Text always encodes.
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }
}
