import Foundation
import XCTest
@testable import Viewer

/// The example servers the check starts on this machine, from EXAMPLE_SERVERS: each as
/// `port:code:pin`, with a code good for one pairing. Each test uses its own server, so no code is
/// used twice:
/// 0. paired with by the app's own requests;
/// 1. asked with wrong codes, keys and tokens, and its pages loaded;
/// 2. its code used twice;
/// 3. paired with through the app's model;
/// 4. sent a talk turn, and answered on the channel;
/// 5. and 6. one server that pairs devices as users: with its user1 code, then its user2 code.
///
/// With VIEWER_CHECK=1, which the check sets, a missing server fails the test instead of skipping it.
///
/// References: example/README.md
struct ExampleServer {
    let address: ServerAddress
    let code: String
    let pin: String

    static func numbered(_ i: Int) throws -> ExampleServer {
        let listed = ProcessInfo.processInfo.environment["EXAMPLE_SERVERS"] ?? ""
        let all: [ExampleServer] = listed.split(separator: ",").compactMap { item in
            let p = item.split(separator: ":")
            guard p.count == 3, let port = Int(p[0]) else { return nil }
            return ExampleServer(address: ServerAddress(host: "127.0.0.1", port: port), code: String(p[1]), pin: String(p[2]))
        }
        guard all.count > i else {
            let why = "this test needs example server \(i), and \(all.count) were started"
            if ProcessInfo.processInfo.environment["VIEWER_CHECK"] == "1" {
                throw ViewerError.words("The check didn't start the example servers: \(why).", fix: nil)
            }
            throw XCTSkip("no example server: the check starts them, and passes EXAMPLE_SERVERS (\(why))")
        }
        return all[i]
    }
}
