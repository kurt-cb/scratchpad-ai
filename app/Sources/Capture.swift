import AVFoundation
import CryptoKit
import SwiftUI
import UIKit

/// One asking of the person for a photo, for the channel's `capture`: the server's prompt, until the
/// person's photo has been sent, or they say no. Only the person opens the camera and presses its
/// shutter.
///
/// References: docs/DESIGN.md, sections 3 and 6
@MainActor
final class Capture: ObservableObject {
    /// How many characters the prompt and the caption hold, as the contract bounds them.
    nonisolated static let mostPrompt = 200
    nonisolated static let mostCaption = 1000
    /// The photo's most megabytes when the profile doesn't say.
    nonisolated static let defaultMb = 50

    enum Phase: Equatable {
        case asking
        case sending
        /// The photo is kept here, to be sent again.
        case failed(ViewerError)
    }

    /// Sends the photo, a JPEG, with its caption: the upload's own answer.
    typealias Send = (Data, String?) async throws -> [String: Any]

    let prompt: String
    let caption: String?
    @Published private(set) var phase = Phase.asking
    /// Whether the server may have kept a photo of this asking's, though no answer said so.
    @Published private(set) var mayBeKept = false

    private let maxBytes: Int
    private let send: Send
    private var jpeg: Data?
    private var sending: Task<Void, Never>?
    private var outcome: ChannelOutcome?
    private var waiter: CheckedContinuation<ChannelOutcome, Never>?

    init(prompt: String, caption: String?, maxBytes: Int, send: @escaping Send) {
        self.prompt = prompt
        self.caption = caption
        self.maxBytes = maxBytes
        self.send = send
    }

    /// The `capture` command's prompt and caption, or why its args aren't the contract's.
    nonisolated static func read(_ args: [String: Any]) -> Result<(prompt: String, caption: String?), ViewerError> {
        guard let prompt = args["prompt"] as? String, prompt.unicodeScalars.count <= mostPrompt,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.words("The capture's prompt isn't 1 to \(mostPrompt) characters.", fix: nil))
        }
        guard let given = args["caption"] else { return .success((prompt, nil)) }
        guard let caption = given as? String, caption.unicodeScalars.count <= mostCaption else {
            return .failure(.words("The capture's caption isn't at most \(mostCaption) characters.", fix: nil))
        }
        return .success((prompt, caption))
    }

    /// The upload's path with the photo's caption, name and sum.
    nonisolated static func path(_ upload: String, caption: String?, sha256: String) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var query = ["name=photo.jpg", "sha256=\(sha256)"]
        if let caption, !caption.isEmpty, let c = caption.addingPercentEncoding(withAllowedCharacters: plain) {
            query.insert("caption=\(c)", at: 0)
        }
        return upload + (upload.contains("?") ? "&" : "?") + query.joined(separator: "&")
    }

    /// Sends a photo through the pinned key to the profile's `upload`, as the contract has it.
    nonisolated static func sender(_ client: PairingClient, _ pairing: Pairing, token: String, upload: String) -> Send {
        { jpeg, caption in
            var client = client
            client.timeout = 60
            let sum = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
            let (status, data) = try await client.request(pairing.address, pin: pairing.pin, method: "POST",
                                                          path: path(upload, caption: caption, sha256: sum), token: token,
                                                          body: jpeg, headers: ["Content-Type": "image/jpeg"])
            guard (200..<300).contains(status) else { throw ViewerError.refusal(data, status: status) }
            guard let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw ViewerError.unsure("The server's answer to the photo isn't the contract's.", fix: nil)
            }
            return answer
        }
    }

    /// A photo as a JPEG of at most `maxBytes`, in a lower quality when it's needed. Nil when none fits.
    nonisolated static func encode(_ photo: UIImage, maxBytes: Int) -> Data? {
        for quality in [0.9, 0.7, 0.5, 0.3] {
            if let jpeg = photo.jpegData(compressionQuality: quality), jpeg.count <= maxBytes { return jpeg }
        }
        return nil
    }

    /// Waits for what the asking comes to.
    func answered() async -> ChannelOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiter = $0 }
    }

    /// The person took this photo: it's sent.
    func took(_ photo: UIImage) {
        guard outcome == nil, phase != .sending else { return }
        jpeg = nil
        guard let made = Capture.encode(photo, maxBytes: maxBytes) else {
            phase = .failed(.words("The photo is too large for this server.", fix: "Take it again."))
            return
        }
        jpeg = made
        sendIt()
    }

    /// Whether there's a photo to send again.
    var canSendAgain: Bool { jpeg != nil }

    /// Send the photo, or send it again after it couldn't be.
    func sendIt() {
        guard outcome == nil, phase != .sending, let jpeg else { return }
        phase = .sending
        sending = Task {
            do {
                let answer = try await send(jpeg, caption)
                finish(.done(["photo": answer]))
            } catch {
                guard outcome == nil else { return }
                let e = (error as? ViewerError) ?? .unsure(error.localizedDescription, fix: nil)
                if e.mayBeDone { mayBeKept = true }
                phase = .failed(e)
            }
        }
    }

    /// The person pressed Cancel. After a photo that couldn't be sent, that's why there's none, or why
    /// it isn't known whether there's one.
    func cancel() {
        if case let .failed(e) = phase {
            let came = mayBeKept ? "it isn't known whether the server kept it" : "it couldn't be sent"
            finish(.refused("The person took a photo, and \(came): \(e.words)", fix: e.fix))
        } else {
            finish(.done(["photo": NSNull(), "why": "The person pressed Cancel."]))
        }
    }

    /// The pairing is closing: nobody is asked any more.
    func close() {
        let photo = mayBeKept || phase == .sending
            ? " The person took a photo, and it isn't known whether the server kept it." : ""
        finish(.refused("This pairing's pages are closed.\(photo)", fix: nil))
    }

    private func finish(_ came: ChannelOutcome) {
        guard outcome == nil else { return }
        outcome = came
        sending?.cancel()
        waiter?.resume(returning: came)
        waiter = nil
    }
}

