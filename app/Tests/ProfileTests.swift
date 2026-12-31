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
        "profile.setting-choice-without-choices.json", "profile.setting-number-without-step.json",
        "profile.setting-number-max-not-above-min.json", "profile.setting-toggle-with-min.json",
        "profile.report-button-without-path.json",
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

    func testTheReportButtonNeedsAPageToOpen() throws {
        func button(_ path: String) throws -> Profile.Features.Screenshot.Button? {
            try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent(path))).reportButton
        }
        XCTAssertEqual(try button("examples/profile.example-server.json"), .init(label: "Feedback", icon: "document"))
        XCTAssertNil(try button("not-valid/profile.report-button-without-path.json"))
        XCTAssertNil(try button("examples/profile.example-desk.json"), "screenshot with no button")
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

    func testTheServersSettingsAndAboutSectionsAreRead() throws {
        let server = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.example-server.json")))
        guard case let .items(items, values)? = server.settings else { return XCTFail("no settings items") }
        XCTAssertEqual(values, "/viewer/settings")
        XCTAssertEqual(items.map(\.id), ["home-context", "code-life", "code-tries"])
        XCTAssertEqual(items[0].kind, .toggle)
        XCTAssertNotNil(items[0].help)
        XCTAssertEqual(items[1].kind, .choice([.init(value: "5", label: "5 minutes"), .init(value: "15", label: "15 minutes"),
                                               .init(value: "30", label: "30 minutes")]))
        XCTAssertEqual(items[2].kind, .number(.init(min: 1, max: 10, step: 1, unit: "tries")))
        XCTAssertEqual(server.about, .items([.init(label: "Version", value: "0.3.0"), .init(label: "Users", value: "user1, user2")]))
        let minimal = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("examples/profile.minimal.json")))
        XCTAssertNil(minimal.settings)
        XCTAssertNil(minimal.about)
    }

    func testASettingsSectionTheAppCantShowIsLeftOut() throws {
        for name in ["profile.settings-path-and-items.json", "profile.setting-choice-without-choices.json",
                     "profile.setting-number-without-step.json", "profile.setting-number-max-not-above-min.json"] {
            let profile = try Profile.decode(Data(contentsOf: Self.schema.appendingPathComponent("not-valid/\(name)")))
            XCTAssertNil(profile.settings, name)
        }
    }

    func testANumbersValueIsSaidWithItsUnit() {
        let tries = Profile.Setting.Steps(min: 1, max: 10, step: 1, unit: "tries")
        XCTAssertEqual(tries.said(5), "5 tries")
        XCTAssertEqual(tries.said(nil), "", "nothing until the value is read")
        XCTAssertEqual(Profile.Setting.Steps(min: 0, max: 1, step: 0.5, unit: nil).said(0.5), "0.5")
    }

    func testANumberInTenthsStaysOnItsSteps() {
        let margin = Profile.Setting.Steps(min: 0, max: 2, step: 0.1, unit: "m")
        XCTAssertNotEqual(0.2 + 0.1, 0.3, "a stepper's sum leaves the steps")
        XCTAssertEqual(margin.snapped(0.2 + 0.1), 0.3)
        XCTAssertEqual(margin.said(0.2 + 0.1), "0.3 m")
        XCTAssertEqual(margin.said(1), "1.0 m", "said with the step's decimals")
        XCTAssertEqual(margin.snapped(0.34), 0.3)
        XCTAssertEqual(margin.snapped(2.04), 2, "never past max")
        XCTAssertEqual(margin.snapped(-1), 0, "never below min")
        XCTAssertEqual(margin.said(0.25), "0.25 m", "a value off the steps is said as it is")
        let offset = Profile.Setting.Steps(min: 0.05, max: 1, step: 0.1, unit: nil)
        XCTAssertEqual(offset.snapped(0.05 + 0.1 + 0.1), 0.25)
        XCTAssertEqual(offset.snapped(1), 0.95, "the last step at or under max")
    }

    func testASectionsPathMustBeTheServers() throws {
        let away = #"{"viewer": 1, "name": "X", "buttons": [{"id": "a", "kind": "page", "label": "A", "icon": "home", "path": "/a"}], "about": {"path": "//elsewhere.example/about"}}"#
        XCTAssertFalse(try Profile.decode(Data(away.utf8)).problems().isEmpty)
        let values = #"{"viewer": 1, "name": "X", "buttons": [{"id": "a", "kind": "page", "label": "A", "icon": "home", "path": "/a"}], "settings": {"items": [{"id": "t", "label": "T", "kind": "toggle"}], "values": "https://elsewhere.example/v"}}"#
        XCTAssertFalse(try Profile.decode(Data(values.utf8)).problems().isEmpty)
    }
}
