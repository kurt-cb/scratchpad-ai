import Foundation

/// Why something didn't work, in words a person reads, and what to do about it.
enum ViewerError: Error, Equatable {
    case words(String, fix: String?)
    /// A server's own refusal, with its HTTP status.
    case refused(status: Int, words: String, fix: String?)
    /// No answer the app can read came, so the server may have done what was asked all the same.
    case unsure(String, fix: String?)

    var words: String {
        switch self {
        case let .words(w, _): return w
        case let .refused(_, w, _): return w
        case let .unsure(w, _): return w
        }
    }

    var fix: String? {
        switch self {
        case let .words(_, f): return f
        case let .refused(_, _, f): return f
        case let .unsure(_, f): return f
        }
    }

    /// Whether the server may have done what was asked, though this came of it. A gateway's 502 or 504
    /// says nothing of the server behind it.
    var mayBeDone: Bool {
        switch self {
        case .unsure: return true
        case let .refused(status, _, _): return status == 502 || status == 504
        case .words: return false
        }
    }

    /// The server no longer knows this device: its token was refused.
    var unpaired: Bool {
        if case let .refused(status, _, _) = self { return status == 401 }
        return false
    }

    /// A server's refusal, `{"ok": false, "error", "fix"}`, as it gives it; or its status in words.
    static func refusal(_ body: Data, status: Int) -> ViewerError {
        if let doc = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let error = doc["error"] as? String, !error.isEmpty {
            return .refused(status: status, words: error, fix: doc["fix"] as? String)
        }
        return .refused(status: status, words: "The server answered \(status), and said nothing more.", fix: nil)
    }

    /// A request that didn't reach the server, in words.
    static func unreachable(_ error: Error, address: ServerAddress, presented: String?, pin: String?) -> ViewerError {
        if let pin, let presented, presented != pin {
            return .words("The server at \(address.shown) presented another key than the one this app paired with, "
                          + "so nothing was sent to it.",
                          fix: "If the server was set up again, pair with it again. If not, something else answers there.")
        }
        let local = "If the server is on this network, allow this app in Settings, under Privacy & Security, "
            + "Local Network."
        switch (error as? URLError)?.code {
        case .cannotFindHost?, .dnsLookupFailed?:
            return .words("No server called \(address.host) was found.", fix: "Check the name on the server's screen.")
        case .cannotConnectToHost?:
            return .words("The server at \(address.shown) didn't answer.", fix: local)
        case .networkConnectionLost?, .timedOut?:
            return .unsure("The server at \(address.shown) didn't answer.", fix: local)
        case .notConnectedToInternet?:
            return .words("This iPad isn't on a network.", fix: "Join the server's network, then try again.")
        case .dataNotAllowed?, .internationalRoamingOff?, .callIsActive?:
            return .words("This iPad's mobile data can't be used by this app now, so nothing was sent to the server.",
                          fix: "Join the server's network, or allow this app mobile data in Settings, then try again.")
        case .badURL?, .unsupportedURL?, .appTransportSecurityRequiresSecureConnection?:
            return .words("The app couldn't ask \(address.shown), so nothing was sent to it: "
                          + error.localizedDescription, fix: nil)
        case .secureConnectionFailed?, .serverCertificateUntrusted?, .serverCertificateHasBadDate?,
             .serverCertificateHasUnknownRoot?, .serverCertificateNotYetValid?, .cancelled?:
            return .words("The server at \(address.shown) didn't complete a secure connection.",
                          fix: "Check that the name and port are the server's.")
        default:
            return .unsure("The server at \(address.shown) couldn't be reached: \(error.localizedDescription)",
                           fix: local)
        }
    }
}