/// The server's prompt over its page, with the camera and Cancel.
struct CaptureView: View {
    @ObservedObject var capture: Capture
    let server: String
    @State private var camera = false

    var body: some View {
        VStack(spacing: 24) {
            Text("\(server) asks for a photo").font(.headline)
            Text(verbatim: capture.prompt).font(.title2).multilineTextAlignment(.center)
                .accessibilityIdentifier("capture-prompt")
            switch capture.phase {
            case .asking:
                cameraButton("Open the camera")
            case .sending:
                ProgressView("Sending the photo…")
            case let .failed(e):
                VStack(spacing: 6) {
                    Text(e.words).foregroundStyle(.red)
                    if let fix = e.fix { Text(fix) }
                    if capture.mayBeKept { Text("The server may have kept the photo all the same.") }
                }
                .multilineTextAlignment(.center)
                if capture.canSendAgain {
                    Button("Send it again") { capture.sendIt() }.buttonStyle(.borderedProminent)
                }
                cameraButton("Take another")
            }
            if capture.phase != .sending {
                Button("Cancel", role: .cancel) { capture.cancel() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("capture-cancel")
            }
        }
        .controlSize(.large)
        .frame(maxWidth: 640)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .fullScreenCover(isPresented: $camera) {
            Camera { photo in
                camera = false
                if let photo { capture.took(photo) }
            }
            .ignoresSafeArea()
        }
    }

    private func cameraButton(_ label: String) -> some View {
        Button {
            camera = true
        } label: {
            Label(label, systemImage: "camera")
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("capture-camera")
    }
}

/// The system's camera, for one photo: the person's, or nil when they left it.
struct Camera: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    /// Why this app can't open the camera here, or nil. One not asked about yet can be.
    @MainActor static func unavailable() -> ViewerError? {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            return .words("This device has no camera the app can use.", fix: nil)
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            return .words("This app isn't allowed to use the camera.",
                          fix: "Allow it in the device's Settings, under Privacy & Security, Camera.")
        default:
            return nil
        }
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(done: done)
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void

        init(done: @escaping (UIImage?) -> Void) {
            self.done = done
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            done(nil)
        }
    }
}
