import XCTest
@testable import Viewer

/// Several pairings: kept between starts, one shown at a time, each with its own token and its own
/// web data store, and forgotten whole.
final class PairingStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "viewer-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func pairing(_ host: String, pin: String = String(repeating: "a", count: 64), user: String? = nil) -> Pairing {
        let profile = #"{"viewer": 1, "name": "\#(host)", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}]}"#
        return Pairing(id: UUID(), address: ServerAddress(host: host, port: 8443), pin: pin, deviceId: "d1",
                       deviceName: "Example iPad", profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date(),
                       user: user)
    }

    func testPairingsAreKeptBetweenStartsWithTheirTokensApart() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let one = try store.add(pairing("one.example.org", pin: String(repeating: "1", count: 64)), token: "EXAMPLE-token-one").pairing
        let two = try store.add(pairing("two.example.org", pin: String(repeating: "2", count: 64)), token: "EXAMPLE-token-two").pairing
        XCTAssertEqual(store.current, two.id)
        XCTAssertNotEqual(one.storeId, two.storeId)
        let again = PairingStore(defaults: defaults, secrets: secrets)
        XCTAssertEqual(again.pairings.map(\.address.host), ["one.example.org", "two.example.org"])
        XCTAssertNil(again.current, "with several, the app asks which to open")
        XCTAssertEqual(again.token(for: one.id), "EXAMPLE-token-one")
        XCTAssertEqual(again.token(for: two.id), "EXAMPLE-token-two")
        XCTAssertEqual(again.pairing(one.id)?.profile?.name, "one.example.org")
        XCTAssertNil(defaults.string(forKey: "viewer.pairings"), "no token in the defaults")
        let kept = try XCTUnwrap(defaults.data(forKey: "viewer.pairings"))
        XCTAssertNil(String(data: kept, encoding: .utf8)?.range(of: "EXAMPLE-token"))
    }

    func testWithOnePairingItOpensAtOnce() throws {
        let secrets = MemoryStore()
        _ = try PairingStore(defaults: defaults, secrets: secrets).add(pairing("one.example.org"), token: "EXAMPLE-t")
        XCTAssertNotNil(PairingStore(defaults: defaults, secrets: secrets).current)
    }

    func testPairingAgainWithTheSameServerTakesTheOldOnesPlace() throws {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let old = try store.add(pairing("one.example.org"), token: "EXAMPLE-old").pairing
        let again = try store.add(pairing("one.example.org"), token: "EXAMPLE-new")
        XCTAssertEqual(store.pairings.count, 1)
        XCTAssertEqual(again.pairing.id, old.id)
        XCTAssertEqual(again.pairing.storeId, old.storeId)
        XCTAssertFalse(again.keyChanged)
        XCTAssertEqual(store.token(for: old.id), "EXAMPLE-new")
    }

    func testAnotherKeyAtTheSameAddressReplacesTheOldPairingWhole() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let old = try store.add(pairing("one.example.org"), token: "EXAMPLE-old").pairing
        let new = try store.add(pairing("one.example.org", pin: String(repeating: "b", count: 64)), token: "EXAMPLE-b")
        XCTAssertTrue(new.keyChanged)
        XCTAssertEqual(new.keyChangedFor?.id, old.id)
        XCTAssertEqual(new.replaced.map(\.id), [old.id])
        XCTAssertEqual(store.pairings.map(\.id), [new.pairing.id])
        XCTAssertNotEqual(new.pairing.storeId, old.storeId, "another server's pages get a store of their own")
        XCTAssertNil(secrets.get(old.id.uuidString))
    }

    func testTheSameKeyAtANewAddressIsTheSameServer() throws {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let old = try store.add(pairing("one.example.org"), token: "EXAMPLE-old").pairing
        let moved = try store.add(pairing("moved.example.org"), token: "EXAMPLE-moved")
        XCTAssertFalse(moved.keyChanged)
        XCTAssertEqual(moved.pairing.id, old.id)
        XCTAssertEqual(moved.pairing.storeId, old.storeId)
        XCTAssertEqual(store.pairings.map(\.address.host), ["moved.example.org"])
    }

    func testTheSameKeyAtAnAddressAnotherKeyHeldReplacesBoth() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let moving = try store.add(pairing("one.example.org"), token: "EXAMPLE-one").pairing
        let stale = try store.add(pairing("two.example.org", pin: String(repeating: "b", count: 64)), token: "EXAMPLE-two").pairing
        let moved = try store.add(pairing("two.example.org"), token: "EXAMPLE-moved")
        XCTAssertEqual(moved.pairing.id, moving.id, "the same key keeps its pairing")
        XCTAssertEqual(Set(moved.replaced.map(\.id)), [moving.id, stale.id])
        XCTAssertTrue(moved.keyChanged, "two.example.org presents another key than it did")
        XCTAssertEqual(moved.keyChangedFor?.id, stale.id, "the pairing named is the one whose server changed key")
        XCTAssertEqual(store.pairings.map(\.id), [moving.id])
        XCTAssertEqual(store.pairings.first?.address.host, "two.example.org")
        XCTAssertNil(secrets.get(stale.id.uuidString))
        XCTAssertEqual(secrets.get(moving.id.uuidString), "EXAMPLE-moved")
    }

    func testTheSameServerAsAnotherUserIsAnotherPairingBesideTheFirst() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let one = try store.add(pairing("one.example.org", user: "user1"), token: "EXAMPLE-user1")
        let two = try store.add(pairing("one.example.org", user: "user2"), token: "EXAMPLE-user2")
        XCTAssertEqual(two.replaced.map(\.id), [], "a new user removes no pairing")
        XCTAssertFalse(two.keyChanged)
        XCTAssertEqual(store.pairings.map(\.user), ["user1", "user2"])
        XCTAssertNotEqual(one.pairing.id, two.pairing.id)
        XCTAssertNotEqual(one.pairing.storeId, two.pairing.storeId, "one user's pages never see another's")
        XCTAssertEqual(store.token(for: one.pairing.id), "EXAMPLE-user1")
        XCTAssertEqual(store.token(for: two.pairing.id), "EXAMPLE-user2")
        XCTAssertEqual(store.pairings.map(\.detail), ["as user1, at one.example.org:8443", "as user2, at one.example.org:8443"])
        let again = PairingStore(defaults: defaults, secrets: secrets)
        XCTAssertEqual(again.pairings.map(\.user), ["user1", "user2"], "the users are kept between starts")
        XCTAssertNil(again.current, "with two, the app asks which to open")
    }

    func testPairingAgainAsOneUserTakesOnlyThatUsersPlace() throws {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let one = try store.add(pairing("one.example.org", user: "user1"), token: "EXAMPLE-user1").pairing
        let two = try store.add(pairing("one.example.org", user: "user2"), token: "EXAMPLE-user2").pairing
        let again = try store.add(pairing("moved.example.org", user: "user1"), token: "EXAMPLE-user1-again")
        XCTAssertEqual(again.replaced.map(\.id), [one.id])
        XCTAssertEqual(again.pairing.id, one.id)
        XCTAssertEqual(again.pairing.storeId, one.storeId, "the same key and user keeps its pages' data")
        XCTAssertEqual(Set(store.pairings.map(\.id)), [one.id, two.id])
        XCTAssertEqual(store.pairing(two.id)?.address.host, "one.example.org", "the other user's pairing is as it was")
        XCTAssertEqual(store.token(for: two.id), "EXAMPLE-user2")
        XCTAssertEqual(store.token(for: one.id), "EXAMPLE-user1-again")
    }

    func testAPairingWithNoUserIsAnotherThanOneWithAUser() throws {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        _ = try store.add(pairing("one.example.org"), token: "EXAMPLE-anyone")
        _ = try store.add(pairing("one.example.org", user: "user1"), token: "EXAMPLE-user1")
        XCTAssertEqual(store.pairings.map(\.user), [nil, "user1"])
        XCTAssertEqual(store.pairings.first?.detail, "one.example.org:8443")
    }

    func testAPairingKeptWithoutItsUserTakesTheOneTheServerNames() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let kept = try store.add(pairing("one.example.org"), token: "EXAMPLE-user2").pairing
        store.learn("user2", for: kept.id)
        XCTAssertEqual(store.pairings.map(\.detail), ["as user2, at one.example.org:8443"])
        XCTAssertEqual(PairingStore(defaults: defaults, secrets: secrets).pairings.map(\.user), ["user2"],
                       "the user is kept between starts")
        store.learn("user1", for: kept.id)
        XCTAssertEqual(store.pairings.map(\.user), ["user2"], "a pairing's user, once known, isn't changed")
    }

    func testAUserAnotherPairingHoldsAtTheSameServerIsNotLearned() throws {
        let store = PairingStore(defaults: defaults, secrets: MemoryStore())
        let kept = try store.add(pairing("one.example.org"), token: "EXAMPLE-anyone").pairing
        _ = try store.add(pairing("one.example.org", user: "user1"), token: "EXAMPLE-user1")
        store.learn("user1", for: kept.id)
        XCTAssertEqual(store.pairings.map(\.user), [nil, "user1"], "two pairings are never the same server and user")
    }

    func testAnotherKeyAtTheSameAddressTakesEveryUsersPairingThere() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let one = try store.add(pairing("one.example.org", user: "user1"), token: "EXAMPLE-user1").pairing
        let two = try store.add(pairing("one.example.org", user: "user2"), token: "EXAMPLE-user2").pairing
        let elsewhere = try store.add(pairing("two.example.org", user: "user3"), token: "EXAMPLE-elsewhere").pairing
        let new = try store.add(pairing("one.example.org", pin: String(repeating: "b", count: 64), user: "user1"),
                                token: "EXAMPLE-b")
        XCTAssertTrue(new.keyChanged)
        XCTAssertEqual(Set(new.replaced.map(\.id)), [one.id, two.id])
        XCTAssertEqual(Set(store.pairings.map(\.id)), [elsewhere.id, new.pairing.id],
                       "the same key at another address is the old server's, and stays")
        XCTAssertNil(secrets.get(one.id.uuidString))
        XCTAssertNil(secrets.get(two.id.uuidString))
    }

    func testAKeychainFailureLeavesTheOldPairingAsItWas() throws {
        final class Refusing: SecretStore {
            var values: [String: String] = [:]
            var refuse = false
            func set(_ value: String, for key: String) throws {
                if refuse { throw ViewerError.words("refused", fix: nil) }
                values[key] = value
            }
            func get(_ key: String) -> String? { values[key] }
            func remove(_ key: String) { values[key] = nil }
        }
        let secrets = Refusing()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let old = try store.add(pairing("one.example.org"), token: "EXAMPLE-old").pairing
        secrets.refuse = true
        XCTAssertThrowsError(try store.add(pairing("one.example.org", pin: String(repeating: "c", count: 64)), token: "EXAMPLE-c"))
        XCTAssertEqual(store.pairings.map(\.id), [old.id])
        XCTAssertEqual(store.token(for: old.id), "EXAMPLE-old")
    }

    func testForgettingAPairingTakesItsTokenToo() throws {
        let secrets = MemoryStore()
        let store = PairingStore(defaults: defaults, secrets: secrets)
        let one = try store.add(pairing("one.example.org", pin: String(repeating: "1", count: 64)), token: "EXAMPLE-one").pairing
        let two = try store.add(pairing("two.example.org", pin: String(repeating: "2", count: 64)), token: "EXAMPLE-two").pairing
        store.forget(two.id)
        XCTAssertEqual(store.pairings.map(\.id), [one.id])
        XCTAssertNil(secrets.get(two.id.uuidString))
        XCTAssertEqual(store.current, one.id, "the one left opens")
        XCTAssertEqual(PairingStore(defaults: defaults, secrets: secrets).pairings.map(\.id), [one.id])
    }

    func testTheKeychainKeepsAToken() throws {
        let keychain = KeychainStore(service: "viewer.tests.\(UUID().uuidString)")
        do {
            try keychain.set("EXAMPLE-token", for: "one")
        } catch let e as ViewerError {
            if ProcessInfo.processInfo.environment["VIEWER_CHECK"] == "1" {
                XCTFail("the Keychain can't be written in the check: \(e.words)")
                return
            }
            throw XCTSkip("this simulator's Keychain can't be written: \(e.words)")
        }
        XCTAssertEqual(keychain.get("one"), "EXAMPLE-token")
        try keychain.set("EXAMPLE-again", for: "one")
        XCTAssertEqual(keychain.get("one"), "EXAMPLE-again")
        keychain.remove("one")
        XCTAssertNil(keychain.get("one"))
    }
}
