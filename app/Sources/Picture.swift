import ImageIO
import SwiftUI

/// A picture of the server's over the page shown: the channel's `view`, for an image. It's fetched
/// through the pinned key, and stays until the person closes it, the server does, or another takes
/// its place.
///
/// References: docs/DESIGN.md, section 3
struct Picture: Equatable {
    /// How many characters a title holds, as the contract bounds it.
    static let mostTitle = 60
    /// The longer side's most, in pixels, once read: a larger picture is read smaller, since it's
    /// shown whole on the screen.
    static let side = 3072

    /// Gives the picture's bytes from its path on the server.
    typealias Fetch = (String) async throws -> Data

    let id = UUID()
    let image: UIImage
    let title: String?

    static func == (a: Picture, b: Picture) -> Bool { a.id == b.id }

    /// The `view` command's path and title, or why its args aren't a picture's.
    static func read(_ args: [String: Any]) -> Result<(path: String, title: String?), ViewerError> {
        guard let kind = args["kind"] as? String, ["image", "pdf", "text"].contains(kind) else {
            return .failure(.words("The view's kind isn't image, pdf or text.", fix: nil))
        }
        guard kind == "image" else {
            return .failure(.words("This app shows a picture, and no \(kind) yet.", fix: nil))
        }
        guard let path = args["path"] as? String, Profile.isServerPath(path) else {
            return .failure(.words("The view's path isn't a path on this server.", fix: nil))
        }
        guard let given = args["title"] else { return .success((path, nil)) }
        guard let title = given as? String, (1...mostTitle).contains(title.unicodeScalars.count) else {
            return .failure(.words("The view's title isn't 1 to \(mostTitle) characters.", fix: nil))
        }
        return .success((path, title))
    }

    /// Fetches through the pinned key, with the pairing's token. A server may make the picture only
    /// once it's asked for, so it's waited for, until nothing has arrived for 30 s. That bounds no
    /// whole fetch: a picture that trickles in is shown when it's all here, which may be after the
    /// server has stopped waiting for the `view`'s result.
    static func fetcher(_ client: PairingClient, _ pairing: Pairing, token: String) -> Fetch {
        { path in
            var client = client
            client.timeout = 30
            let (status, data) = try await client.request(pairing.address, pin: pairing.pin, path: path, token: token)
            guard status == 200 else { throw ViewerError.refusal(data, status: status) }
            return data
        }
    }

    /// The bytes as an image, the right way up and at most `side` pixels, or nil when they aren't one.
    static func decode(_ data: Data, side: Int = Picture.side) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

/// The picture, whole, over the page. One tap closes it.
struct PictureView: View {
    let picture: Picture
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Text(verbatim: picture.title ?? "")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "xmark").font(.title2)
                }
                Image(uiImage: picture.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(16)
            .foregroundStyle(Color.white)
            .background(Color.black)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(picture.title ?? "Picture")
        .accessibilityHint("Closes the picture.")
        .accessibilityIdentifier("picture")
    }
}
