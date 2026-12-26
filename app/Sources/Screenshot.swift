import UIKit
import WebKit

/// What the app shows now, as the channel's `screenshot` gives it: the shown page alone, as a JPEG.
/// The picture is of the page's own view, so the bar, an alert and the app's own sheets are never
/// in it.
///
/// References: docs/DESIGN.md, section 3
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

    /// The result's `screenshot_data`.
    var data: [String: Any] {
        ["image": jpeg.base64EncodedString(), "width": width, "height": height, "button": button, "url": url,
         "overlay": NSNull(), "view": NSNull()]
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

extension PageHost {
    /// The shown page as it looks now, with its button and path, or why there's no picture of it.
    func screenshot(side: Int) async -> Result<Screenshot, ViewerError> {
        let button = shown
        guard let page = view(button), page.bounds.width >= 1, page.bounds.height >= 1 else {
            return .failure(.words("No page is shown yet.", fix: "Ask again in a moment."))
        }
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
        return .success(Screenshot(jpeg: made.jpeg, width: made.width, height: made.height, button: button, url: url))
    }
}
