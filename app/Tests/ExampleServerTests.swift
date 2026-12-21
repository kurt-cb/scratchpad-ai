import UIKit
import XCTest
@testable import Viewer

/// The app's own requests against the example servers the check starts on this machine.
///
/// References: example/README.md
final class ExampleServerTests: XCTestCase {
    private func server(_ i: Int) throws -> ExampleServer {
        try ExampleServer.numbered(i)
    }

    func testTheKeyIsReadWithAHandshakeAlone() async throws {
        let s = try server(0)
        let pin = try await PairingClient().readKey(s.address)
        XCTAssertEqual(pin, s.pin)
    }

    func testPairingGivesATokenAndTheProfileAndTheServerKnowsTheDevice() async throws {
        let s = try server(0)
        let client = PairingClient()
        let (pairing, token) = try await client.pair(s.address, code: s.code, deviceName: "Example iPad")
        XCTAssertEqual(pairing.pin, s.pin)
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(pairing.profile?.name, "Example Server")
        XCTAssertEqual(pairing.profile?.pages.map(\.id), ["home", "pictures", "about"])
        let me = try await client.me(pairing, token: token)
        XCTAssertEqual((me["device"] as? [String: Any])?["id"] as? String, pairing.deviceId)
        let asked = try await client.profile(pairing, token: token)
        XCTAssertEqual(try Profile.decode(try XCTUnwrap(asked)), pairing.profile)
        let held = try XCTUnwrap(pairing.profile?.revision, "the example's profile has a revision")
        let unchanged = try await client.profile(pairing, token: token, holding: held)
        XCTAssertNil(unchanged, "the revision the app holds is answered 304, and nothing is taken")
        let older = try await client.profile(pairing, token: token, holding: "an-older-revision")
        XCTAssertEqual(try Profile.decode(try XCTUnwrap(older)), pairing.profile, "another revision gets the profile")
        let icon = try await client.request(pairing.address, pin: pairing.pin, path: "/icons/go-home.png")
        XCTAssertEqual(icon.0, 200)
        XCTAssertNotNil(UIImage(data: icon.1))
    }

    func testAUsedCodeIsRefusedInTheServersWords() async throws {
        let s = try server(2)
        _ = try await PairingClient().pair(s.address, code: s.code, deviceName: "Example iPad")
        do {
            _ = try await PairingClient().pair(s.address, code: s.code, deviceName: "Example iPad")
            XCTFail("a code paired twice")
        } catch let e as ViewerError {
            XCTAssertNotNil(e.words.range(of: "code"), e.words)
        }
    }

    func testAWrongCodeIsRefusedInTheServersWords() async throws {
        let s = try server(1)
        let wrong = String(format: "%06d", ((Int(s.code) ?? 0) + 1) % 1_000_000)
        do {
            _ = try await PairingClient().pair(s.address, code: wrong, deviceName: "Example iPad")
            XCTFail("a wrong code paired")
        } catch let e as ViewerError {
            XCTAssertNotNil(e.words.range(of: "isn't the code"), e.words)
            XCTAssertNotNil(e.fix)
        }
    }

    /// The name the check maps to this machine, which no certificate the example makes names.
    private func dottedName() throws -> String {
        if let name = ProcessInfo.processInfo.environment["EXAMPLE_NAME"], !name.isEmpty { return name }
        if ProcessInfo.processInfo.environment["VIEWER_CHECK"] == "1" {
            throw ViewerError.words("The check didn't name this machine for the example servers.", fix: nil)
        }
        throw XCTSkip("no name for this machine: the check maps one and passes EXAMPLE_NAME")
    }

    func testAServerReachedByAnyNameIsTrustedByItsKeyAlone() async throws {
        let s = try server(1)
        let address = ServerAddress(host: try dottedName(), port: s.address.port)
        let client = PairingClient()
        let pin = try await client.readKey(address)
        XCTAssertEqual(pin, s.pin)
        let (status, _) = try await client.request(address, pin: pin, path: "\(PairingClient.wellKnown)/me")
        XCTAssertEqual(status, 401, "the server answered through the pinned key, by a name its certificate doesn't carry")
    }

    func testAServerPresentingAnotherKeyIsSentNothing() async throws {
        let s = try server(1)
        let pairing = Pairing(id: UUID(), address: s.address, pin: String(repeating: "0", count: 64), deviceId: "x",
                              deviceName: "Example iPad", profileJSON: Data(), storeId: UUID(), pairedAt: Date())
        do {
            _ = try await PairingClient().me(pairing, token: "EXAMPLE-token")
            XCTFail("a request went to another key")
        } catch let e as ViewerError {
            XCTAssertNotNil(e.words.range(of: "another key"), e.words)
        }
    }

    func testAnUnknownTokenIsToldInWords() async throws {
        let s = try server(1)
        let pairing = Pairing(id: UUID(), address: s.address, pin: s.pin, deviceId: "x", deviceName: "Example iPad",
                              profileJSON: Data(), storeId: UUID(), pairedAt: Date())
        do {
            _ = try await PairingClient().me(pairing, token: "EXAMPLE-not-a-token-the-server-knows")
            XCTFail("an unknown token was taken")
        } catch let e as ViewerError {
            XCTAssertNotNil(e.words.range(of: "isn't paired"), e.words)
        }
    }

    func testNoServerAnsweringIsSaidInWords() async throws {
        let address = ServerAddress(host: "127.0.0.1", port: 9)
        do {
            _ = try await PairingClient(timeout: 5).readKey(address)
            XCTFail("a key was read from nothing")
        } catch let e as ViewerError {
            XCTAssertFalse(e.words.isEmpty)
        }
    }
}
