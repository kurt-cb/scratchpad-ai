import XCTest
@testable import Viewer

/// The channel's `capture`: the asking of a person for a photo, with a server that takes the photo or
/// doesn't, and no camera.
///
/// References: docs/DESIGN.md, sections 3 and 6
@MainActor
final class CaptureTests: XCTestCase {
    private func photo(_ side: CGFloat = 40) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { c in
            UIColor.orange.setFill()
            c.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private func until(_ what: String, _ met: () -> Bool) async throws {
        for _ in 0..<250 where !met() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(met(), what)
    }

    private func data(_ outcome: ChannelOutcome) -> [String: Any]? {
        if case let .done(data) = outcome { return data }
        return nil
    }

    private func refusal(_ outcome: ChannelOutcome) -> String? {
        if case let .refused(words, _) = outcome { return words }
        return nil
    }

    func testThePhotoThePersonTookIsSentOnceWithItsCaptionAndTheAnswerComesBack() async throws {
        var sent: [(Data, String?)] = []
        let capture = Capture(prompt: "Show me the label.", caption: "The label", maxBytes: 1_000_000) { jpeg, caption in
            sent.append((jpeg, caption))
            return ["ok": true, "id": "p1"]
        }
        XCTAssertTrue(sent.isEmpty, "nothing is sent before the person takes a photo")
        capture.took(photo())
        let outcome = await capture.answered()
        XCTAssertEqual((data(outcome)?["photo"] as? [String: Any])?["id"] as? String, "p1")
        XCTAssertNil(data(outcome)?["why"])
        capture.took(photo())
        XCTAssertEqual(sent.count, 1, "an asking that's over sends no more")
        XCTAssertEqual(sent.first?.0.prefix(3), Data([0xFF, 0xD8, 0xFF]), "a JPEG")
        XCTAssertEqual(sent.first?.1, "The label")
    }

    func testCancelIsAnAnswerAndSendsNothing() async throws {
        let capture = Capture(prompt: "Show me the label.", caption: nil, maxBytes: 1_000_000) { _, _ in
            XCTFail("a photo was sent")
            return [:]
        }
        capture.cancel()
        let outcome = await capture.answered()
        let given = try XCTUnwrap(data(outcome))
        XCTAssertTrue(given["photo"] is NSNull)
        XCTAssertEqual(given["why"] as? String, "The person pressed Cancel.")
    }

    func testAPhotoTheServerDidntTakeCanBeSentAgainOrLeft() async throws {
        var tries = 0
        let send: Capture.Send = { _, _ in
            tries += 1
            if tries != 2 { throw ViewerError.refused(status: 507, words: "The server's disk is full.", fix: "Free some.") }
            return ["id": "p2"]
        }
        let again = Capture(prompt: "Show me.", caption: nil, maxBytes: 1_000_000, send: send)
        again.took(photo())
        try await until("the refusal is said") { again.phase == .failed(.refused(status: 507, words: "The server's disk is full.", fix: "Free some.")) }
        XCTAssertTrue(again.canSendAgain)
        again.sendIt()
        let sent = await again.answered()
        XCTAssertEqual((data(sent)?["photo"] as? [String: Any])?["id"] as? String, "p2")

        let left = Capture(prompt: "Show me.", caption: nil, maxBytes: 1_000_000, send: send)
        left.took(photo())
        try await until("the second refusal is said") { left.phase != .asking && left.phase != .sending }
        left.cancel()
        let outcome = await left.answered()
        XCTAssertEqual(refusal(outcome), "The person took a photo, and it couldn't be sent: The server's disk is full.")
    }

    func testAPhotoWithNoAnswerIsSaidAsNotKnownThoughALaterTryIsRefused() async throws {
        var tries = 0
        let capture = Capture(prompt: "Show me.", caption: nil, maxBytes: 1_000_000) { _, _ in
            tries += 1
            if tries == 1 { throw ViewerError.unsure("The server didn't answer.", fix: nil) }
            throw ViewerError.refused(status: 507, words: "The server's disk is full.", fix: nil)
        }
        capture.took(photo())
        try await until("no answer is said") { capture.phase == .failed(.unsure("The server didn't answer.", fix: nil)) }
        XCTAssertTrue(capture.mayBeKept)
        XCTAssertTrue(capture.canSendAgain)
        capture.sendIt()
        try await until("the refusal is said") { capture.phase == .failed(.refused(status: 507, words: "The server's disk is full.", fix: nil)) }
        capture.cancel()
        let outcome = await capture.answered()
        XCTAssertEqual(refusal(outcome), "The person took a photo, and it isn't known whether the server kept it: The server's disk is full.")
    }

    func testClosingThePagesWhileAPhotoIsSentSaysItIsntKnown() async {
        let capture = Capture(prompt: "Show me.", caption: nil, maxBytes: 1_000_000) { _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return [:]
        }
        capture.took(photo())
        XCTAssertEqual(capture.phase, .sending)
        capture.close()
        let outcome = await capture.answered()
        XCTAssertEqual(refusal(outcome), "This pairing's pages are closed. The person took a photo, and it isn't known whether the server kept it.")
    }

    func testOnlyARequestThatMayHaveArrivedMayBeDone() {
        let address = ServerAddress(host: "example.org", port: 443)
        func may(_ code: URLError.Code, presented: String? = "a") -> Bool {
            ViewerError.unreachable(URLError(code), address: address, presented: presented, pin: "a").mayBeDone
        }
        XCTAssertTrue(may(.timedOut))
        XCTAssertTrue(may(.networkConnectionLost))
        XCTAssertFalse(may(.cannotFindHost))
        XCTAssertFalse(may(.cannotConnectToHost))
        XCTAssertFalse(may(.notConnectedToInternet))
        XCTAssertFalse(may(.secureConnectionFailed))
        for code: URLError.Code in [.dataNotAllowed, .internationalRoamingOff, .callIsActive, .badURL,
                                    .unsupportedURL, .appTransportSecurityRequiresSecureConnection] {
            XCTAssertFalse(may(code), "nothing was sent: \(code.rawValue)")
        }
        XCTAssertTrue(may(.badServerResponse), "any other error isn't known")
        XCTAssertFalse(may(.timedOut, presented: "b"), "another key's server is sent nothing")
        XCTAssertTrue(ViewerError.refused(status: 504, words: "", fix: nil).mayBeDone)
        XCTAssertFalse(ViewerError.refused(status: 507, words: "", fix: nil).mayBeDone)
    }

    func testAPhotoThatCantFitIsSaidAndNotSent() {
        let capture = Capture(prompt: "Show me.", caption: nil, maxBytes: 10) { _, _ in
            XCTFail("a photo was sent")
            return [:]
        }
        capture.took(photo())
        XCTAssertEqual(capture.phase, .failed(.words("The photo is too large for this server.", fix: "Take it again.")))
        XCTAssertFalse(capture.canSendAgain)
    }

    func testClosingThePagesEndsTheAsking() async {
        let capture = Capture(prompt: "Show me.", caption: nil, maxBytes: 10) { _, _ in [:] }
        let waiting = Task { await capture.answered() }
        await Task.yield()
        capture.close()
        let outcome = await waiting.value
        XCTAssertEqual(refusal(outcome), "This pairing's pages are closed.")
    }

    func testTheUploadsPathCarriesTheCaptionWhole() {
        XCTAssertEqual(Capture.path("/pictures", caption: "A & B + 100% é", sha256: "ab"),
                       "/pictures?caption=A%20%26%20B%20%2B%20100%25%20%C3%A9&name=photo.jpg&sha256=ab")
        XCTAssertEqual(Capture.path("/pictures?kind=asked", caption: nil, sha256: "ab"),
                       "/pictures?kind=asked&name=photo.jpg&sha256=ab")
    }

    func testAnAskingThatCantBeShownIsRefusedAndNobodyIsAsked() async throws {
        let profile = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}]}"#
        let pairing = Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9),
                              pin: String(repeating: "0", count: 64), deviceId: "d", deviceName: "Example iPad",
                              profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date())
        let host = PageHost(pairing: pairing, profile: try XCTUnwrap(pairing.profile), token: nil, stopped: StoppedLog())
        var asked: [String] = []
        func said(_ args: [String: Any], inFront: Bool = true, covered: Bool = false, camera: ViewerError? = nil,
                  asking: Bool = false) async -> String? {
            let doer = AppModel.captureDoer(host: { host }, inFront: { inFront }, covered: { covered }, camera: { camera },
                                            asking: { asking }) { prompt, caption in
                asked.append("\(prompt) \(caption ?? "-")")
                return .done(nil)
            }
            return refusal(await doer(ChannelCommand(seq: 1, id: "c1", cmd: "capture", args: args)))
        }
        let prompt = "The capture's prompt isn't 1 to 200 characters."
        let good = ["prompt": "Show me."]
        var got = await said([:])
        XCTAssertEqual(got, prompt)
        got = await said(["prompt": " \n"])
        XCTAssertEqual(got, prompt)
        got = await said(["prompt": String(repeating: "a", count: 201)])
        XCTAssertEqual(got, prompt)
        got = await said(["prompt": "Show me.", "caption": 7])
        XCTAssertEqual(got, "The capture's caption isn't at most 1000 characters.")
        got = await said(good, inFront: false)
        XCTAssertEqual(got, "The app is in the background, so it shows nothing now.")
        got = await said(good, covered: true)
        XCTAssertEqual(got, "The app's own screen is open over the page.")
        got = await said(good, camera: .words("This device has no camera the app can use.", fix: nil))
        XCTAssertEqual(got, "This device has no camera the app can use.")
        got = await said(good, covered: true, asking: true)
        XCTAssertEqual(got, "The person is already being asked for a photo.")
        XCTAssertEqual(asked, [])
        got = await said(["prompt": "Show me.", "caption": "The label"])
        XCTAssertNil(got)
        XCTAssertEqual(asked, ["Show me. The label"])
        host.close()
    }
}
