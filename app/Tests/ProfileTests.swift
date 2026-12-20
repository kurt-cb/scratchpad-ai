import XCTest
@testable import Viewer

/// The app reads the contract's own examples: each valid profile is taken, and of those that must
/// be refused, the app refuses each one it can't use and reads past each one it can.
///
/// References: docs/DESIGN.md, section 2
final class ProfileTests: XCTestCase {
    private static let schema = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("schema")

    /// The not-valid profiles the app itself refuses.
    private static let refused: Set<String> = [
        "profile.absolute-url.json", "profile.backslash.json", "profile.duplicate-id.json",
        "profile.nine-buttons.json", "profile.no-page.json", "profile.protocol-relative.json",
        "profile.space-in-path.json", "profile.talk-with-path.json", "profile.talk-without-feature.json",
        "profile.two-starts.json", "profile.two-under.json", "profile.version-2.json",
    ]

    /// The not-valid profiles the app reads past: what it doesn't know is left out. A server must
    /// still never send them.
    private static let readPast: Set<String> = [
        "profile.page-with-target.json", "profile.unknown-feature.json", "profile.unknown-icon.json",
        "profile.bridge-alias-not-a-name.json", "profile.settings-path-and-items.json",
        "profile.setting-choice-without-choices.json",
    ]

    private func profiles(in folder: String) throws -> [URL] {
        try FileManager.default
            .contentsOfDirectory(at: Self.schema.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("profile.") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func problems(_ url: URL) -> [String] {
        do {
            return try Profile.decode(Data(contentsOf: url)).problems()
        } catch {
            return ["unreadable: \(error)"]
        }
    }

    func testEachExampleProfileIsTaken() throws {
        let found = try profiles(in: "examples")
        XCTAssertGreaterThanOrEqual(found.count, 4)
        for url in found {
            XCTAssertEqual(problems(url), [], url.lastPathComponent)
        }
    }

    func testEachNotValidProfileIsRefusedOrReadPast() throws {
        let found = try profiles(in: "not-valid")
        XCTAssertFalse(found.isEmpty)
        for url in found {
            let name = url.lastPathComponent
            if Self.refused.contains(name) {
                XCTAssertFalse(problems(url).isEmpty, "\(name) should be refused")
            } else if Self.readPast.contains(name) {
                XCTAssertEqual(problems(url), [], "\(name) should be read past")
            } else {
                XCTFail("\(name) is new: say whether the app refuses it or reads past it")
            }
        }
    }

    func testTheStartPageIsTheMarkedOneElseTheFirst() throws {
        let server = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.example-server.json")))
        XCTAssertEqual(server.startPage?.id, "home")
        XCTAssertEqual(server.pages.map(\.id), ["home", "files", "photos", "settings"])
        let minimal = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.minimal.json")))
        XCTAssertEqual(minimal.startPage?.id, "main")
    }

    func testTheProfilesRevisionAndEachPagesOwnAreRead() throws {
        let server = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.example-server.json")))
        XCTAssertEqual(server.revision, "3f6c2a91d04b7e58")
        XCTAssertEqual(server.pages.first { $0.id == "home" }?.revision, "a41b9c07e2d3")
        XCTAssertNil(server.pages.first { $0.id == "files" }?.revision)
        let minimal = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.minimal.json")))
        XCTAssertNil(minimal.revision, "a profile may have none")
    }
}
