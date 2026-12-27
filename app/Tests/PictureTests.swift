import UIKit
import XCTest
@testable import Viewer

/// The channel's `view` and `close_view`, for a picture, on pages that load nothing.
///
/// References: docs/DESIGN.md, section 3
@MainActor
final class PictureTests: XCTestCase {
    private func pages() throws -> PageHost {
        let profile = #"{"viewer": 1, "name": "Example", "buttons": [{"id": "main", "kind": "page", "label": "Main", "icon": "home", "path": "/home"}]}"#
        let pairing = Pairing(id: UUID(), address: ServerAddress(host: "127.0.0.1", port: 9),
                              pin: String(repeating: "0", count: 64), deviceId: "d", deviceName: "Example iPad",
                              profileJSON: Data(profile.utf8), storeId: UUID(), pairedAt: Date())
        return PageHost(pairing: pairing, profile: try XCTUnwrap(pairing.profile), token: nil, stopped: StoppedLog())
    }

    private func png(_ width: Int, _ height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { c in
            UIColor.red.setFill()
            c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func said(_ doer: Channel.Doer, _ args: [String: Any]) async -> String? {
        if case let .refused(words, _) = await doer(ChannelCommand(seq: 1, id: "c1", cmd: "view", args: args)) { return words }
        return nil
    }

    private func image(_ path: String, title: String? = nil) -> [String: Any] {
        var args: [String: Any] = ["kind": "image", "path": path]
        if let title { args["title"] = title }
        return args
    }

    func testAPictureStaysUntilItsClosedAndANewOneTakesItsPlace() async throws {
        let host = try pages()
        let data = png(40, 20)
        var asked: [String] = []
        var told = 0
        let view = AppModel.viewDoer(host: { host }, inFront: { true }, covered: { false }, shownChanged: { told += 1 }) { path in
            asked.append(path)
            return data
        }
        let first = await said(view, image("/pictures/1.png?size=large", title: "The first"))
        XCTAssertNil(first)
        XCTAssertEqual(asked, ["/pictures/1.png?size=large"])
        XCTAssertEqual(host.viewing?.title, "The first")
        XCTAssertEqual(host.viewing?.image.size, CGSize(width: 40, height: 20))
        let second = await said(view, image("/pictures/2.png"))
        XCTAssertNil(second)
        XCTAssertNotNil(host.viewing)
        XCTAssertNil(host.viewing?.title, "the second has none")
        XCTAssertEqual(told, 2, "the server is told each time what's shown")

        let close = AppModel.closeViewDoer(host: { host }, shownChanged: { told += 1 })
        let closed = await said(close, [:])
        XCTAssertNil(closed)
        XCTAssertNil(host.viewing)
        XCTAssertEqual(told, 3)
        host.close()
    }

    func testAPageButtonsPressClosesThePicture() async throws {
        let host = try pages()
        XCTAssertTrue(host.show(Picture(image: UIImage(), title: nil), turn: host.pictureAsked()))
        XCTAssertNotNil(host.viewing)
        host.show("main")
        XCTAssertNil(host.viewing)
        host.close()
    }

    func testAPictureThatCantBeSeenOrIsntOneIsRefusedAndTheOneBeforeStays() async throws {
        let host = try pages()
        let data = png(4, 4)
        let before = Picture(image: UIImage(), title: "Before")
        XCTAssertTrue(host.show(before, turn: host.pictureAsked()))
        var fetched = 0
        let seen = AppModel.viewDoer(host: { host }, inFront: { true }, covered: { false }, shownChanged: {}) { _ in
            fetched += 1
            return data
        }
        let path = "The view's path isn't a path on this server."
        let title = "The view's title isn't 1 to 60 characters."
        let wrong: [([String: Any], String)] = [
            ([:], "The view's kind isn't image, pdf or text."),
            (["kind": "film", "path": "/a"], "The view's kind isn't image, pdf or text."),
            (["kind": "pdf", "path": "/a.pdf"], "This app shows a picture, and no pdf yet."),
            (["kind": "text", "text": "Words"], "This app shows a picture, and no text yet."),
            (["kind": "image"], path), (image("https://example.org/a.png"), path), (image("//example.org/a.png"), path),
            (image("/a.png", title: ""), title), (image("/a.png", title: String(repeating: "a", count: 61)), title),
        ]
        for (args, words) in wrong {
            let answered = await said(seen, args)
            XCTAssertEqual(answered, words, "\(args)")
        }
        let hidden: [(front: Bool, under: Bool, words: String)] = [
            (false, false, "The app is in the background, so it shows nothing now."),
            (true, true, "The app's own screen is open over the page."),
        ]
        for (front, under, words) in hidden {
            let doer = AppModel.viewDoer(host: { host }, inFront: { front }, covered: { under }, shownChanged: {}) { _ in
                fetched += 1
                return data
            }
            let answered = await said(doer, image("/a.png"))
            XCTAssertEqual(answered, words)
        }
        XCTAssertEqual(fetched, 0, "none of them is fetched")

        let words = AppModel.viewDoer(host: { host }, inFront: { true }, covered: { false }, shownChanged: {}) { _ in
            Data("not a picture".utf8)
        }
        let unread = await said(words, image("/a.png"))
        XCTAssertEqual(unread, "What the server gave isn't a picture this app can read.")
        let gone = AppModel.viewDoer(host: { host }, inFront: { true }, covered: { false }, shownChanged: {}) { _ in
            throw ViewerError.refused(status: 404, words: "There's no such picture.", fix: nil)
        }
        let refused = await said(gone, image("/a.png"))
        XCTAssertEqual(refused, "There's no such picture.", "the server's own words")
        XCTAssertEqual(host.viewing, before)
        host.close()
    }

    func testAPictureOnItsWayIsNotShownOnceClosedReplacedOrCovered() async throws {
        let host = try pages()
        let data = png(4, 4)
        let late = "The picture was closed, or another asked for, before it came."
        var covered = false
        var meanwhile: @MainActor () -> Void = { host.closePicture() }
        let doer = AppModel.viewDoer(host: { host }, inFront: { true }, covered: { covered }, shownChanged: {}) { _ in
            meanwhile()
            return data
        }
        let closed = await said(doer, image("/a.png"))
        XCTAssertEqual(closed, late)
        XCTAssertNil(host.viewing)

        let newer = Picture(image: UIImage(), title: "Newer")
        meanwhile = { XCTAssertTrue(host.show(newer, turn: host.pictureAsked())) }
        let replaced = await said(doer, image("/a.png"))
        XCTAssertEqual(replaced, late)
        XCTAssertEqual(host.viewing, newer)

        meanwhile = { covered = true }
        let under = await said(doer, image("/a.png"))
        XCTAssertEqual(under, "The app's own screen is open over the page.")
        XCTAssertEqual(host.viewing, newer)

        covered = false
        meanwhile = { host.close() }
        let shut = await said(doer, image("/a.png"))
        XCTAssertEqual(shut, late)
        XCTAssertNil(host.viewing)
    }

    func testAScreenshotIsRefusedWhileAPictureIsOverThePage() async throws {
        let host = try pages()
        XCTAssertTrue(host.show(Picture(image: UIImage(), title: nil), turn: host.pictureAsked()))
        let doer = AppModel.screenshotDoer(host: { host }, inFront: { true }, covered: { false })
        let answered = await said(doer, [:])
        XCTAssertEqual(answered, "A picture is open over the page.")
        host.close()
    }

    func testALargePictureIsReadSmallerAndASmallOneAsItIs() throws {
        let large = try XCTUnwrap(Picture.decode(png(400, 100), side: 200))
        XCTAssertEqual(large.size, CGSize(width: 200, height: 50))
        let small = try XCTUnwrap(Picture.decode(png(40, 10), side: 200))
        XCTAssertEqual(small.size, CGSize(width: 40, height: 10))
        XCTAssertNil(Picture.decode(Data()))
    }

    func testTheStateSaysAPictureIsOverThePage() {
        let state = Channel.state(button: "home", url: "/home", view: "image", foreground: true, mic: nil, speakerOn: nil)
        XCTAssertEqual(state["view"] as? String, "image")
    }

    func testAPictureIsFetchedFromTheExampleServerThroughItsKey() async throws {
        let s = try ExampleServer.numbered(1)
        let pairing = Pairing(id: UUID(), address: s.address, pin: s.pin, deviceId: "x", deviceName: "Example iPad",
                              profileJSON: Data(), storeId: UUID(), pairedAt: Date())
        let fetch = Picture.fetcher(PairingClient(), pairing, token: "EXAMPLE-token")
        let data = try await fetch("/icons/go-home.png")
        XCTAssertNotNil(Picture.decode(data))
        do {
            _ = try await fetch("/icons/no-such.png")
            XCTFail("a picture the server hasn't was given")
        } catch let e as ViewerError {
            XCTAssertFalse(e.words.isEmpty)
        }
    }
}
