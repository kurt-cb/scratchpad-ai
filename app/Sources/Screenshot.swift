import UIKit
import WebKit

/// What the app shows now, as the channel's `screenshot` gives it: the shown page alone, as a JPEG.
/// The picture is of the page's own view, so the bar, an alert and the app's own sheets are never
/// in it. A server's page is given the same picture as a PNG, through the page bridge.
///
/// References: docs/DESIGN.md, sections 3 and 5
struct Screenshot {
    /// The longer side's most, in pixels: what a command may ask, and what it gets when it doesn't.
    static let sides = 256...2048
    static let defaultSide = 1568
    /// The JPEG's most, so that its base64, in an event, is posted in under 1 MiB.
    static let maxBytes = 700_000

    let jpeg: Data
    let width: Int
    let height: Int
    let button: String
    let url: String
    /// The path of the page over the shown one, which the picture is then of.
    var overlay: String? = nil

    /// The result's `screenshot_data`.
    var data: [String: Any] {
        ["image": jpeg.base64EncodedString(), "width": width, "height": height, "button": button, "url": url,
         "overlay": overlay.map { $0 as Any } ?? NSNull(), "view": NSNull()]
    }

    /// A picture as a JPEG whose longer side is at most `side` pixels, and never larger than the
    /// picture. One over `maxBytes` is given in a lower quality, then smaller. Nil when it still
    /// doesn't fit at the smallest side, or has no size.
    static func encode(_ image: UIImage, side: Int, maxBytes: Int = Screenshot.maxBytes) -> (jpeg: Data, width: Int, height: Int)? {
        let full = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longer = max(full.width, full.height)
        guard min(full.width, full.height) >= 1 else { return nil }
        var most = min(CGFloat(side), longer)
        while true {
            let size = CGSize(width: max(1, (full.width * most / longer).rounded(.down)),
                              height: max(1, (full.height * most / longer).rounded(.down)))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            for quality in [0.8, 0.6, 0.4] {
                if let jpeg = drawn.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
                    return (jpeg, Int(size.width), Int(size.height))
                }
            }
            guard most > CGFloat(sides.lowerBound) else { return nil }
            most = max(CGFloat(sides.lowerBound), most * 0.75)
        }
    }
}

/// The pictures taken just before the report page opened or was shown: one for each page, given once,
/// and let go when its page leaves the report page.
struct ReportGrabs {
    /// Where a page is going: onto the report page, from there to there, or anywhere else.
    enum Move {
        case opens
        case within
        case elsewhere
    }

    /// Whether a path is the report page's, or one below it.
    static func covers(_ report: String, _ path: String) -> Bool {
        move(from: nil, to: path, report: report) == .opens
            || path.hasPrefix(report.hasSuffix("/") ? report : report + "/")
    }

    private var held: [ObjectIdentifier: Task<String?, Never>] = [:]

    mutating func hold(_ picture: Task<String?, Never>?, for page: ObjectIdentifier) {
        held[page] = picture
    }

    mutating func take(_ page: ObjectIdentifier) -> Task<String?, Never>? {
        held.removeValue(forKey: page)
    }

    /// `from` is the path the page is at, or nil for one that has loaded nothing.
    static func move(from: String?, to: String, report: String?) -> Move {
        func plain(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        guard let report, plain(to) == plain(report) else { return .elsewhere }
        return from.map(plain) == plain(report) ? .within : .opens
    }
}

extension PageHost {
    /// What the app shows now, for a page of the server's: the shown page alone, as a PNG data URL.
    func picture() async -> Result<String?, ViewerError> {
        guard UIApplication.shared.applicationState != .background else {
            return .failure(.words("The app isn't in front, so it shows nothing.", fix: nil))
        }
        guard let page = view(shown) else {
            return .failure(.words("No page is shown yet.", fix: "Ask again in a moment."))
        }
        return await pngURL(of: page).map { Optional($0) }
    }

    /// A page as it looks now, as a PNG data URL, or why there's no picture of it.
    func pngURL(of page: WKWebView) async -> Result<String, ViewerError> {
        guard page.bounds.width >= 1, page.bounds.height >= 1 else {
            return .failure(.words("No page is shown yet.", fix: "Ask again in a moment."))
        }
        do {
            guard let png = try await page.takeSnapshot(configuration: WKSnapshotConfiguration()).pngData() else {
                return .failure(.words("The page couldn't be pictured.", fix: nil))
            }
            return .success("data:image/png;base64," + png.base64EncodedString())
        } catch {
            return .failure(.words("The page couldn't be pictured: \(error.localizedDescription)", fix: nil))
        }
    }

    /// What's on the screen where the pages are, as the screen has it now: nothing is asked of the page,
    /// so one that doesn't answer is pictured too. Nil when no page is on the screen.
    func onScreen() -> UIImage? {
        guard let page = view(shown), let window = page.window, page.bounds.width >= 1, page.bounds.height >= 1
        else { return nil }
        let place = page.convert(page.bounds, to: window)
        var drawn = false
        let picture = UIGraphicsImageRenderer(size: place.size).image { _ in
            drawn = window.drawHierarchy(in: window.bounds.offsetBy(dx: -place.minX, dy: -place.minY),
                                         afterScreenUpdates: false)
        }
        return drawn ? picture : nil
    }

    /// The page on the screen as it looks now, the report page over it or the shown one, with the shown
    /// button and its path, or why there's no picture of it.
    func screenshot(side: Int) async -> Result<Screenshot, ViewerError> {
        let button = shown
        guard let page = reporting ?? view(button), page.bounds.width >= 1, page.bounds.height >= 1 else {
            return .failure(.words("No page is shown yet.", fix: "Ask again in a moment."))
        }
        let overlay = reportPath
        let url = path(of: button)
        let image: UIImage
        do {
            image = try await page.takeSnapshot(configuration: WKSnapshotConfiguration())
        } catch {
            return .failure(.words("The page couldn't be pictured: \(error.localizedDescription)", fix: nil))
        }
        guard let made = Screenshot.encode(image, side: side) else {
            return .failure(.words("The page's picture is too large to send.", fix: nil))
        }
        return .success(Screenshot(jpeg: made.jpeg, width: made.width, height: made.height, button: button, url: url,
                                   overlay: overlay))
    }
}
