import Foundation

/// The app's own requests to a server: reading its key, pairing, and asking what it knows of this
/// device. Every request is over https, and after the key is read goes through the pinned key, or
/// not at all.
///
/// References: docs/DESIGN.md, section 1
struct PairingClient {
    static let wellKnown = "/.well-known/viewer"
    static let app: [String: Any] = [
        "id": Bundle.main.bundleIdentifier ?? "io.github.kurt-cb.viewer",
        "version": (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0",
        "platform": "ipados",
        "contract": ["profile": 1, "channel": 1, "bridge": 1],
    ]

    var timeout: TimeInterval = 20

    /// The server's key, from a TLS handshake alone: nothing is sent.
    func readKey(_ address: ServerAddress) async throws -> String {
        let delegate = PinnedDelegate(pin: nil)
        let session = URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let url = address.url("/"), Pin.secure(url) else {
            throw ViewerError.words("\(address.shown) isn't an address.", fix: nil)
        }
        do {
            _ = try await session.data(from: url)
        } catch {
            if let pin = delegate.presented { return pin }
            throw ViewerError.unreachable(error, address: address, presented: nil, pin: nil)
        }
        if let pin = delegate.presented { return pin }
        throw ViewerError.words("The server at \(address.shown) didn't present a key.", fix: nil)
    }

    /// One request through the pinned key: its status and body.
    func request(_ address: ServerAddress, pin: String, method: String = "GET", path: String,
                 token: String? = nil, json: [String: Any]? = nil, body: Data? = nil,
                 headers: [String: String] = [:]) async throws -> (Int, Data) {
        guard let url = address.url(path), Pin.secure(url) else {
            throw ViewerError.words("\(address.shown) isn't an address.", fix: nil)
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let body {
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }
            request.httpBody = body
        }
        let delegate = PinnedDelegate(pin: pin)
        let session = URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch {
            throw ViewerError.unreachable(error, address: address, presented: delegate.presented, pin: pin)
        }
    }

    /// Pair with the server's code: the pairing and its token, kept by nobody yet.
    func pair(_ address: ServerAddress, code: String, deviceName: String) async throws -> (Pairing, String) {
        let pin = try await readKey(address)
        let body: [String: Any] = ["code": code, "name": deviceName, "kind": "ipad", "app": PairingClient.app]
        let (status, data) = try await request(address, pin: pin, method: "POST", path: "\(PairingClient.wellKnown)/pair",
                                               json: body)
        guard status == 201 else { throw ViewerError.refusal(data, status: status) }
        guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = doc["token"] as? String,
              let device = doc["device"] as? [String: Any], let deviceId = device["id"] as? String,
              let profileObject = doc["profile"] else {
            throw ViewerError.words("The server's answer to pairing isn't the contract's.", fix: nil)
        }
        let profileJSON = try JSONSerialization.data(withJSONObject: profileObject)
        try PairingClient.check(profileJSON)
        let user = PairingClient.user(of: device)
        let pairing = Pairing(id: UUID(), address: address, pin: pin, deviceId: deviceId,
                              deviceName: (device["name"] as? String) ?? deviceName,
                              profileJSON: profileJSON, storeId: UUID(), pairedAt: Date(), user: user)
        return (pairing, token)
    }

    /// The server's profile for a paired device, asked again at a start: its JSON, checked; or nil
    /// when it's still the revision the app holds.
    func profile(_ pairing: Pairing, token: String, holding revision: String? = nil) async throws -> Data? {
        let held = revision.map { ["If-None-Match": "\"\($0)\""] } ?? [:]
        let (status, data) = try await request(pairing.address, pin: pairing.pin,
                                               path: "\(PairingClient.wellKnown)/profile", token: token, headers: held)
        if status == 304, revision != nil { return nil }
        guard status == 200 else { throw ViewerError.refusal(data, status: status) }
        guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any], let object = doc["profile"] else {
            throw ViewerError.words("The server's profile isn't the contract's.", fix: nil)
        }
        let json = try JSONSerialization.data(withJSONObject: object)
        try PairingClient.check(json)
        return json
    }

    /// What the server knows of this device, or its refusal in words.
    func me(_ pairing: Pairing, token: String) async throws -> [String: Any] {
        let (status, data) = try await request(pairing.address, pin: pairing.pin,
                                               path: "\(PairingClient.wellKnown)/me", token: token)
        guard status == 200 else { throw ViewerError.refusal(data, status: status) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// The user a server's record of this device names, when it pairs devices as users.
    static func user(of device: Any?) -> String? {
        ((device as? [String: Any])?["user"] as? String).flatMap { (1...64).contains($0.count) ? $0 : nil }
    }

    /// A profile this app can use, or why not.
    static func check(_ json: Data) throws {
        let profile: Profile
        do {
            profile = try Profile.decode(json)
        } catch {
            throw ViewerError.words("The server's profile couldn't be read.", fix: nil)
        }
        if let problem = profile.problems().first {
            throw ViewerError.words("The server's profile can't be used: \(problem)", fix: nil)
        }
    }

    private func configuration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.waitsForConnectivity = false
        c.urlCache = nil
        return c
    }
}

/// What the app asks a paired server at a start: what it knows of this device, then its profile.
protocol ServerAsking {
    func me(_ pairing: Pairing, token: String) async throws -> [String: Any]
    func profile(_ pairing: Pairing, token: String, holding revision: String?) async throws -> Data?
}

extension PairingClient: ServerAsking {}
