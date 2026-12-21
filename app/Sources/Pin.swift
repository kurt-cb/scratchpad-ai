import CryptoKit
import Foundation
import Security

/// Just enough DER to find a certificate's SubjectPublicKeyInfo.
enum Der {
    struct Element {
        let tag: UInt8
        let start: Int
        let bodyStart: Int
        let end: Int
    }

    static func element(_ d: [UInt8], at i: Int) -> Element? {
        guard i >= 0, i + 2 <= d.count else { return nil }
        let tag = d[i]
        var n = Int(d[i + 1])
        var body = i + 2
        if n & 0x80 != 0 {
            let size = n & 0x7F
            guard size > 0, size <= 4, body + size <= d.count else { return nil }
            n = 0
            for k in 0..<size {
                n = (n << 8) | Int(d[body + k])
            }
            body += size
        }
        guard body + n <= d.count else { return nil }
        return Element(tag: tag, start: i, bodyStart: body, end: body + n)
    }

    /// The SubjectPublicKeyInfo inside a certificate, as its DER bytes.
    static func spki(ofCertificate cert: [UInt8]) -> [UInt8]? {
        guard let c = element(cert, at: 0), c.tag == 0x30,
              let tbs = element(cert, at: c.bodyStart), tbs.tag == 0x30 else { return nil }
        var fields: [Element] = []
        var at = tbs.bodyStart
        while at < tbs.end, let e = element(cert, at: at) {
            fields.append(e)
            at = e.end
        }
        if fields.first?.tag == 0xA0 {
            fields.removeFirst()
        }
        // serial, signature, issuer, validity, subject, then the key
        guard fields.count > 5, fields[5].tag == 0x30 else { return nil }
        return Array(cert[fields[5].start..<fields[5].end])
    }
}

/// A server's pin: the SHA-256 of its certificate's SubjectPublicKeyInfo, in lower-case hex.
/// The app trusts a paired server by its key alone, never by a certificate authority.
///
/// References: docs/DESIGN.md, section 1
enum Pin {
    static func of(certificate der: Data) -> String? {
        guard let spki = Der.spki(ofCertificate: [UInt8](der)) else { return nil }
        return SHA256.hash(data: Data(spki)).map { String(format: "%02x", $0) }.joined()
    }

    static func of(trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        return of(certificate: SecCertificateCopyData(leaf) as Data)
    }

    /// Whether the app's own request may go to a URL: over https only. The system's transport
    /// rules are off, so that a server is trusted by its key alone, and plain http is refused here.
    static func secure(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == "https"
    }

    /// The request a redirect leads to, followed only over https, where the pin is checked as for
    /// any request; or nil, which ends the request at the redirect.
    static func redirect(to request: URLRequest) -> URLRequest? {
        secure(request.url) ? request : nil
    }

    /// What a trust challenge gets: the server's own trust when it presents the pin, else nothing.
    static func answer(_ challenge: URLAuthenticationChallenge, pin: String?) -> (URLSession.AuthChallengeDisposition, URLCredential?, String?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil, nil)
        }
        let presented = of(trust: trust)
        if let pin, let presented, presented == pin {
            return (.useCredential, URLCredential(trust: trust), presented)
        }
        return (.cancelAuthenticationChallenge, nil, presented)
    }
}

/// A URLSession delegate that lets a request through only to the pinned key, and a redirect only
/// over https. With no pin it only reads the key the server presents, and goes no further:
/// nothing is sent.
final class PinnedDelegate: NSObject, URLSessionTaskDelegate {
    let pin: String?
    private let lock = NSLock()
    private var _presented: String?

    init(pin: String?) {
        self.pin = pin
    }

    var presented: String? {
        lock.lock()
        defer { lock.unlock() }
        return _presented
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let (disposition, credential, presented) = Pin.answer(challenge, pin: pin)
        if let presented {
            lock.lock()
            _presented = presented
            lock.unlock()
        }
        return (disposition, credential)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Pin.redirect(to: request)
    }
}
