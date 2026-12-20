import Foundation
import Security

/// Where a pairing's token is kept: the Keychain in the app, memory in a test.
protocol SecretStore {
    func set(_ value: String, for key: String) throws
    func get(_ key: String) -> String?
    func remove(_ key: String)
}

/// The Keychain, for this device only, readable once it's been unlocked after a start.
struct KeychainStore: SecretStore {
    var service = "viewer.tokens"

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    /// Keep a value: the one kept before is changed in place, so a failure leaves it as it was.
    func set(_ value: String, for key: String) throws {
        let data = Data(value.utf8)
        var status = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(key)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw ViewerError.words("The pairing couldn't be kept in this iPad's Keychain (\(status)).", fix: nil)
        }
    }

    func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func remove(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}

final class MemoryStore: SecretStore {
    private var values: [String: String] = [:]

    func set(_ value: String, for key: String) throws {
        values[key] = value
    }

    func get(_ key: String) -> String? {
        values[key]
    }

    func remove(_ key: String) {
        values[key] = nil
    }
}

/// One pairing: the server, its key, the user this device was paired as there, this device's
/// record there, and the profile it gave. The server's key and the user together are the pairing.
/// The token isn't here: it's kept in a SecretStore, under the pairing's id.
struct Pairing: Codable, Identifiable, Equatable {
    var id: UUID
    var address: ServerAddress
    var pin: String
    var deviceId: String
    var deviceName: String
    var profileJSON: Data
    /// The web data store of this pairing's pages: its cookies and web storage, and no other's.
    var storeId: UUID
    var pairedAt: Date
    /// The user this device was paired as, when the server pairs devices as users.
    var user: String? = nil

    var profile: Profile? {
        try? Profile.decode(profileJSON)
    }

    var name: String {
        profile?.name ?? address.shown
    }

    /// Where it is, and as whom: what tells two pairings with one server apart in a list.
    var detail: String {
        if let user { return "as \(user), at \(address.shown)" }
        return address.shown
    }

    /// Whether this is the same pairing as another: the same server's key and the same user.
    func isSame(as other: Pairing) -> Bool {
        pin == other.pin && user == other.user
    }
}

/// The pairings this app holds, the one shown now, and their tokens.
///
/// References: docs/DESIGN.md, section 1, "Several pairings"
final class PairingStore: ObservableObject {
    @Published private(set) var pairings: [Pairing] = []
    @Published var current: UUID?

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let key = "viewer.pairings"

    init(defaults: UserDefaults = .standard, secrets: SecretStore = KeychainStore()) {
        self.defaults = defaults
        self.secrets = secrets
        if let data = defaults.data(forKey: key),
           let kept = try? JSONDecoder().decode([Pairing].self, from: data) {
            pairings = kept
        }
        if pairings.count == 1 {
            current = pairings[0].id
        }
    }

    func token(for id: UUID) -> String? {
        secrets.get(id.uuidString)
    }

    func pairing(_ id: UUID?) -> Pairing? {
        pairings.first { $0.id == id }
    }

    /// What keeping a pairing did: the pairing as kept, and the ones it took the place of.
    struct Kept {
        let pairing: Pairing
        let replaced: [Pairing]

        /// The pairings whose server, at the address paired with, now presents another key: one for
        /// each user that was paired there.
        var keyChangedFrom: [Pairing] {
            replaced.filter { $0.address == pairing.address && $0.pin != pairing.pin }
        }

        var keyChangedFor: Pairing? {
            keyChangedFrom.first
        }

        var keyChanged: Bool {
            keyChangedFor != nil
        }
    }

    /// Keep a new pairing and its token, once both are proven. A new key or a new user adds a
    /// pairing, and never removes another. It takes the place of:
    /// - the pairing with the same key and user (the server, perhaps at a new address), keeping its
    ///   id and web data store;
    /// - every pairing at the same address with another key, whatever its user: another server is
    ///   there now, so those go whole, and their web data stores are the caller's to remove.
    /// The token is written before anything is removed, so a failure leaves the old pairings as they were.
    @discardableResult
    func add(_ pairing: Pairing, token: String) throws -> Kept {
        var kept = pairing
        let same = pairings.first { $0.isSame(as: pairing) }
        let otherKey = pairings.filter { $0.address == pairing.address && $0.pin != pairing.pin }
        if let same {
            kept.id = same.id
            kept.storeId = same.storeId
        }
        try secrets.set(token, for: kept.id.uuidString)
        let replaced = [same].compactMap { $0 } + otherKey
        for old in replaced {
            pairings.removeAll { $0.id == old.id }
            if old.id != kept.id { secrets.remove(old.id.uuidString) }
        }
        pairings.append(kept)
        save()
        current = kept.id
        return Kept(pairing: kept, replaced: replaced)
    }

    /// Keep the user the server names for a pairing that was kept without one, so its row says
    /// whose it is. Left as it is when another pairing already holds that server and user.
    func learn(_ user: String, for id: UUID) {
        guard let i = pairings.firstIndex(where: { $0.id == id }), pairings[i].user == nil else { return }
        let pin = pairings[i].pin
        guard !pairings.contains(where: { $0.pin == pin && $0.user == user }) else { return }
        pairings[i].user = user
        save()
    }

    /// Keep a pairing's newer profile, as the server gave it at a start.
    func update(_ id: UUID, profileJSON: Data) {
        guard let i = pairings.firstIndex(where: { $0.id == id }) else { return }
        pairings[i].profileJSON = profileJSON
        save()
    }

    /// Forget a pairing and its token. Its web data store is the caller's to remove.
    func forget(_ id: UUID) {
        pairings.removeAll { $0.id == id }
        secrets.remove(id.uuidString)
        if current == id {
            current = pairings.count == 1 ? pairings[0].id : nil
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pairings) {
            defaults.set(data, forKey: key)
        }
    }
}
